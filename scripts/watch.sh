#!/usr/bin/env bash
# Prints one line every 2 seconds: queue depth, campaign progress, provider score, send rate.
# Usage: scripts/watch.sh CAMPAIGN_ID
set -euo pipefail

API="${API:-http://localhost:8080}"
PROVIDER="${PROVIDER:-http://localhost:8081}"
ID="${1:?usage: watch.sh CAMPAIGN_ID}"

printf '%-8s %-9s %-7s %-6s %-10s %-9s %-6s %-6s %-6s %-6s %s\n' \
  time state waiting inflt delivered failed sent dupes dedup 429s msg/s
prev_sent=$(curl -sf "$PROVIDER/stats" | jq .sent)
prev_ms=$(date +%s%3N)
while true; do
  q=$(curl -sf "$API/queue")
  c=$(curl -sf "$API/campaigns/$ID")
  p=$(curl -sf "$PROVIDER/stats")
  sent=$(jq .sent <<<"$p")
  # Rate over the REAL time since the last line: through a port-forward one loop takes 3-5 s, not 2.
  now_ms=$(date +%s%3N)
  rate=$(( (sent - prev_sent) * 1000 / ( (now_ms - prev_ms) > 0 ? (now_ms - prev_ms) : 1 ) ))
  prev_ms=$now_ms
  printf '%-8s %-9s %-7s %-6s %-10s %-9s %-6s %-6s %-6s %-6s %s\n' \
    "$(date +%H:%M:%S)" \
    "$(jq -r .state <<<"$c")" \
    "$(jq .waiting <<<"$q")" "$(jq .processing <<<"$q")" \
    "$(jq .delivered <<<"$c")/$(jq .total <<<"$c")" "$(jq .failed <<<"$c")" \
    "$sent" "$(jq .duplicateDeliveries <<<"$p")" "$(jq .dedupedByKey <<<"$p")" \
    "$(jq .rejected429 <<<"$p")" "$rate"
  prev_sent=$sent
  [[ "$(jq -r .state <<<"$c")" == COMPLETED ]] && break
  sleep 2
done
