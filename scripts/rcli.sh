#!/usr/bin/env bash
# Runs redis-cli against the cluster's Redis (ElastiCache or the fallback pod) from the tools pod.
# Usage: scripts/rcli.sh LLEN queue:jobs        scripts/rcli.sh      (interactive)
set -euo pipefail
tty_flag=""; [[ $# -eq 0 ]] && tty_flag="-it"
exec kubectl -n tools exec $tty_flag deploy/redis-cli -- \
  sh -c 'exec redis-cli -h "$REDIS_HOST" $REDIS_CLI_FLAGS "$@"' redis-cli "$@"
