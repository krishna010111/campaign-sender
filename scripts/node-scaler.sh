#!/usr/bin/env bash
# A minimal cluster autoscaler for the worker Auto Scaling group. Run it in its own terminal
# during stages 4 and 5:  make node-scaler
#
# Why it exists: Cluster Autoscaler runs in the cluster with the NODE role's permissions, and the
# KodeKloud playground won't let us give that role autoscaling permissions. This script runs in
# your toolbox with YOUR lab credentials (autoscaling:UpdateAutoScalingGroup is allowed).
#
# The logic is Cluster Autoscaler's core idea, simplified for one node group where the
# anti-affinity rule allows one worker pod per node:
#
#   wanted nodes = number of worker pods that exist (Running + Pending), clamped to [0, max]
#   wanted > current -> scale UP now           (Pending pods are waiting for capacity)
#   wanted < current -> scale DOWN only after it stayed lower for SCALE_DOWN_AFTER seconds
#
# What real Cluster Autoscaler does that this doesn't (worth knowing why each matters):
#   - simulates scheduling, so it works for any pod shapes, not just "one pod per node"
#   - picks WHICH node to remove (an empty or under-used one), drains it, then calls
#     TerminateInstanceInAutoScalingGroup on exactly that instance. We can only lower
#     "desired", and the ASG picks the victim itself: it may terminate a node that is still
#     running a worker. Watch for it in stage 4/5.
#   - respects PodDisruptionBudgets and pods that must not be evicted
set -uo pipefail
cd "$(dirname "$0")/.."

TF="${TF:-terraform}"
ASG="${ASG:-$($TF -chdir=infra/10-eks output -raw workers_asg_name 2>/dev/null)}"
MAX="${MAX:-3}"
INTERVAL="${INTERVAL:-10}"
SCALE_DOWN_AFTER="${SCALE_DOWN_AFTER:-120}"   # like Cluster Autoscaler's scale-down-unneeded-time
LOG=.logs/node-scaler.log
mkdir -p .logs

[[ -n "$ASG" ]] || { echo "no worker ASG: run make eks first (or ASG=<name> $0)"; exit 1; }
log() { echo "$(date +%H:%M:%S) $*" | tee -a "$LOG"; }
log "node-scaler watching ASG $ASG (max $MAX, scale-down after ${SCALE_DOWN_AFTER}s)"

below_since=""
while true; do
  pods=$(kubectl -n workers get pods --no-headers 2>/dev/null | grep -cv Terminating)
  pending=$(kubectl -n workers get pods --field-selector=status.phase=Pending --no-headers 2>/dev/null | wc -l | tr -d ' ')
  current=$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
    --query 'AutoScalingGroups[0].DesiredCapacity' --output text 2>/dev/null)
  if [[ ! "$current" =~ ^[0-9]+$ ]]; then
    log "cannot read ASG $ASG (credentials expired?)"; sleep "$INTERVAL"; continue
  fi

  wanted=$pods
  (( wanted > MAX )) && wanted=$MAX

  if (( wanted > current )); then
    log "scale-up: $pods worker pods ($pending pending), nodes $current -> $wanted"
    aws autoscaling update-auto-scaling-group --auto-scaling-group-name "$ASG" --desired-capacity "$wanted" \
      || log "scale-up FAILED"
    below_since=""
  elif (( wanted < current )); then
    now=$(date +%s)
    [[ -z "$below_since" ]] && { below_since=$now; log "nodes unneeded: want $wanted, have $current (waiting ${SCALE_DOWN_AFTER}s)"; }
    if (( now - below_since >= SCALE_DOWN_AFTER )); then
      log "scale-down: nodes $current -> $wanted (the ASG chooses which instance to terminate)"
      aws autoscaling update-auto-scaling-group --auto-scaling-group-name "$ASG" --desired-capacity "$wanted" \
        || log "scale-down FAILED"
      below_since=""
    fi
  else
    below_since=""
  fi
  sleep "$INTERVAL"
done
