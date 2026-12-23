#!/bin/bash
# The whole lab, unattended, on the runner instance. Started by install.sh; you never run this by hand
# (but you can read it top to bottom: it is the lab plan).
#
#   setup        terraform (ECR + data hosts first, then EKS in the background), image build with Jib,
#                schema + seed, deploy the shop, warm the JVMs          ~30 min
#   baseline     10 min of normal traffic
#   A  hot key + cache stampede        naive 5 min | fixed 5 min
#   B  pool exhaustion + scaling lag   naive 6 min | fixed 6 min   (starts from 1 pod on 1 node)
#   C  row-lock contention             naive 4 min | fixed 4 min
#   D  retry storm (payment brownout)  naive 5 min | fixed 5 min
#   E  missing index + N+1             naive 4 min | fixed 4 min
#
# Results are pushed to GitHub after setup and after every phase, so a lab that ends early still
# leaves everything up to that point. A watchdog stops the experiments before the lab's 2-hour
# permission window closes.
set -uo pipefail

export LAB_DIR
LAB_DIR=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck disable=SC1091
[[ -f /etc/flash-runner.env ]] && source /etc/flash-runner.env
: "${RUN_ID:?RUN_ID missing}" "${DEADLINE_EPOCH:?DEADLINE_EPOCH missing}"
export RUN_ID DEADLINE_EPOCH BRANCH=${BRANCH:-flash-sale}
export RESULTS=$LAB_DIR/results/$RUN_ID WORK=/var/tmp/flash-work PHASE_FILE=/var/tmp/flash-work/phase
export REPO=${REPO:-krishna010111/campaign-sender}
export AWS_REGION=${AWS_REGION:-us-east-1}
export AWS_DEFAULT_REGION=$AWS_REGION
export K6_NO_USAGE_REPORT=true
# shellcheck source=lib.sh
source "$LAB_DIR/runner/lib.sh"
cd "$LAB_DIR" || exit 1

# ---- knobs (override in /etc/flash-runner.env) ------------------------------------------------
BASE_RATE=${BASE_RATE:-40}
RATE_A=${RATE_A:-200}; RATE_B=${RATE_B:-450}; RATE_C=${RATE_C:-100}; RATE_D=${RATE_D:-250}; RATE_E=${RATE_E:-80}
BASELINE_S=${BASELINE_S:-600}
PRE=${PRE:-30}; RAMP=${RAMP:-20}; POST=${POST:-40}
HOLD_A=${HOLD_A:-190}; HOLD_B=${HOLD_B:-270}; HOLD_C=${HOLD_C:-130}; HOLD_D=${HOLD_D:-190}; HOLD_E=${HOLD_E:-130}
REDIS_CPUS=${REDIS_CPUS:-0.1}
MAX_VUS_D=${MAX_VUS_D:-1500}        # a retry storm needs many concurrent clients; each VU costs runner memory
RECENT_SEED=${RECENT_SEED:-3000}
CAP_START=${CAP_START:-60}; CAP_STEP=${CAP_STEP:-60}; CAP_STEPS=${CAP_STEPS:-10}; CAP_STEP_S=${CAP_STEP_S:-50}
MARGIN_S=${MARGIN_S:-420}            # stop starting new work this long before the deadline
EXPERIMENTS=${EXPERIMENTS:-"K A B C D E"}

# What each phase is, and the question to answer BEFORE looking at the dashboards.
declare -A DESC=(
  [baseline]="normal traffic: learn what healthy looks like"
  [capacity]="capacity curve: load steps up every ${CAP_STEP_S}s until latency bends"
  [A-naive]="hot key + cache stampede, NAIVE: everyone reads the same big Redis list, 30 s TTL with no protection"
  [A-fixed]="hot key + cache stampede, FIXED: per-pod 1 s cache, bounded list, single-flight, stale-while-revalidate"
  [B-naive]="pool exhaustion + scaling lag, NAIVE: 1 pod on 1 node, HPA at 80%, pool 30/pod vs 60 DB connections"
  [B-fixed]="pool exhaustion + scaling lag, FIXED: 3 nodes + 2 pods warm, HPA at 50%, pool 8/pod, fail fast"
  [C-naive]="row-lock contention, NAIVE: SELECT FOR UPDATE + payment call inside the transaction"
  [C-fixed]="row-lock contention, FIXED: pay first, then one conditional UPDATE"
  [D-naive]="retry storm, NAIVE: payment provider slows down for 60 s; clients retry instantly, no timeouts"
  [D-fixed]="retry storm, FIXED: backoff + jitter + retry budget, 800 ms timeout, bulkhead, load shedding"
  [E-naive]="missing index + N+1, NAIVE: 'my orders' scans 400k rows and runs ~60 queries per page"
  [E-fixed]="missing index + N+1, FIXED: index created online, one JOIN"
)
declare -A ASK=(
  [baseline]="Note p95 latency, app CPU, Redis CPU and Postgres connections: these are your 'normal'."
  [capacity]="At what request rate will p95 pass 300 ms? Which resource will hit its limit first?"
  [A-naive]="Will Redis or the app pods run out of CPU first? What happens every 30 seconds?"
  [B-naive]="How long until a 3rd pod is Ready? What will the 3rd pod log when it talks to Postgres?"
  [C-naive]="Checkouts are offered at ${RATE_C:-100}/s. How many will succeed per second? Will CPU be high or low?"
  [D-naive]="When the payment provider recovers after 60 s, will the shop recover too? Will product pages (which don't use payments) fail?"
  [E-naive]="Which grows faster: Postgres CPU or queries per second? What will EXPLAIN show?"
)

