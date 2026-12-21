#!/bin/bash
# Scale-UP-only stand-in for Cluster Autoscaler (the playground won't give the node role autoscaling
# permissions, so the real one can't run). Started by run.sh for scenario 6 only.
#
# Rule: one shop pod per app node (anti-affinity), so wanted nodes = shop pods (Running + Pending).
# If more pods exist than nodes, raise the ASG's desired capacity. Pending pods then wait for
# EC2 to boot an instance and for it to join the cluster: that wait is what scenario 6 measures.
set -uo pipefail
source "$(dirname "$0")/lib.sh"

MAX=${MAX:-3}
while true; do
  pods=$(kubectl -n shop get pods -l app=shop --no-headers 2>/dev/null | grep -vc Terminating)
  current=$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$APP_ASG" \
    --query 'AutoScalingGroups[0].DesiredCapacity' --output text 2>/dev/null)
  if [[ "$current" =~ ^[0-9]+$ ]]; then
    wanted=$(( pods > MAX ? MAX : pods ))
    if (( wanted > current )); then
      pending=$(kubectl -n shop get pods -l app=shop --field-selector=status.phase=Pending --no-headers 2>/dev/null | wc -l)
      echo "$(date -u +%H:%M:%S) node-scaler: $pods shop pods ($pending pending), nodes $current -> $wanted" >> "$RESULTS/node-scaler.log"
      aws autoscaling update-auto-scaling-group --auto-scaling-group-name "$APP_ASG" --desired-capacity "$wanted" \
        && event "node-scaler asg desired $current->$wanted"
    fi
  fi
  sleep 10
done
