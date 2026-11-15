#!/usr/bin/env bash
# Brings the whole system up in a fresh lab, in the order that wastes the least time:
#
#   1. ECR repos             ~10 s
#   2. EKS + ElastiCache     ~15-18 min  <- started in the background (built in parallel) ...
#      Jib builds + pushes   ~2-5 min    <- ... while this runs in the foreground
#   3. Ansible deploy        ~4-6 min
#
# Usage: STAGE=1 scripts/up.sh   (make up does this)
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .logs
STAGE="${STAGE:-1}"
start=$SECONDS
stamp() { printf '[%02d:%02d] %s\n' $(((SECONDS - start) / 60)) $(((SECONDS - start) % 60)) "$*"; }

stamp "1/3 ECR repositories"
make --no-print-directory ecr >.logs/ecr.log 2>&1 || { tail -20 .logs/ecr.log; exit 1; }

stamp "2/3 EKS apply started in background (tail -f .logs/eks.log)"
# `|| rc=$?` matters: this subshell inherits `set -e`, and a bare failing `make` would end it
# before the exit code is written.
( rc=0; make --no-print-directory eks >.logs/eks.log 2>&1 || rc=$?; echo "$rc" >.logs/eks.rc ) &
eks_pid=$!

stamp "2/3 building and pushing images"
images_ok=1
if ! make --no-print-directory images 2>&1 | tee .logs/images.log; then
  images_ok=0
  stamp "image push FAILED. EKS keeps building; fix the problem and run: make images"
fi

stamp "2/3 waiting for EKS (this is the slow part: read docs/scaling-stages.md meanwhile)"
wait "$eks_pid" || true
if [[ "$(cat .logs/eks.rc)" != 0 ]]; then
  tail -40 .logs/eks.log
  stamp "EKS apply failed (see above). Fix and run: make eks && make deploy STAGE=$STAGE"
  exit 1
fi

if [[ $images_ok == 0 ]]; then
  stamp "EKS is ready but images are missing. Run: make images && make deploy STAGE=$STAGE"
  exit 1
fi

stamp "3/3 deploying stage $STAGE"
make --no-print-directory deploy STAGE="$STAGE"
stamp "done"
