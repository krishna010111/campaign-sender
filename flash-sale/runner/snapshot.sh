#!/bin/bash
# End-of-phase snapshots: the evidence that a 5-second time series can't show.
#   snapshot.sh PHASE [SINCE_SECONDS]
# Writes into results/<run>/snapshots/<PHASE>/:
#   pg_top_queries.csv   pg_stat_statements: which queries took the database's time in this phase
#   pg_activity.txt      what every connection was doing at the end (waits, locks)
#   explain_orders.txt   the orders query plan (scenario 5)
#   redis_commandstats.txt, redis_hotkeys.txt, redis_bigkeys.txt
#   k8s.txt              pods, HPA, nodes, recent events
#   app_logs.txt         error lines from the shop pods, grouped and counted
set -uo pipefail
source "$(dirname "$0")/lib.sh"

PHASE=$1
SINCE=${2:-600}
D="$RESULTS/snapshots/$PHASE"
mkdir -p "$D"

pg -A -F, -c "SELECT calls, round(total_exec_time::numeric,1) AS total_ms, round(mean_exec_time::numeric,2) AS mean_ms,
                     round(max_exec_time::numeric,1) AS max_ms, rows,
                     regexp_replace(left(query, 160), '\s+', ' ', 'g') AS query
              FROM pg_stat_statements WHERE dbid = (SELECT oid FROM pg_database WHERE datname = 'shop')
              ORDER BY total_exec_time DESC LIMIT 15" > "$D/pg_top_queries.csv" 2>&1
pg -c "SELECT pg_stat_statements_reset()" >/dev/null 2>&1

pg -c "SELECT state, wait_event_type, wait_event, count(*), round(max(extract(epoch FROM now()-query_start))::numeric,2) AS max_s,
              left(max(query), 80) AS sample_query
       FROM pg_stat_activity WHERE backend_type = 'client backend' AND pid <> pg_backend_pid()
       GROUP BY 1,2,3 ORDER BY 4 DESC" > "$D/pg_activity.txt" 2>&1

pg -c "EXPLAIN (ANALYZE, BUFFERS) SELECT id, status, total_cents, created_at FROM orders WHERE customer_id = 4242
       ORDER BY created_at DESC LIMIT 20" > "$D/explain_orders.txt" 2>&1

{
  echo "# INFO commandstats (since the previous phase)"; rcli INFO commandstats
  echo; echo "# INFO cpu"; rcli INFO cpu
  echo; echo "# INFO stats"; rcli INFO stats
} > "$D/redis_commandstats.txt" 2>&1
rcli CONFIG RESETSTAT >/dev/null 2>&1
{
  echo "# Top keys by access frequency (LFU counter, logarithmic: 255 = extremely hot)"
  rcli --hotkeys 10
} > "$D/redis_hotkeys.txt" 2>&1
{
  echo "recent:1 length: $(rcli LLEN recent:1)  memory: $(rcli MEMORY USAGE recent:1) bytes"
  echo "product:1 memory: $(rcli MEMORY USAGE product:1) bytes"
} > "$D/redis_bigkeys.txt" 2>&1

{
  echo "# pods"; kubectl -n shop get pods -o wide
  echo; echo "# hpa"; kubectl -n shop describe hpa shop | sed -n '/Metrics:/,$p'
  echo; echo "# nodes"; kubectl get nodes -L role -o wide
  echo; echo "# events (shop namespace, newest last)"; kubectl -n shop get events --sort-by=.lastTimestamp | tail -40
} > "$D/k8s.txt" 2>&1

{
  echo "# Error and warning lines from all shop pods in the last ${SINCE}s, grouped (count, message)."
  for p in $(kubectl -n shop get pods -l app=shop -o name 2>/dev/null); do
    kubectl -n shop logs "$p" --since="${SINCE}s" 2>/dev/null
  done | grep -E 'WARN|ERROR' \
       | sed -E 's/^[0-9T:.+-]+ +//; s/\[[^]]*exec-[0-9]+\]/[exec-N]/; s/[0-9]{3,}ms/Nms/g; s/(waiting|total|active|idle)=[0-9]+/\1=N/g' \
       | cut -c1-260 | sort | uniq -c | sort -rn | head -25
} > "$D/app_logs.txt" 2>&1

# Host metrics: vmstat from the data hosts (whole file each time; small).
for h in postgres:$PG_IP redis:$REDIS_IP; do
  curl -s --max-time 5 "http://${h#*:}:9100/vmstat.log" -o "$RESULTS/vmstat_${h%%:*}.log" || true
done
log "snapshot $PHASE done"
