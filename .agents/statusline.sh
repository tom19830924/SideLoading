#!/usr/bin/env bash
# Antigravity CLI (agy) 狀態列：對話標題、模型、上下文、快取經過時間與冷重寫估算、累計用量、剩餘額度

input=$(cat)

# 定位 transcript.jsonl（相容 agy 1.6.x 回傳 .gemini/antigravity/ 而非 .gemini/antigravity-cli/ 的路徑差異）
tp=$(printf '%s' "$input" | jq -r '.transcript_path // empty')
cid=$(printf '%s' "$input" | jq -r '.conversation_id // .session_id // empty')

transcript=""
if [ -n "$tp" ] && [ -f "$tp" ]; then
  transcript="$tp"
elif [ -n "$tp" ] && [ -f "${tp/\/.gemini\/antigravity\//\/.gemini\/antigravity-cli\/}" ]; then
  transcript="${tp/\/.gemini\/antigravity\//\/.gemini\/antigravity-cli\/}"
elif [ -n "$cid" ] && [ -f "$HOME/.gemini/antigravity-cli/brain/$cid/.system_generated/logs/transcript.jsonl" ]; then
  transcript="$HOME/.gemini/antigravity-cli/brain/$cid/.system_generated/logs/transcript.jsonl"
elif [ -n "$cid" ] && [ -f "$HOME/.gemini/antigravity/brain/$cid/.system_generated/logs/transcript.jsonl" ]; then
  transcript="$HOME/.gemini/antigravity/brain/$cid/.system_generated/logs/transcript.jsonl"
fi