STATE=$WORK/state.env
ulimit -n 65536 2>/dev/null || true
set_phase setup 0 "setup: building the cluster, data host and shop (no load yet)"
STARTED=$(date +%s)

# ------------------------------------------------------------------------------------------------
# Watchdog and the end of the run
# ------------------------------------------------------------------------------------------------
watchdog() {
  while (( $(time_left) > MARGIN_S - 60 )); do sleep 15; done
  touch "$WORK/STOP"
  log "watchdog: $(time_left)s left, stopping the experiments"
  pkill -INT -f "k6 run" 2>/dev/null
  while (( $(time_left) > 200 )); do compgen -G "$WORK/finished.*" >/dev/null && exit 0; sleep 10; done
  compgen -G "$WORK/finished.*" >/dev/null || { log "watchdog: final publish"; publish "watchdog final (lab time almost over)"; }
}

# During setup nothing else is pushed for ~30 min. A heartbeat every 3 min pushes the event log and
# the tails of the setup logs, so if the runner dies or hangs we can see the last step it reached.
heartbeat() {
  while [[ ! -f "$WORK/setup-ok" ]] && ! compgen -G "$WORK/finished.*" >/dev/null; do
    sleep 180
    for f in "$WORK"/tf.log "$WORK"/tf-eks.log "$WORK"/build.log "$WORK"/helm.log "$WORK"/seed.log; do
      [[ -f "$f" ]] && tail -n 60 "$f" > "$RESULTS/$(basename "$f").tail.txt"
    done
    publish "heartbeat (setup, $(( ($(date +%s) - STARTED) / 60 )) min)"
  done
}

stopping() { [[ -f "$WORK/STOP" ]]; }
fits() { (( $(time_left) - MARGIN_S >= $1 )); }

write_meta() {
  local status=$1
  cat > "$RESULTS/run.json" <<EOF
{
  "run_id": "$RUN_ID",
  "status": "$status",
  "started": $STARTED,
  "deadline": $DEADLINE_EPOCH,
  "updated": $(date +%s),
  "kubernetes_version": "${K8S_VERSION:-}",
  "image": "${IMAGE:-}",
  "postgres_image": "$(curl -s --max-time 3 "http://${PG_IP:-127.0.0.1}:9100/image.txt" 2>/dev/null | sed -n 's/.*postgres=\([^ ]*\).*/\1/p')",
  "redis_image": "$(curl -s --max-time 3 "http://${REDIS_IP:-127.0.0.1}:9100/image.txt" 2>/dev/null | sed -n 's/.*redis=\([^ ]*\).*/\1/p')",
  "redis_cpus": "$REDIS_CPUS",
  "rates": {"base": $BASE_RATE, "A": $RATE_A, "B": $RATE_B, "C": $RATE_C, "D": $RATE_D, "E": $RATE_E},
  "shape_s": {"pre": $PRE, "ramp": $RAMP, "post": $POST, "hold": {"A": $HOLD_A, "B": $HOLD_B, "C": $HOLD_C, "D": $HOLD_D, "E": $HOLD_E}},
  "recent_seed": $RECENT_SEED,
  "capacity": {"start": $CAP_START, "step": $CAP_STEP, "steps": $CAP_STEPS, "step_s": $CAP_STEP_S},
  "slo": {"p95_ms": 300, "success_pct": 99.5},
  "done": "$(cat "$WORK/done" 2>/dev/null | tr '\n' ' ')",
  "skipped": "$(cat "$WORK/skipped" 2>/dev/null | tr '\n' ' ')"
}
EOF
}

finish() {
  local rc=$?
  [[ -f "$WORK/finished.$$" ]] && return
  echo "end" > "$PHASE_FILE"
  touch "$WORK/stop-collector"
  sleep 6
  jobs -p | xargs -r kill 2>/dev/null
  wait 2>/dev/null
  for f in "$WORK"/tf.log "$WORK"/tf-eks.log "$WORK"/build.log "$WORK"/helm.log "$WORK"/seed.log; do
    [[ -f "$f" ]] && tail -n 80 "$f" > "$RESULTS/$(basename "$f").tail.txt"
  done
  if [[ -f "$WORK/setup-ok" ]]; then write_meta "complete"; else write_meta "setup-failed"; fi
  touch "$RESULTS/DONE"
  touch "$WORK/finished.$$"
  publish "run finished (exit $rc)"
}
trap finish EXIT

