#!/usr/bin/env bash
# End-to-end check of the whole path: Cognito -> NLB -> Kong (cors, jwt, rate limit) -> campaign-api
# -> Redis -> workers -> fake SMS provider, plus the Route 53 name inside the VPC.
# Prints PASS/FAIL per step; exits non-zero if anything failed.
#
# Usage: labs/e2e/smoke.sh [cli-user]     (default bob)
set -uo pipefail
cd "$(dirname "$0")/../.."
USER_NAME="${1:-bob}"
LB=$(cat .logs/kong-lb 2>/dev/null) || { echo "run labs/e2e/edge.sh first"; exit 1; }
API="http://$LB/api"
fails=0
check() { if [[ "$2" == "$3" ]]; then echo "PASS  $1"; else echo "FAIL  $1 (got $2, want $3)"; fails=$((fails + 1)); fi; }
code() { curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$@"; }

echo "-- login"
labs/e2e/cognito-login.sh "$USER_NAME" >/dev/null && echo "PASS  Cognito login with MFA" || { echo "FAIL  Cognito login"; exit 1; }
AT=$(cat ".logs/token-$USER_NAME"); IT=$(cat ".logs/idtoken-$USER_NAME")

echo "-- Kong in front of the API"
check "no token is rejected"                      "$(code "$API/queue")" 401
check "a forged token is rejected"                "$(code -H "Authorization: Bearer ${AT%?????}xxxxx" "$API/queue")" 401
check "the ID token is rejected (wrong key)"      "$(code -H "Authorization: Bearer $IT" "$API/queue")" 401
check "the access token is accepted"              "$(code -H "Authorization: Bearer $AT" "$API/queue")" 200
check "CORS preflight works without a token"      "$(code -X OPTIONS -H 'Origin: http://localhost:8080' -H 'Access-Control-Request-Method: POST' "$API/campaigns")" 200

echo "-- a campaign through the whole system"
# The provider's duplicate counter covers everything since it started (stage 4 makes some on
# purpose), so compare before and after this campaign instead of expecting 0.
provider_dupes() {
  kubectl -n tools exec deploy/redis-cli -- sh -c 'wget -qO- http://provider.campaign.svc.cluster.local:8081/stats' 2>/dev/null \
    | jq -r '.duplicateDeliveries // empty'
}
dupes_before=$(provider_dupes)
curl -s -X POST -H "Authorization: Bearer $AT" -H 'Content-Type: application/json' \
  -d '{"message":"e2e smoke test","audienceSize":300}' "$API/campaigns" > .logs/smoke-campaign.json
ID=$(jq -r .id .logs/smoke-campaign.json)
check "campaign created" "$([[ "$ID" == c-* ]] && echo yes || echo no)" yes
state=""
for _ in $(seq 1 40); do
  state=$(curl -s -H "Authorization: Bearer $AT" "$API/campaigns/$ID" | jq -r .state)
  [[ "$state" == COMPLETED ]] && break
  sleep 6
done
check "campaign delivered (worker started, sent, recorded)" "$state" COMPLETED
dupes_after=$(provider_dupes)
if [[ -n "$dupes_before" && -n "$dupes_after" ]]; then
  check "no duplicate SMS" "$((dupes_after - dupes_before))" 0
else
  check "no duplicate SMS (provider stats readable)" "unreadable" "a number"
fi

echo "-- Route 53 private zone"
resolved=$(kubectl -n tools exec deploy/redis-cli -- nslookup api.campaign.internal 2>/dev/null | grep -c "$LB")
check "api.campaign.internal resolves inside the VPC" "$([[ $resolved -gt 0 ]] && echo yes || echo no)" yes
check "the API answers on api.campaign.internal" \
  "$(kubectl -n tools exec deploy/redis-cli -- sh -c "wget -qS -O /dev/null --header 'Authorization: Bearer $AT' http://api.campaign.internal/api/queue 2>&1 | grep -c '200 OK'")" 1

echo
[[ $fails -eq 0 ]] && echo "ALL PASSED" || echo "$fails FAILED"
exit $fails
