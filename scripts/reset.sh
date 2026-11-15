#!/usr/bin/env bash
# Wipes Redis and the provider's score so the next experiment starts clean.
# Works for both ways of running: plain processes (redis-cli on PATH) or docker compose.
set -euo pipefail

PROVIDER="${PROVIDER:-http://localhost:8081}"

if command -v redis-cli >/dev/null && redis-cli ping >/dev/null 2>&1; then
  redis-cli FLUSHALL
else
  docker compose exec -T redis redis-cli FLUSHALL
fi
curl -sf -X POST "$PROVIDER/stats/reset" >/dev/null && echo "provider stats reset"
