#!/bin/bash
# Helpers for run.sh. Sourced, not executed.
#
# Conventions: every helper logs, none of them exits the script. run.sh decides what's fatal.

LAB_DIR=${LAB_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}   # .../flash-sale
RESULTS=${RESULTS:-$LAB_DIR/results/${RUN_ID:-local}}
WORK=${WORK:-/var/tmp/flash-work}                                     # raw files that are NOT pushed
mkdir -p "$RESULTS" "$WORK"
export TF="terraform -chdir=$LAB_DIR/infra"

log() { echo "$(date -u +%H:%M:%S) $*" | tee -a "$RESULTS/runner-events.log"; }

# events.csv is what the report uses to draw phase boundaries and "fix applied here" markers.
PHASE_FILE=${PHASE_FILE:-$WORK/phase}

event() {
  [[ -f "$RESULTS/events.csv" ]] || echo "ts,phase,event" > "$RESULTS/events.csv"
  echo "$(date +%s),$(cat "$PHASE_FILE" 2>/dev/null || echo -),$*" >> "$RESULTS/events.csv"
  log "event: $*"
}

# set_phase NAME [DURATION_S] [DESCRIPTION]: also writes phase.json for the live dashboard
set_phase() {
  echo "$1" > "$PHASE_FILE"
  python3 -c 'import json,sys,time; json.dump({"phase": sys.argv[1], "duration": int(sys.argv[2]), "desc": sys.argv[3], "started": int(time.time())}, open(sys.argv[4], "w"))' \
    "$1" "${2:-0}" "${3:-}" "$(dirname "$PHASE_FILE")/phase.json" 2>/dev/null
  [[ "$1" == gap ]] || event "phase-start $1"
}

time_left() { echo $(( DEADLINE_EPOCH - $(date +%s) )); }

# ------------------------------------------------------------------------------------------------
# Publishing results to GitHub. Only the results folder is ever committed by the runner.
# ------------------------------------------------------------------------------------------------
# The results folder keeps growing while we publish (the collector appends every 5 s), so we never
# commit from the working clone. Each publish copies the folder into a separate clone ($WORK/pub),
# commits there, rebases on whatever is on GitHub (e.g. the report the GitHub Action generated)
# and pushes. Files the Action added are kept: we copy over, we never delete.
publish() {
  local msg="$1"
  [[ -n "${PUBLISH_URL:-}" || ( -n "${GH_TOKEN:-}" && -n "${REPO:-}" ) ]] || { log "publish skipped (no GH_TOKEN): $msg"; return 0; }
  (
    flock -w 180 9 || { echo "publish: lock timeout"; exit 1; }
    local pub=$WORK/pub url=${PUBLISH_URL:-"https://x-access-token:${GH_TOKEN:-}@github.com/${REPO:-}.git"}
    if [[ ! -d "$pub/.git" ]]; then
      git clone -q --depth 1 -b "$BRANCH" "$url" "$pub" >/dev/null 2>&1 || { echo "publish: clone failed"; exit 1; }
    fi
    cp -f /var/log/flash-runner.log "$RESULTS/runner.log" 2>/dev/null || true
    mkdir -p "$pub/flash-sale/results/$RUN_ID"
    cp -a "$RESULTS/." "$pub/flash-sale/results/$RUN_ID/"
    cd "$pub" || exit 1
    git add -A -f "flash-sale/results/$RUN_ID" >/dev/null 2>&1
    git -c user.name="flash-sale runner" -c user.email="runner@flash-sale.invalid" \
      commit -q -m "results $RUN_ID: $msg" >/dev/null 2>&1 || true
    for attempt in 1 2 3 4 5; do
      if git fetch -q --depth 1 origin "$BRANCH" >/dev/null 2>&1 \
         && git -c user.name="flash-sale runner" -c user.email="runner@flash-sale.invalid" rebase -q "origin/$BRANCH" >/dev/null 2>&1 \
         && git push -q origin "HEAD:$BRANCH" >/dev/null 2>&1; then
        echo "$(date -u +%H:%M:%S) published: $msg"; exit 0
      fi
      git rebase --abort >/dev/null 2>&1 || true
      sleep $(( attempt * 4 ))
    done
    echo "$(date -u +%H:%M:%S) publish FAILED: $msg"; exit 1
  ) 9>"$WORK/.publish.lock" | tee -a "$RESULTS/runner-events.log"
}

