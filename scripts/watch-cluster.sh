#!/usr/bin/env bash
# Live view for the scaling stages: refreshes every 3 s. Run it in its own terminal.
# Shows the two things that scale (worker pods, worker nodes), the scalers that drive them,
# and the signal KEDA reads (the queue length).
set -uo pipefail

while true; do
  out=$(
    echo "=== $(date +%H:%M:%S)   queue:jobs = $(kubectl -n campaign exec deploy/redis -- redis-cli LLEN queue:jobs 2>/dev/null || echo '?') batches waiting"
    echo
    kubectl get nodes -o custom-columns='NODE:.metadata.name,GROUP:.metadata.labels.role,TYPE:.metadata.labels.node\.kubernetes\.io/instance-type,READY:.status.conditions[?(@.type=="Ready")].status,CREATED:.metadata.creationTimestamp' 2>&1
    echo
    kubectl -n workers get pods -o custom-columns='WORKER POD:.metadata.name,PHASE:.status.phase,NODE:.spec.nodeName,CREATED:.metadata.creationTimestamp' 2>&1
    echo
    kubectl -n workers get scaledobject,hpa 2>/dev/null
    echo
    echo "--- last autoscaler decisions"
    kubectl -n cluster-autoscaler logs deploy/cluster-autoscaler --since=3m 2>/dev/null \
      | grep -E "Scale-up|scale-up|Scale-down|removing|ScaleDown|unremovable" | tail -4 | cut -c1-160
    echo "--- why pending (if any)"
    kubectl -n workers get events --field-selector reason=FailedScheduling --sort-by=.lastTimestamp 2>/dev/null \
      | tail -2 | cut -c1-200
  )
  clear
  echo "$out"
  sleep 3
done