fail_setup() {
  log "SETUP FAILED: $*"
  {
    echo "# Setup failed: $*"
    echo
    echo "The experiments did not run. The last lines of each log are below and in *.tail.txt."
    for f in "$WORK"/tf.log "$WORK"/tf-eks.log "$WORK"/build.log; do
      [[ -f "$f" ]] && { echo; echo "## $(basename "$f")"; echo '```'; tail -n 40 "$f"; echo '```'; }
    done
  } > "$RESULTS/FAILED.md"
  exit 1
}

# ------------------------------------------------------------------------------------------------
# Setup
# ------------------------------------------------------------------------------------------------
choose_k8s_version() {
  local want=1.36 offered
  offered=$(aws eks describe-cluster-versions --query 'clusterVersions[].clusterVersion' --output text 2>/dev/null | tr '\t' '\n')
  if [[ -z "$offered" ]] || grep -qx "$want" <<<"$offered"; then echo "$want"; else sort -V <<<"$offered" | tail -1; fi
}

tf_apply() {  # tf_apply LOGFILE [extra args]   one retry: IAM roles take a while to propagate
  local logf=$1; shift
  for attempt in 1 2; do
    # shellcheck disable=SC2086
    if $TF apply -input=false -auto-approve $TFVARS "$@" >> "$logf" 2>&1; then return 0; fi
    log "terraform apply failed (attempt $attempt), see $(basename "$logf")"
    sleep 30
  done
  return 1
}

instance_ip() {
  aws ec2 describe-instances --filters "Name=tag:Name,Values=$1" "Name=instance-state-name,Values=pending,running" \
    --query 'Reservations[0].Instances[0].PrivateIpAddress' --output text
}

