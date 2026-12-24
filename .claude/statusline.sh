#!/usr/bin/env bash
# Claude Code 狀態列：session 名稱、模型、上下文、prompt cache 倒數、累計用量、剩餘額度

input=$(cat)

# 累計 token 自己從 transcript 加總：statusline 的 JSON 只給「目前上下文」，沒有累計值。
# 刻意不計 cache_read：那是同一份前綴被重複讀取，算進去會讓數字暴衝到千萬級而失去意義。
tp=$(printf '%s' "$input" | jq -r '.transcript_path // empty')
total=0
if [ -n "$tp" ] && [ -f "$tp" ]; then
  total=$(jq -n 'reduce inputs as $l (0;
    . + (($l.message.usage // null) as $u
         | if $u == null then 0
           else ($u.input_tokens // 0) + ($u.cache_creation_input_tokens // 0)
              + ($u.output_tokens // 0)
           end))' "$tp" 2>/dev/null) || total=0
  [ -z "$total" ] && total=0
fi

printf '%s' "$input" | jq -r --argjson now "$(date +%s)" --argjson total "$total" '
  def e(n): "\u001b[" + n + "m" + . + "\u001b[0m";
  def dim:    e("2");        # 次要資訊
  def sep:    e("2");        # 分隔線，跟著主題走
  def name:   e("1");        # session 名稱，粗體（不綁顏色，深淺主題都安全）
  def model:  e("38;5;110"); # 柔和的藍
  def ok:     e("38;5;108"); # 柔和的綠
  def ctxc:   e("38;5;140"); # 柔和的紫，跟倒數的綠區隔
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

  def clamp_pct: if . < 0 then 0 elif . > 100 then 100 else . end;
  def qbadge($label; $pct):
    ($pct | clamp_pct) as $p
    | "\($label) \($p)%"
    | if   $p <= 20 then bad
      elif $p <= 50 then warn
      else ok end;
  def quota_entry($label; $w):
    if ($w | type) == "object"
       and ($w.used_percentage | type) == "number"
       and (($w.resets_at | type) != "number" or $w.resets_at > $now)
    then qbadge($label; (100 - $w.used_percentage) | round)
    else empty end;

  (" " + ("│" | sep) + " ") as $s
  | ((.context_window.used_percentage // 0) | floor) as $ctx
  | .prompt_cache as $pc
  | ($pc.warm // false) as $hot

  | ((.model.display_name | model)
     + (if .effort.level then (" (\(.effort.level))" | dim) else "" end)) as $m

  | (if   $ctx >= 80 then "ctx \($ctx)%" | bad
     elif $ctx >= 50 then "ctx \($ctx)%" | warn
     else "ctx \($ctx)%" | ctxc end) as $ctxs

  | (if $pc == null or ($pc.caching_observed | not) then "cache ?" | dim
     else ($pc.expires_at | if . then " → " + (localtime | strftime("%H:%M:%S")) else "" end) as $at
       # 已冷（回報 warm=false、沒有到期時間、或時間已過）一律當 0 秒，不顯示負數
       | (if ($hot | not) or $pc.expires_at == null then 0 else $pc.expires_at - $now end) as $l
       | if   $l <= 0  then "⊘ 0s\($at)" | bad
         elif $l <  60 then "⚠ \($l)s\($at)" | warn
         else "\($l)s\($at)" | ok end
     end) as $cache

  # (5m, cold 134k)：冷掉的話下一則訊息要重寫多少 token
  | ($pc.recache_tokens_if_cold // 0) as $rc
  | ("(" + ($pc.ttl // "?")
      + (if $rc > 0 then ", cold " + ($rc | human) else "" end)
      + ")" | dim) as $ttlinfo

  | (if ($pc.misses // 0) > 0 then " " + ("miss \($pc.misses)" | bad) else "" end) as $miss
  | (if .session_name then (.session_name | name) + $s else "" end) as $title
  | ([quota_entry("5h"; .rate_limits.five_hour),
      quota_entry("7d"; .rate_limits.seven_day)]
     | if length > 0 then $s + join(" · " | dim) else "" end) as $quota

  | $title
  + $m
  + $s + $ctxs
  + $s + $cache + $miss + " " + $ttlinfo
  + $s + ($total | human) + (" tok" | dim) + (" ($\(.cost.total_cost_usd // 0 | money))" | dim)
  + $quota
'
