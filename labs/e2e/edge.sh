#!/usr/bin/env bash
# Puts the edge in front of the app, in the order that works:
#   1. subnet tags + private zone (Terraform)          so the load balancer lands in tagged subnets
#   2. Kong + its ingress controller (Helm)            the proxy Service becomes an AWS NLB
#   3. Kong consumer with Cognito's signing key        needs one real access token (cognito-login.sh)
#   4. plugins + Ingress                               cors, jwt, rate limit; /api -> campaign-api
#   5. wait for the NLB, then api.campaign.internal    Route 53 record pointing at it
#
# Usage: labs/e2e/edge.sh [cli-user]      (default bob: run cognito-user.sh + cognito-login.sh first)
set -euo pipefail
cd "$(dirname "$0")/../.."
TF="${TF:-terraform}"
USER_NAME="${1:-bob}"
[[ -s ".logs/token-$USER_NAME" ]] || { echo "no token: run labs/e2e/cognito-login.sh $USER_NAME first"; exit 1; }
ISSUER=$($TF -chdir=infra/30-auth output -raw issuer)

echo ">> 1/5 subnet tags + private zone"
# On a re-run, pass the load balancer we already know: applying without it would delete the
# api.campaign.internal record until step 5 puts it back.
KNOWN_LB=$(cat .logs/kong-lb 2>/dev/null || true)
$TF -chdir=infra/35-edge init -input=false >/dev/null
$TF -chdir=infra/35-edge apply -input=false -auto-approve -var "kong_lb_hostname=$KNOWN_LB" >/dev/null

echo ">> 2/5 Kong (Helm, ~2 min)"
helm repo add kong https://charts.konghq.com --force-update >/dev/null
helm upgrade --install kong kong/kong --version 3.4.1 -n kong --create-namespace \
  -f labs/e2e/kong-values.yml --wait --timeout 10m >/dev/null

echo ">> 3/5 Kong consumer with Cognito's access-token signing key"
python3 labs/e2e/jwks-to-consumer.py "$ISSUER" ".logs/token-$USER_NAME" | kubectl apply -f -

echo ">> 4/5 plugins + Ingress"
kubectl apply -f labs/e2e/k8s/

echo ">> 5/5 waiting for the NLB hostname"
for _ in $(seq 1 60); do
  LB=$(kubectl -n kong get svc kong-kong-proxy -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)
  [[ -n "$LB" ]] && break
  sleep 5
done
[[ -n "$LB" ]] || { echo "no load balancer yet: kubectl -n kong describe svc kong-kong-proxy"; exit 1; }
echo "$LB" > .logs/kong-lb
$TF -chdir=infra/35-edge apply -input=false -auto-approve -var "kong_lb_hostname=$LB" >/dev/null

echo
echo "NLB:      http://$LB   (DNS can take 2-3 minutes to resolve the first time)"
echo "Inside the VPC: http://api.campaign.internal"
echo "Next:     labs/e2e/smoke.sh $USER_NAME"