resume_cleanup() {
  local me old
  me=$(TOKEN=$(curl -s --max-time 2 -X PUT http://169.254.169.254/latest/api/token -H 'X-aws-ec2-metadata-token-ttl-seconds: 60') \
       && curl -s --max-time 2 -H "X-aws-ec2-metadata-token: $TOKEN" http://169.254.169.254/latest/meta-data/instance-id)
  old=$(aws ec2 describe-instances --filters "Name=tag:Name,Values=shop-data,shop-postgres,shop-redis,flash-runner" \
          "Name=instance-state-name,Values=pending,running,stopped" --query 'Reservations[].Instances[].InstanceId' --output text \
        | tr '\t' '\n' | grep -v "^${me:-none}$" | tr '\n' ' ')
  if [[ -n "${old// /}" ]]; then
    log "resume: terminating the previous run's instances: $old"
    # shellcheck disable=SC2086
    aws ec2 terminate-instances --instance-ids $old >/dev/null
    # wait until they leave 'running', so instance_ip() can't pick an old host
    # shellcheck disable=SC2086
    aws ec2 wait instance-terminated --instance-ids $old 2>/dev/null || sleep 30
  fi
}

# What terraform would still have done for EKS: the two security group rules that failed before.
# Everything else (cluster, access entries, launch templates, node ASGs) exists already.
resume_eks() {
  local sg cidr
  sg=$(aws eks describe-cluster --name shop --query cluster.resourcesVpcConfig.clusterSecurityGroupId --output text) || return 1
  cidr=$(aws ec2 describe-vpcs --filters Name=is-default,Values=true --query 'Vpcs[0].CidrBlock' --output text) || return 1
  for spec in "30000:32767:k6 on the runner to the shop NodePort" "8080:8080:runner scrapes pod metrics"; do
    IFS=: read -r from to desc <<<"$spec"
    out=$(aws ec2 authorize-security-group-ingress --group-id "$sg" --ip-permissions \
      "IpProtocol=tcp,FromPort=$from,ToPort=$to,IpRanges=[{CidrIp=$cidr,Description=\"$desc\"}]" 2>&1) \
      || grep -q InvalidPermission.Duplicate <<<"$out" || { echo "$out"; return 1; }
  done
  aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names shop-app \
    --query 'AutoScalingGroups[].[AutoScalingGroupName,DesiredCapacity]' --output text
  # B needs all 3 app nodes at the start of the run
  aws autoscaling update-auto-scaling-group --auto-scaling-group-name shop-app --desired-capacity 3
}

# k6 sends traffic to the NodePort of every Ready app node (any node forwards to any pod).
# Recomputed before each phase because scenario B removes and adds nodes.
refresh_targets() {
  local ips
  ips=$(kubectl get nodes -l role=app -o json 2>/dev/null | jq -r '[.items[]
        | select(any(.status.conditions[]; .type == "Ready" and .status == "True"))
        | .status.addresses[] | select(.type == "InternalIP") | "http://\(.address):30080"] | join(",")')
  [[ -n "$ips" ]] && TARGETS=$ips
  export TARGETS
  log "load targets: $TARGETS"
}

# Public shop URL for your laptop (ALB, only your IP). Non-fatal.
expose_shop() {
  SHOP_URL=""
  if [[ -z "${LAPTOP_IP:-}" ]]; then log "no LAPTOP_IP: no public shop URL"; return 0; fi
  local tf="terraform -chdir=$LAB_DIR/infra/edge"
  if $tf init -input=false > "$WORK/tf-edge.log" 2>&1 \
     && $tf apply -input=false -auto-approve -var "laptop_cidr=${LAPTOP_IP}/32" >> "$WORK/tf-edge.log" 2>&1; then
    SHOP_URL=$($tf output -raw shop_url)
    log "public shop URL (your IP only): $SHOP_URL"
  else
    log "WARNING: load balancer failed (see tf-edge.log.tail.txt); no public shop URL, the lab continues"
    tail -n 40 "$WORK/tf-edge.log" > "$RESULTS/tf-edge.log.tail.txt"
  fi
  export SHOP_URL
}

# LIVE.md: the links you need while the lab runs, pushed with "setup done".
write_live() {
  local ip t=$(( $(date +%s) )) line x
  ip=$(TOKEN=$(curl -s --max-time 2 -X PUT http://169.254.169.254/latest/api/token -H 'X-aws-ec2-metadata-token-ttl-seconds: 60') \
       && curl -s --max-time 2 -H "X-aws-ec2-metadata-token: $TOKEN" http://169.254.169.254/latest/meta-data/public-ipv4)
  {
    echo "# Live: run $RUN_ID"
    echo
    echo "| What | Link |"
    echo "|---|---|"
    echo "| Grafana dashboard | http://$ip:3000 (your IP only) |"
    echo "| Shop | ${SHOP_URL:-not available}/api/products/1 |"
    echo "| Current phase (JSON) | http://$ip:9500/phase |"
    echo
    echo "On your laptop:"
    echo
    echo '```bash'
    echo "curl -fsSL https://raw.githubusercontent.com/$REPO/$BRANCH/flash-sale/laptop-probe.sh -o laptop-probe.sh"
    echo "bash laptop-probe.sh ${SHOP_URL:-http://SHOP-URL} http://$ip:9500"
    echo '```'
    echo
    echo "## Plan (times are estimates, UTC)"
    echo
    echo "| Starts ~ | Phase | What | Predict before it starts |"
    echo "|---|---|---|---|"
    for x in baseline capacity A-naive A-fixed B-naive B-fixed C-naive C-fixed D-naive D-fixed E-naive E-fixed; do
      case $x in
        baseline) line=$BASELINE_S ;; capacity) line=$(( CAP_STEPS * CAP_STEP_S + 60 )) ;;
        A-*) line=$(( PRE + 2*RAMP + HOLD_A + POST + 50 )) ;; B-*) line=$(( PRE + 2*RAMP + HOLD_B + POST + 300 )) ;;
        C-*) line=$(( PRE + 2*RAMP + HOLD_C + POST + 50 )) ;; D-*) line=$(( PRE + 2*RAMP + HOLD_D + POST + 50 )) ;;
        E-*) line=$(( PRE + 2*RAMP + HOLD_E + POST + 50 )) ;;
      esac
      echo "| $(date -u -d "@$t" +%H:%M) | $x | ${DESC[$x]} | ${ASK[$x]:-} |"
      t=$(( t + line ))
    done
  } > "$RESULTS/LIVE.md"
}

build_image() {
  log "building the shop image with Jib -> $IMAGE"
  ( cd shop && mvn -B -q -DskipTests package jib:build -Dimage.registry="$REGISTRY" -Dimage.tag="$RUN_ID" \
      -Djib.to.auth.username=AWS -Djib.to.auth.password="$(aws ecr get-login-password)" ) > "$WORK/build.log" 2>&1
}

db_setup() {
  wait_for "postgres host" 480 curl -sf --max-time 3 "http://$PG_IP:9100/ready" || return 1
  wait_for "postgres accepts connections" 180 pg -c "SELECT 1" || return 1
  pg -q -c "DO \$\$ BEGIN CREATE ROLE shop LOGIN PASSWORD '$DB_PASSWORD'; EXCEPTION WHEN duplicate_object THEN NULL; END \$\$" \
        -c "ALTER DATABASE shop OWNER TO shop" -c "ALTER SCHEMA public OWNER TO shop" \
        -c "CREATE EXTENSION IF NOT EXISTS pg_stat_statements" -c "GRANT pg_read_all_stats TO shop" || return 1
  log "loading schema and seed data"
  pg_app -q -f db/schema.sql -f db/seed.sql > "$WORK/seed.log" 2>&1 || { tail -5 "$WORK/seed.log"; return 1; }
  log "seeded: $(pg -At -c "SELECT (SELECT count(*) FROM products)||' products, '||(SELECT count(*) FROM reviews)||' reviews, '||(SELECT count(*) FROM orders)||' orders'")"
}