# ------------------------------------------------------------------------------------------------
# Redis, Postgres, Kubernetes
# ------------------------------------------------------------------------------------------------
rcli() { python3 "$LAB_DIR/runner/rcli.py" "$REDIS_IP" "$@"; }

# psql as the superuser (collector, snapshots, DDL) and as the app user
pg()     { PGPASSWORD="$DB_PASSWORD" psql -X -v ON_ERROR_STOP=1 -h "$PG_IP" -U postgres -d shop "$@"; }
pg_app() { PGPASSWORD="$DB_PASSWORD" psql -X -v ON_ERROR_STOP=1 -h "$PG_IP" -U shop -d shop "$@"; }

# flags k=v k=v ...   writes shop:flags in Redis; every pod picks them up within 2 s
flags() {
  local args=()
  for kv in "$@"; do args+=("${kv%%=*}" "${kv#*=}"); done
  rcli HSET shop:flags "${args[@]}" >/dev/null && event "flags $*"
  sleep 4
}

FIXED_FLAGS=(localCache=true localCacheMs=1000 recentMode=bounded viewsMode=batched cacheTtlSec=30 ttlJitter=true
  singleFlight=true staleWhileRevalidate=true dbPoolSize=8 dbConnTimeoutMs=1000 inventoryMode=atomic
  paymentLatencyMs=40 ordersQuery=join maxInFlight=0 paymentTimeoutMs=1000 paymentMaxConcurrent=50)

all_fixed() { flags "${FIXED_FLAGS[@]}"; }

shop_pods_ready() {
  kubectl -n shop get pods -l app=shop -o json 2>/dev/null | jq '[.items[] | select(.metadata.deletionTimestamp == null)
    | select(any(.status.conditions[]?; .type == "Ready" and .status == "True"))] | length'
}

app_nodes_ready() {
  kubectl get nodes -l role=app -o json 2>/dev/null | jq '[.items[] | select(any(.status.conditions[]; .type == "Ready" and .status == "True"))] | length'
}

# wait_for "description" timeout_seconds command...   (command must print/return success)
wait_for() {
  local what=$1 timeout=$2; shift 2
  local end=$(( $(date +%s) + timeout ))
  while (( $(date +%s) < end )); do
    if "$@" >/dev/null 2>&1; then log "ready: $what"; return 0; fi
    sleep 5
  done
  log "TIMEOUT waiting for: $what"; return 1
}

pods_at_least() { (( $(shop_pods_ready) >= $1 )); }
nodes_at_least() { (( $(app_nodes_ready) >= $1 )); }

asg_set() {
  aws autoscaling update-auto-scaling-group --auto-scaling-group-name "$APP_ASG" --desired-capacity "$1" \
    && event "asg desired=$1"
}

hpa_set() {  # hpa_set MIN MAX CPU_TARGET
  kubectl -n shop patch hpa shop --type merge -p \
    "{\"spec\":{\"minReplicas\":$1,\"maxReplicas\":$2,\"metrics\":[{\"type\":\"Resource\",\"resource\":{\"name\":\"cpu\",\"target\":{\"type\":\"Utilization\",\"averageUtilization\":$3}}}]}}" >/dev/null \
    && event "hpa min=$1 max=$2 cpu=$3%"
}

# Remove app nodes that run no shop pod, until only $1 are left. Like Cluster Autoscaler's
# scale-down: pick an EMPTY node and terminate exactly that instance (lowering desired with it).
prune_app_nodes() {
  local keep=$1
  local busy nodes n id
  busy=$(kubectl -n shop get pods -l app=shop -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' | sort -u)
  nodes=$(kubectl get nodes -l role=app -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.providerID}{"\n"}{end}')
  local count
  count=$(echo "$nodes" | grep -c . )
  while read -r n id; do
    [[ -z "$n" ]] && continue
    (( count <= keep )) && break
    if ! grep -qx "$n" <<<"$busy"; then
      id=${id##*/}
      # drain first: coredns and metrics-server also live on app nodes and must move to the
      # node we keep before this one disappears
      kubectl drain "$n" --ignore-daemonsets --delete-emptydir-data --force --timeout=90s >/dev/null 2>&1
      log "terminating drained app node $n ($id)"
      aws autoscaling terminate-instance-in-auto-scaling-group --instance-id "$id" --should-decrement-desired-capacity >/dev/null \
        && kubectl delete node "$n" --wait=false >/dev/null 2>&1
      count=$(( count - 1 ))
    fi
  done <<<"$nodes"
  event "pruned app nodes to $keep"
}