# 從 transcript.jsonl 一次掃描所有 PLANNER_RESPONSE：
# - total：累計 input_tokens + output_tokens（刻意不計 cache_read_tokens，避免重複前綴讓數字暴衝）
# - last_ts / last_hit / cold / misses：追蹤快取狀態、距離上次呼叫時間與冷重寫大小
stats='{"count":0,"total":0,"last_ts":null,"last_hit":false,"cold":0,"misses":0}'
if [ -n "$transcript" ]; then
  parsed=$(jq -nc '
    reduce inputs as $l (
      {count: 0, total: 0, last_ts: null, last_hit: false, cold: 0, misses: 0};
      if $l.type == "PLANNER_RESPONSE" then
        ($l.input_tokens // 0) as $in
        | ($l.output_tokens // 0) as $out
        | ($l.cache_read_tokens // 0) as $cr
        | (($l.created_at // null)
           | if type == "string" then (sub("\\.[0-9]+Z$"; "Z") | try fromdateiso8601 catch null) else null end) as $ts
        | .count += 1
        | .total += ($in + $out)
        | .last_ts = ($ts // .last_ts)
        | .last_hit = ($cr > 0)
        | .cold = ($in + $cr + $out)
        | .misses += (if .count > 1 and $cr == 0 then 1 else 0 end)
      else . end
    )
  ' "$transcript" 2>/dev/null) && [ -n "$parsed" ] && stats="$parsed"
fi

printf '%s' "$input" | jq -r --argjson now "$(date +%s)" --argjson st "$stats" '
  def e(n): "\u001b[" + n + "m" + . + "\u001b[0m";
  def dim:    e("2");        # 次要資訊
  def sep:    e("2");        # 分隔線，跟著主題走
  def name:   e("1");        # 對話標題，粗體（不綁顏色，深淺主題都安全）
  def model:  e("38;5;110"); # 柔和的藍
  def ok:     e("38;5;108"); # 柔和的綠
  def ctxc:   e("38;5;140"); # 柔和的紫，跟快取的綠區隔
  def warn:   e("38;5;179"); # 柔和的琥珀
  def bad:    e("38;5;174"); # 柔和的紅

  # 484000 -> "484k"、1200000 -> "1.2M"
  def human:
    if   . >= 1000000 then "\((. / 100000 | round) / 10)M"
    elif . >= 1000    then "\(. / 1000 | floor)k"
    else "\(.)" end;

  # 7.6265 -> "7.63"
  def money:
    (. * 100 | round) as $c
    | "\($c / 100 | floor).\($c % 100 | tostring | if length == 1 then "0" + . else . end)";

  # 45 -> "45s"、192 -> "3m12s"、4500 -> "1h15m"
  def duration:
    if   . < 60   then "\(.)s"
    elif . < 3600 then "\((. / 60) | floor)m\(. % 60)s"
    else "\((. / 3600) | floor)h\(((. % 3600) / 60) | floor)m" end;

  def clamp_pct: if . < 0 then 0 elif . > 100 then 100 else . end;
  def qbadge($label; $pct):
    ($pct | clamp_pct) as $p
    | "\($label) \($p)%"
    | if   $p <= 20 then bad
      elif $p <= 50 then warn
      else ok end;
  def active_bucket($b):
    ($b | type) == "object"
    and (($b.disabled // false) | not)
    and ($b.remaining_fraction | type) == "number";
  def pick_quota($q; $is_3p; $win):
    if ($q | type) != "object" then null
    else
      ($q | to_entries | map(select(active_bucket(.value)))) as $entries
      | (if $is_3p then
           [ ($entries[] | select(.key == "3p-\($win)")),
             ($entries[] | select(.key | test("(^|[-_])(3p|claude|gpt|openai).*[-_]\($win)$"; "i"))) ]
         else
           [ ($entries[] | select(.key == "gemini-\($win)")),
             ($entries[] | select(.key | test("gemini.*[-_]\($win)$"; "i"))),
             ($entries[] | select((.key | test("(^|[-_])\($win)$"; "i")) and (.key | test("(^|[-_])(3p|claude|gpt|openai)"; "i") | not))) ]
         end)
      | first // null
      | if . != null then .value else null end
    end;

  (" " + ("│" | sep) + " ") as $s
  | ((.conversation_title // .session_name // "") | if type == "string" then . else "" end) as $raw_title
  | (if $raw_title != "" then ($raw_title | name) + $s else "" end) as $title

  | ((.model.display_name // .model.name // .model.id // (if (.model | type) == "string" then .model else "agy" end)) // "agy") as $raw_model
  | (if ($raw_model | test(" \\([^)]+\\)$")) then
       ($raw_model | capture("^(?<base>.*)(?<tail> \\([^)]+\\))$")) as $parts
       | ($parts.base | model) + ($parts.tail | dim)
     else
       ($raw_model | model)
       + ((.effort.level // .model.effort // "") | if . != "" then (" (\(.))" | dim) else "" end)
     end) as $m

  | ((.context_window.used_percentage // .context_window.current_usage.used_percentage // 0) | floor) as $ctx
  | (if   $ctx >= 80 then "ctx \($ctx)%" | bad
     elif $ctx >= 50 then "ctx \($ctx)%" | warn
     else "ctx \($ctx)%" | ctxc end) as $ctxs

  | (if $st.count == 0 or $st.last_ts == null then
       "cache ?" | dim
     else
       ([$now - $st.last_ts, 0] | max) as $elapsed
       | ($elapsed | duration) as $dur
       | (if $st.count > 1 and ($st.last_hit | not) then
            "⊘ miss · \($dur)" | bad
          elif $elapsed >= 300 then
            "⚠ \($dur)" | bad
          elif $elapsed >= 180 then
            "⚠ \($dur)" | warn
          else
            $dur | ok
          end) as $state
       | (if $st.misses > 0 then " " + ("miss \($st.misses)" | bad) else "" end) as $miss
       | (if $st.cold > 0 then " " + ("(cold \($st.cold | human))" | dim) else "" end) as $cold
       | $state + $miss + $cold
     end) as $cache

  | (if $st.count > 0 then $st.total
     else ((.context_window.total_input_tokens // 0) + (.context_window.total_output_tokens // 0)) end) as $total
  | (.cost.total_cost_usd // .cost.total_usd // null) as $cost
  | (if ($cost | type) == "number" and $cost > 0 then (" ($\($cost | money))" | dim) else "" end) as $cost_str

  | (($raw_model + " " + (if (.model | type) == "object" then (.model.id // "") else "" end))
     | ascii_downcase
     | test("claude|opus|sonnet|haiku|fable|gpt|openai|codex|\\bo[134]\\b")) as $is_3p
  | pick_quota(.quota; $is_3p; "5h") as $q5
  | pick_quota(.quota; $is_3p; "weekly") as $q7
  | ([ (if $q5 != null then qbadge("5h"; ($q5.remaining_fraction * 100) | round) else empty end),
       (if $q7 != null then qbadge("7d"; ($q7.remaining_fraction * 100) | round) else empty end) ]
     | if length > 0 then $s + join(" · " | dim) else "" end) as $quota

  | $title
  + $m
  + $s + $ctxs
  + $s + $cache
  + $s + ($total | human) + (" tok" | dim) + $cost_str
  + $quota
'