redis_setup() {
  wait_for "redis host" 480 curl -sf --max-time 3 "http://$REDIS_IP:9100/ready" || return 1
  wait_for "redis answers" 120 rcli PING || return 1
  log "recent:1 seeded with $(rcli --seed-recent "$RECENT_SEED") entries"
}

# metrics-server feeds the HPA. Installed without --wait, then checked with `kubectl top`:
# if the kubelets' serving certificates aren't trusted, retry with --kubelet-insecure-tls
# (acceptable in a throwaway lab, not in production).
install_metrics_server() {
  helm repo add metrics-server https://kubernetes-sigs.github.io/metrics-server/ >> "$WORK/helm.log" 2>&1
  helm repo update >> "$WORK/helm.log" 2>&1
  local args=(upgrade --install metrics-server metrics-server/metrics-server -n metrics-server --create-namespace
    --set resources.requests.cpu=50m --set resources.requests.memory=64Mi
    --set resources.limits.cpu=200m --set resources.limits.memory=256Mi)
  helm "${args[@]}" --version 3.14.0 >> "$WORK/helm.log" 2>&1 || helm "${args[@]}" >> "$WORK/helm.log" 2>&1 \
    || kubectl apply -f https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml >> "$WORK/helm.log" 2>&1
  wait_for "metrics API (kubectl top nodes)" 150 kubectl top nodes && return 0
  log "metrics API not working yet: retrying metrics-server with --kubelet-insecure-tls"
  helm "${args[@]}" --reuse-values --set 'args[0]=--kubelet-insecure-tls' >> "$WORK/helm.log" 2>&1
  wait_for "metrics API (kubectl top nodes)" 150 kubectl top nodes
}

deploy_shop() {
  kubectl create namespace shop --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  kubectl -n shop create secret generic shop-db --from-literal=password="$DB_PASSWORD" --dry-run=client -o yaml \
    | kubectl apply -f - >/dev/null
  python3 -c '
import sys
s = open(sys.argv[1]).read()
for k, v in zip(["${IMAGE}", "${DB_HOST}", "${REDIS_HOST}"], sys.argv[2:]):
    s = s.replace(k, v)
open(sys.argv[5], "w").write(s)
' k8s/shop.yaml "$IMAGE" "$PG_IP" "$REDIS_IP" "$WORK/shop.yaml" || return 1
  kubectl apply -f "$WORK/shop.yaml" || return 1
  wait_for "3 shop pods ready" 480 pods_at_least 3
}

