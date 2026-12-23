#!/bin/bash
# Feel the bottlenecks from your laptop: every 2 seconds, call the shop like a user would and print
# status + response time for each request, next to the experiment that is running right now.
#
#   bash laptop-probe.sh SHOP_URL STATUS_URL        (both are in LIVE.md once setup is done)
#   e.g. bash laptop-probe.sh http://shop-123.us-east-1.elb.amazonaws.com http://54.1.2.3:9500
#
# Colours: green < 300 ms (the SLO), yellow < 1 s, red = slower, an error or a timeout (5 s).
# Everything is also written to probe-<date>.csv, so you can compare it with the report later.
# Works with the bash and curl that come with macOS and Linux. Ctrl-C to stop.
SHOP=${1:?usage: laptop-probe.sh SHOP_URL STATUS_URL}
STATUS=${2:-}
SHOP=${SHOP%/}; STATUS=${STATUS%/}
LOG="probe-$(date +%Y%m%d-%H%M).csv"
echo "time,phase,request,status,ms" > "$LOG"

G=$'\033[32m'; Y=$'\033[33m'; R=$'\033[31m'; B=$'\033[1m'; D=$'\033[2m'; N=$'\033[0m'
last_phase=""

probe() {  # probe LABEL METHOD PATH [JSON_BODY]
  local label=$1 method=$2 path=$3 body=${4:-} out code secs ms colour
  if [[ -n "$body" ]]; then
    out=$(curl -s -o /dev/null -m 5 -X "$method" -H 'Content-Type: application/json' -d "$body" \
          -w '%{http_code} %{time_total}' "$SHOP$path" 2>/dev/null)
  else
    out=$(curl -s -o /dev/null -m 5 -w '%{http_code} %{time_total}' "$SHOP$path" 2>/dev/null)
  fi
  code=${out%% *}; secs=${out##* }
  ms=$(awk -v s="${secs:-5}" 'BEGIN { printf "%d", s * 1000 }')
  [[ "$code" == "000" || -z "$code" ]] && code="timeout"
  if [[ "$code" == "200" || "$code" == "409" ]] && (( ms < 300 )); then colour=$G
  elif [[ "$code" == "200" || "$code" == "409" ]] && (( ms < 1000 )); then colour=$Y
  else colour=$R; fi
  printf '%s%-11s %-7s %5sms%s  ' "$colour" "$label" "$code" "$ms" "$N"
  echo "$(date +%H:%M:%S),$phase,$label,$code,$ms" >> "$LOG"
}

while true; do
  phase="?"; desc=""; left=""
  if [[ -n "$STATUS" ]]; then
    j=$(curl -s -m 2 "$STATUS/phase" 2>/dev/null)
    phase=$(printf '%s' "$j" | sed -n 's/.*"phase": *"\([^"]*\)".*/\1/p')
    desc=$(printf '%s' "$j" | sed -n 's/.*"desc": *"\([^"]*\)".*/\1/p')
    left=$(printf '%s' "$j" | sed -n 's/.*"remaining": *\([0-9]*\).*/\1/p')
    [[ -z "$phase" ]] && phase="?"
  fi
  if [[ "$phase" != "$last_phase" ]]; then
    echo
    echo "${B}=== $(date +%H:%M:%S) now: $phase${N} ${D}$desc${N}"
    last_phase=$phase
  fi
  tag=$phase
  [[ -n "$left" && "$left" != "0" ]] && tag="$phase $((left / 60)):$(printf '%02d' $((left % 60)))"
  printf '%s %s[%-16s]%s ' "$(date +%H:%M:%S)" "$D" "$tag" "$N"
  probe "flash-page" GET /api/products/1
  probe "page" GET "/api/products/$(( (RANDOM % 49) + 2 ))"
  probe "checkout" POST /api/checkout "{\"productId\":$(( (RANDOM % 998) + 2 )),\"customerId\":$(( (RANDOM % 50000) + 1 ))}"
  probe "my-orders" GET "/api/orders?customerId=$(( (RANDOM % 50000) + 1 ))"
  echo
  sleep 2
done
