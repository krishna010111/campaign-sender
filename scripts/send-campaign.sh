#!/usr/bin/env bash
# Creates a campaign and prints its ID.
# Usage: scripts/send-campaign.sh [AUDIENCE_SIZE] [MESSAGE]
set -euo pipefail

API="${API:-http://localhost:8080}"
SIZE="${1:-2000}"
MESSAGE="${2:-Flash sale: 20% off until midnight}"

curl -sf -X POST "$API/campaigns" \
  -H 'Content-Type: application/json' \
  -d "$(jq -n --arg m "$MESSAGE" --argjson n "$SIZE" '{message: $m, audienceSize: $n}')" \
  | jq -r .id