setup() {
  log "run $RUN_ID: deadline $(date -u -d "@$DEADLINE_EPOCH" +%H:%M:%S) UTC ($(( $(time_left) / 60 )) min left)"
  local missing=""
  for t in terraform kubectl helm k6 mvn psql java jq aws python3; do command -v "$t" >/dev/null || missing+=" $t"; done
  [[ -z "$missing" ]] || fail_setup "tools failed to install:$missing (see runner.log)"
  bash runner/monitoring.sh >> "$WORK/monitoring.log" 2>&1
  sleep 3
  if curl -sf --max-time 3 http://127.0.0.1:9090/-/ready >/dev/null; then
    export PROM_RW=http://127.0.0.1:9090/api/v1/write
    log "live dashboard: prometheus up (grafana on :3000)"
  else
    log "live dashboard unavailable (prometheus did not start); the lab continues without it"
  fi
  ACCOUNT=$(aws sts get-caller-identity --query Account --output text) || fail_setup "AWS credentials rejected"
  DB_PASSWORD=$(head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 24)
  K8S_VERSION=$(choose_k8s_version)
  local roles=true
  aws iam get-role --role-name eksClusterRole >/dev/null 2>&1 && roles=false
  TFVARS="-var create_eks_roles=$roles -var kubernetes_version=$K8S_VERSION -var db_password=$DB_PASSWORD -var redis_cpus=$REDIS_CPUS"
  REGISTRY="$ACCOUNT.dkr.ecr.$AWS_REGION.amazonaws.com"
  IMAGE="$REGISTRY/shop:$RUN_ID"
  export DB_PASSWORD K8S_VERSION REGISTRY IMAGE
  log "kubernetes $K8S_VERSION, create_eks_roles=$roles"

  # Resume: a previous runner in THIS lab already created the cluster but stopped later. Its Terraform
  # state died with it, so we don't let Terraform near the EKS part again (it would try to create
  # everything twice). We replace the old Postgres/Redis hosts (their password died with the old
  # runner) and the old runner itself, then reuse cluster, nodes and ECR as they are.
  RESUME=0
  if [[ "$(aws eks describe-cluster --name shop --query cluster.status --output text 2>/dev/null)" == "ACTIVE" ]]; then
    RESUME=1
    resume_cleanup
  fi
  export RESUME

  $TF init -input=false > "$WORK/tf.log" 2>&1 || fail_setup "terraform init"
  log "terraform: ECR + the data host (Postgres + Redis) first"
  local ecr_target=(-target=aws_ecr_repository.shop)
  [[ "$RESUME" == 1 ]] && ecr_target=()   # the repository exists already; the image build just pushes to it
  tf_apply "$WORK/tf.log" "${ecr_target[@]}" -target=aws_instance.data \
    -target=aws_vpc_security_group_ingress_rule.data -target=aws_vpc_security_group_egress_rule.data \
    || fail_setup "terraform (ECR + data hosts)"

  if [[ "$RESUME" == 1 ]]; then
    log "resume: EKS cluster 'shop' and its node groups already exist in this lab; reusing them (no terraform for EKS)"
    ( resume_eks > "$WORK/tf-eks.log" 2>&1; echo $? > "$WORK/tf-eks.rc" ) &
  else
    log "terraform: EKS cluster + nodes in the background (~15-20 min)"
    ( tf_apply "$WORK/tf-eks.log"; echo $? > "$WORK/tf-eks.rc" ) &
  fi

  PG_IP=$(instance_ip shop-data); REDIS_IP=$PG_IP   # one host runs both (instance budget)
  export PG_IP REDIS_IP
  log "postgres $PG_IP, redis $REDIS_IP"

  build_image & local build_pid=$!
  db_setup || fail_setup "database setup"
  redis_setup || fail_setup "redis setup"
  wait "$build_pid" || { tail -30 "$WORK/build.log"; fail_setup "image build"; }
  log "image pushed: $IMAGE"

  while [[ ! -f "$WORK/tf-eks.rc" ]]; do sleep 10; done
  [[ "$(cat "$WORK/tf-eks.rc")" == "0" ]] || fail_setup "terraform (EKS)"
  if [[ "$RESUME" == 1 ]]; then APP_ASG=shop-app; else APP_ASG=$($TF output -raw app_asg_name); fi
  export APP_ASG
  aws eks update-kubeconfig --name shop --region "$AWS_REGION" >/dev/null || fail_setup "kubeconfig"

  wait_for "3 app nodes" 600 nodes_at_least 3 \
    || fail_setup "nodes did not join"
  install_metrics_server || log "WARNING: metrics-server failed: the HPA will not scale (scenario 6 is then about that)"
  deploy_shop || fail_setup "shop pods did not become ready"

  refresh_targets
  expose_shop
  declare -p ACCOUNT DB_PASSWORD K8S_VERSION REGISTRY IMAGE PG_IP REDIS_IP APP_ASG TARGETS | sed 's/^declare -[a-z-]* /export /' > "$STATE"
  chmod 600 "$STATE"

  log "warming up the JVMs (90 s of light traffic, not recorded)"
  all_fixed
  k6 run --quiet -e TARGETS="$TARGETS" -e PHASE=baseline -e DURATION_S=90 -e BASE_RATE=30 "$LAB_DIR/k6/shop.js" >/dev/null 2>&1
  touch "$WORK/setup-ok"
  log "setup done in $(( ($(date +%s) - STARTED) / 60 )) min, $(( $(time_left) / 60 )) min left"
}

# ------------------------------------------------------------------------------------------------
# Experiments
# ------------------------------------------------------------------------------------------------
reset_data() {
  rcli FLUSHALL >/dev/null
  rcli --seed-recent "$RECENT_SEED" >/dev/null
  pg -q -c "UPDATE products SET stock = CASE WHEN id = 1 THEN 500000 ELSE 10000 END" >/dev/null
  event "reset (redis flushed, recent:1 reseeded, stock restored)"
}

