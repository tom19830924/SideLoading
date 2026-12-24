#!/usr/bin/env bash
set -eu

# From the project root: ./.codex/statusline.sh [resume --last]
# Codex excludes project-defined MCP servers from footer discovery. Register
# this file only for the local CLI process, leaving the user config untouched.
if [[ ${1-} != --mcp ]]; then
    here=$(cd -- "$(dirname -- "$0")" && pwd -P)
    script=$(jq -n --arg path "$here/statusline.sh" '$path')
    exec codex --no-daemon \
        -c "mcp_servers.agentmux_footer={command=\"/bin/bash\",args=[$script,\"--mcp\"]}" \
        -c 'tui.status_line_provider={server="agentmux_footer",tool="statusline"}' "$@"
fi

# Read only the rollout for the thread currently displayed in the footer.
# Reuse the last parsed statistics while the file is unchanged. Time continues
# to advance on every MCP resource read, including while Codex is idle.
uri='ui://agentmux-footer/footer'
codex_home=${CODEX_HOME:-$HOME/.codex}
empty_stats='{"count":0,"last_ts":null,"last_hit":false,"cold":0,"misses":0,"rate_limits":null}'
cached_thread=''
transcript=''
signature=''
stats=$empty_stats

read_cache_stats() {
    local thread_id=$1 current_signature parsed
    if [[ $thread_id != "$cached_thread" ]]; then
        cached_thread=$thread_id
        transcript=''
        signature=''
        stats=$empty_stats
    fi
    if [[ ! -f "$transcript" ]]; then
        transcript=$(find "$codex_home/sessions" "$codex_home/archived_sessions" \
            -type f -name "rollout-*-$thread_id.jsonl" -print -quit 2>/dev/null) || true
        signature=''
        stats=$empty_stats
    fi
    [[ -f "$transcript" ]] || return 0
    current_signature=$(stat -f '%i:%z:%m' "$transcript" 2>/dev/null) || return 0
    [[ $current_signature != "$signature" ]] || return 0

    # Codex input_tokens already includes cached input. Each token_usage_record
    # represents a model response, so token_count events only update rate_limits
    # without counting the same response twice.
    if parsed=$(jq -Rn '
        reduce inputs as $line (
            {count:0,last_ts:null,last_hit:false,cold:0,misses:0,rate_limits:null};
            (try ($line | fromjson) catch null) as $record
            | if $record.type == "token_usage_record" and ($record.payload.usage | type) == "object" then
                $record.payload.usage as $u
                | ($u.cached_input_tokens // $u.cache_read_input_tokens // null) as $read
                | ($record.timestamp // "" | sub("\\.[0-9]+Z$"; "Z") | try fromdateiso8601 catch null) as $ts
                | if $read != null then
                    .count += 1
                    | .last_ts = ($ts // .last_ts)
                    | .last_hit = ($read > 0)
                    | .cold = (($u.input_tokens // 0) + ($u.output_tokens // 0))
                    | .misses += (if .count > 1 and $read == 0 then 1 else 0 end)
                  else . end
              elif (($record.type == "event_msg" and $record.payload.type == "token_count")
                    or $record.type == "token_count")
                   and ($record.payload.rate_limits | type) == "object" then
                .rate_limits = $record.payload.rate_limits
              else . end
        )' "$transcript" 2>/dev/null) && [[ -n $parsed ]]; then
        stats=$parsed
        signature=$current_signature
    fi
}

while IFS= read -r request || [[ -n $request ]]; do
    thread_id=$(jq -r --arg uri "$uri" '
        select(.method == "resources/read" and .params.uri == $uri)
        | .params._meta["com.openai/codex-statusline-state"].thread.id
        | select(type == "string") | select(test("^[A-Za-z0-9-]+$"))
    ' <<< "$request" 2>/dev/null) || thread_id=''
    request_stats=$empty_stats
    if [[ -n $thread_id ]]; then
        read_cache_stats "$thread_id"
        request_stats=$stats
    fi

    jq -Rc --unbuffered --arg uri "$uri" --argjson stats "$request_stats" '
  def tint($color): {type: "text", props: {color: $color}, children: [.]};
  def dim: tint("status-metadata");
  def human:
    if . >= 1000000 then "\((. / 100000 | round) / 10)M"
    elif . >= 1000 then "\(. / 1000 | floor)k"
    else tostring end;
  def money:
    (. * 100 | round) as $c
    | "\($c / 100 | floor).\(("0" + ($c % 100 | tostring))[-2:])";

  def duration:
    if . < 60 then "\(.)s"
    elif . < 3600 then "\((. / 60) | floor)m\(. % 60)s"
    else "\((. / 3600) | floor)h\(((. % 3600) / 60) | floor)m" end;

  def clamp_pct: if . < 0 then 0 elif . > 100 then 100 else . end;
  def qbadge($label; $pct):
    ($pct | clamp_pct) as $p
    | "\($label) \($p)%" | tint(
        if   $p <= 20 then "#d78787"
        elif $p <= 50 then "#d7af5f"
        else "#87af87" end);
  def window_active($w):
    ($w | type) == "object"
    and (($w.used_percent // $w.used_percentage) | type) == "number"
    and (($w.resets_at | type) != "number" or $w.resets_at > (now | floor));
  def window_label($w; $default):
    ($w.window_minutes // $w.window_duration_mins // null) as $mins
    | if ($mins | type) != "number" then $default
      elif $mins >= 7200 then "7d"
      elif $mins >= 60 and ($mins % 60) == 0 then "\($mins / 60 | floor)h"
      else $default end;
  def quota($rl):
    if ($rl | type) != "object" then empty
    else
      ($rl.five_hour // $rl.primary // null) as $first
      | ($rl.seven_day // $rl.weekly // $rl.secondary // null) as $second
      | [
          (if window_active($first) then
             qbadge(
               (if $rl.five_hour != null then "5h" else window_label($first; "5h") end);
               (100 - ($first.used_percent // $first.used_percentage)) | round
             )
           else empty end),
          (if window_active($second) then
             qbadge(
               (if $rl.seven_day != null or $rl.weekly != null then "7d" else window_label($second; "7d") end);
               (100 - ($second.used_percent // $second.used_percentage)) | round
             )
           else empty end)
        ]
      | if length == 0 then empty
        elif length == 1 then .[0]
        else {type: "text", children: [.[0], (" · " | dim), .[1]]}
        end
    end;

  # Use elapsed time since the last model response as a cache-age estimate.
  # The provider reports historical hits, not a guaranteed future expiration.
  def cache:
    if $stats.count == 0 or $stats.last_ts == null then "cache ?" | dim
    else
      ([(now | floor) - $stats.last_ts, 0] | max) as $elapsed
      | ($elapsed | duration) as $dur
      | {type: "text", children: [
          (if $stats.count > 1 and ($stats.last_hit | not) then
             "⊘ miss · \($dur)" | tint("#d78787")
           elif $elapsed >= 300 then "⚠ \($dur)" | tint("#d78787")
           elif $elapsed >= 180 then "⚠ \($dur)" | tint("#d7af5f")
           else $dur | tint("#87af87") end),
          (if $stats.misses > 0 then " ", ("miss \($stats.misses)" | tint("#d78787")) else empty end),
          (if $stats.cold > 0 then " ", ("(cold \($stats.cold | human))" | dim) else empty end)
        ]}
    end;

  # Render only fields supplied for this thread. Cache reads do not count twice.
  def render:
    (.rate_limits // .thread.rate_limits // $stats.rate_limits) as $rl
    | .thread
    | .model.reasoning_level as $effort
    | .usage.context.used_percentage as $ctx
    | .usage.total as $t
    | .usage.cost.total_cost_usd as $usd
    | [
        (if (.name // "") != "" then {type: "bold", children: [.name]} else empty end),
        {type: "text", children: [
          ((.model.display_name // .model.id // "Codex") | tint("#87afd7")),
          (if ($effort // "") != "" then " (\($effort))" | dim else empty end)
        ]},
        (if $ctx != null then
          "ctx \($ctx | floor)%" | tint(
            if $ctx >= 80 then "#d78787" elif $ctx >= 50 then "#d7af5f" else "#af87d7" end)
        else empty end),
        cache,
        (if $t != null then
          ($t.total_input_tokens - $t.cache_read_input_tokens + $t.output_tokens) as $total
          | {type: "text", children: [
              ($total | human), (" tok" | dim),
              (if $usd != null then " ($\($usd | money))" | dim else empty end)
            ]}
        elif $usd != null then "$\($usd | money)" | dim
        else empty end),
        quota($rl)
      ]
    | {type: "text", props: {preserveWhitespace: true},
       children: [first, (.[1:][] | (" │ " | dim), .)]};

  def fail($code; $message): {error: {code: $code, message: $message}};
  def respond:
    if .method == "initialize" then
      {result: {protocolVersion: "2025-06-18", capabilities: {tools: {}, resources: {}},
                serverInfo: {name: "agentmux_footer", version: "1.0"}}}
    elif .method == "ping" then {result: {}}
    elif .method == "tools/list" then
      {result: {tools: [{
        name: "statusline", title: "AgentMux footer",
        description: "Display thread, model, context, cache age, token usage and remaining quota.",
        inputSchema: {type: "object", properties: {}},
        _meta: {"openai/ui": {entrypoints: [{type: "statusline", resourceUri: $uri}]}}
      }]}}
    elif .method == "tools/call" and .params.name == "statusline" then
      {result: {content: [{type: "text", text: $uri}]}}
    elif .method == "resources/list" then
      {result: {resources: [{name: "footer", uri: $uri, mimeType: "application/json"}]}}
    elif .method == "resources/templates/list" then {result: {resourceTemplates: []}}
    elif .method == "resources/read" and .params.uri == $uri then
      (.params._meta["com.openai/codex-statusline-state"] | render) as $tree
      | {result: {contents: [{uri: $uri, mimeType: "application/json", text: ($tree | tojson)}]}}
    elif .method == "resources/read" or .method == "tools/call" then
      fail(-32602; "Invalid parameters")
    else fail(-32601; "Method not found") end;

  try (fromjson
    | if type != "object" or (.method | type) != "string" then
        {jsonrpc: "2.0", id: null} + fail(-32600; "Invalid request")
      elif has("id") then
        {jsonrpc: "2.0", id} + (try respond catch fail(-32602; "Invalid parameters"))
      else empty end)
  catch ({jsonrpc: "2.0", id: null} + fail(-32700; "Parse error"))
' <<< "$request"
done