# run_phase NAME DURATION_S [k6 -e args...]: one recorded phase. Pushes a phase-start commit (so
# the phone notification can go out), runs k6 with the raw CSV + live Prometheus output, then
# aggregates, snapshots and pushes the results.
run_phase() {
  local name=$1 dur=$2; shift 2
  stopping && { echo "$name" >> "$WORK/skipped"; return 1; }
  refresh_targets
  set_phase "$name" "$dur" "${DESC[$name]:-}"
  ( publish "phase-start $name: ${DESC[$name]:-} | predict: ${ASK[$name]:-}" >/dev/null 2>&1 ) &
  local raw="$WORK/k6_$name.csv.gz" live=()
  [[ -n "${PROM_RW:-}" ]] && live=(--out experimental-prometheus-rw)
  K6_PROMETHEUS_RW_SERVER_URL=${PROM_RW:-} K6_PROMETHEUS_RW_TREND_STATS='p(50),p(95),p(99)' K6_PROMETHEUS_RW_PUSH_INTERVAL=5s \
  timeout $(( dur + 120 )) k6 run --quiet -e TARGETS="$TARGETS" -e BASE_RATE="$BASE_RATE" "$@" \
    -e SUMMARY_FILE="$RESULTS/k6_summary_$name.json" --out csv="$raw" "${live[@]}" "$LAB_DIR/k6/shop.js" \
    >> "$RESULTS/k6-console.log" 2>&1
  local rc=$?
  event "phase-end $name (k6 exit $rc)"
  set_phase gap 0 "between phases: resetting data / changing settings"
  ( python3 runner/k6agg.py "$raw" "$RESULTS" "$name" >> "$RESULTS/runner-events.log" 2>&1 && rm -f "$raw" ) &
  bash runner/snapshot.sh "$name" $(( dur + 30 ))
  echo "$name" >> "$WORK/done"
  write_meta "running"
  publish "$name"
}

run_half() {  # run_half NAME K6_PHASE RATE RETRY HOLD [MAX_VUS]
  local name=$1 kphase=$2 rate=$3 retry=$4 hold=$5 maxvus=${6:-600}
  run_phase "$name" $(( PRE + 2 * RAMP + hold + POST )) \
    -e PHASE="$kphase" -e SPIKE_RATE="$rate" -e RETRY="$retry" \
    -e PRE_S="$PRE" -e RAMP_S="$RAMP" -e HOLD_S="$hold" -e POST_S="$POST" -e MAX_VUS="$maxvus"
}

brownout() {  # brownout DELAY_S LENGTH_S: the payment provider gets slow (2.5 s) for LENGTH_S seconds
  sleep "$1"; event "brownout-start payment 2500ms"; flags paymentLatencyMs=2500
  sleep "$2"; event "brownout-end";                 flags paymentLatencyMs=40
}

baseline() {
  local d=$BASELINE_S
  # If setup ran long, shorten the baseline (never below 5 min) rather than drop an experiment.
  local need=0 x
  for x in $EXPERIMENTS; do need=$(( need + ${NEED[$x]:-600} )); done
  (( $(time_left) - MARGIN_S - need < d )) && d=$(( $(time_left) - MARGIN_S - need ))
  (( d < ${BASELINE_MIN_S:-300} )) && d=${BASELINE_MIN_S:-300}
  reset_data; all_fixed
  run_phase baseline "$d" -e PHASE=baseline -e DURATION_S="$d"
}

# K: capacity curve -------------------------------------------------------------------------------
# Everything fixed, 3 pods, the normal traffic mix; the rate steps up every CAP_STEP_S seconds.
# Where p95 bends is the system's knee; the report plots latency against throughput.
exp_K() {
  reset_data; all_fixed
  run_phase capacity $(( CAP_STEPS * CAP_STEP_S )) -e PHASE=capacity \
    -e CAP_START="$CAP_START" -e CAP_STEP="$CAP_STEP" -e CAP_STEPS="$CAP_STEPS" -e CAP_STEP_S="$CAP_STEP_S" -e MAX_VUS=800
}

# A: hot key + cache stampede -------------------------------------------------------------------
exp_A() {
  reset_data
  flags "${FIXED_FLAGS[@]}" localCache=false recentMode=all viewsMode=perRequest ttlJitter=false singleFlight=false staleWhileRevalidate=false
  run_half A-naive A "$RATE_A" none "$HOLD_A" || return
  reset_data; all_fixed
  run_half A-fixed A "$RATE_A" none "$HOLD_A"
}

# B: connection-pool exhaustion + scaling lag -------------------------------------------------------
exp_B() {
  reset_data; all_fixed
  # Naive start: 1 pod on 1 node, HPA at 80% CPU, big pools with a 30 s wait.
  hpa_set 1 3 80
  kubectl -n shop scale deploy shop --replicas=1 >/dev/null
  wait_for "shop scaled in to 1 pod" 180 bash -c '(( $(kubectl -n shop get pods -l app=shop --no-headers | grep -vc Terminating) <= 1 ))'
  prune_app_nodes 1
  wait_for "1 app node left" 240 bash -c '(( $(kubectl get nodes -l role=app --no-headers 2>/dev/null | wc -l) <= 1 ))'
  wait_for "the remaining pod is ready" 240 pods_at_least 1
  bash runner/node-scaler.sh & local scaler=$!
  flags "${FIXED_FLAGS[@]}" dbPoolSize=30 dbConnTimeoutMs=30000
  sleep 15
  run_half B-naive B "$RATE_B" none "$HOLD_B"
  local ok=$?

  if (( ok == 0 )) && ! stopping; then
    reset_data; all_fixed
    # Fixed: capacity warm BEFORE the spike (3 nodes, 2 pods), HPA at 50%, small pools that fail fast.
    asg_set 3
    hpa_set 2 3 50
    wait_for "3 app nodes" 360 nodes_at_least 3
    wait_for "2 shop pods ready" 300 pods_at_least 2
    run_half B-fixed B "$RATE_B" none "$HOLD_B"
  fi
  kill "$scaler" 2>/dev/null
  # Back to 3 warm pods for the remaining experiments.
  asg_set 3; hpa_set 3 3 50
  wait_for "3 app nodes" 360 nodes_at_least 3
  wait_for "3 shop pods ready" 300 pods_at_least 3
}

# C: row-lock contention ----------------------------------------------------------------------------
exp_C() {
  reset_data
  flags "${FIXED_FLAGS[@]}" inventoryMode=lock
  run_half C-naive C "$RATE_C" none "$HOLD_C" || return
  reset_data; all_fixed
  run_half C-fixed C "$RATE_C" none "$HOLD_C"
}

# D: retry storm --------------------------------------------------------------------------------------
exp_D() {
  local at=$(( PRE + RAMP + 40 ))
  reset_data
  flags "${FIXED_FLAGS[@]}" paymentTimeoutMs=0 paymentMaxConcurrent=0 maxInFlight=0
  brownout "$at" 60 & local b=$!
  run_half D-naive D "$RATE_D" naive "$HOLD_D" "$MAX_VUS_D"
  local ok=$?
  kill "$b" 2>/dev/null; wait "$b" 2>/dev/null
  (( ok == 0 )) || return
  reset_data
  flags "${FIXED_FLAGS[@]}" paymentTimeoutMs=800 paymentMaxConcurrent=40 maxInFlight=150
  brownout "$at" 60 & b=$!
  run_half D-fixed D "$RATE_D" backoff "$HOLD_D" "$MAX_VUS_D"
  kill "$b" 2>/dev/null; wait "$b" 2>/dev/null
  flags paymentLatencyMs=40
}

# E: missing index + N+1 ------------------------------------------------------------------------------
exp_E() {
  reset_data
  pg -q -c "DROP INDEX IF EXISTS orders_customer_idx"
  flags "${FIXED_FLAGS[@]}" ordersQuery=nplus1
  run_half E-naive E "$RATE_E" none "$HOLD_E" || return
  reset_data; all_fixed
  pg -q -c "CREATE INDEX CONCURRENTLY IF NOT EXISTS orders_customer_idx ON orders (customer_id, created_at DESC)" \
    && event "index created: orders (customer_id, created_at DESC)"
  run_half E-fixed E "$RATE_E" none "$HOLD_E"
}

declare -A NEED=([K]=600 [A]=700 [B]=1700 [C]=560 [D]=700 [E]=580)

# ------------------------------------------------------------------------------------------------
main() {
  watchdog &
  heartbeat &
  write_meta "setup"
  publish "runner started"
  if [[ "${SKIP_SETUP:-0}" == 1 ]]; then
    # Re-run experiments against an environment that is already up (or a local one, for testing).
    # shellcheck disable=SC1090
    [[ -f "$STATE" ]] && source "$STATE"
    : "${TARGETS:?}" "${PG_IP:?}" "${REDIS_IP:?}" "${DB_PASSWORD:?}"
    export TARGETS PG_IP REDIS_IP DB_PASSWORD APP_ASG=${APP_ASG:-}
    touch "$WORK/setup-ok"
  else
    setup
  fi
  OUT=$RESULTS PHASE_FILE=$PHASE_FILE STOP_FILE=$WORK/stop-collector REDIS_HOST=$REDIS_IP PGHOST=$PG_IP PGUSER=postgres PGPASSWORD=$DB_PASSWORD \
    PGDATABASE=shop APP_ASG=$APP_ASG MAX_CONNECTIONS=60 python3 runner/collect.py >> "$WORK/collector.log" 2>&1 &
  write_live
  write_meta "running"
  publish "setup done"

  baseline
  for x in $EXPERIMENTS; do
    if stopping; then echo "$x" >> "$WORK/skipped"; continue; fi
    if ! fits "${NEED[$x]}"; then
      log "skipping experiment $x: needs ~${NEED[$x]}s, $(( $(time_left) - MARGIN_S ))s usable"
      echo "$x" >> "$WORK/skipped"; continue
    fi
    log "=== experiment $x ($(( $(time_left) / 60 )) min left)"
    "exp_$x"
  done
  log "all experiments finished, $(( $(time_left) / 60 )) min left"
}

main; exit $?   # exit on the same line: bash must never read past this point
