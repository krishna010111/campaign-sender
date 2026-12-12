#!/usr/bin/env bash
# Day 30, Task 1: show what kubectl actually sends to EKS.
# `aws eks get-token` returns "k8s-aws-v1." + a base64url-encoded, PRE-SIGNED URL for the STS call
# GetCallerIdentity. kubectl sends it as a bearer token; EKS calls that URL itself, and STS answers
# "this request was signed by arn:aws:iam::...". Nothing secret leaves your machine except a
# signature that expires in 15 minutes.
#
# Usage: labs/day30/decode-token.sh [cluster] [role-arn]   (role-arn: get the token as that role)
set -euo pipefail

CLUSTER="${1:-campaign}"
ROLE_ARGS=()
[[ -n "${2:-}" ]] && ROLE_ARGS=(--role-arn "$2")

token=$(aws eks get-token --cluster-name "$CLUSTER" ${ROLE_ARGS[@]+"${ROLE_ARGS[@]}"} --output json | jq -r .status.token)
echo "token prefix : ${token:0:11}"

b64=${token#k8s-aws-v1.}
b64=$(tr '_-' '/+' <<<"$b64")                  # base64url -> base64
while (( ${#b64} % 4 )); do b64="$b64="; done  # restore padding
url=$(base64 -d <<<"$b64")

echo "decoded URL  : ${url%%\?*}"
echo "query params :"
tr '&' '\n' <<<"${url#*\?}" | sed 's/^/  /' \
  | sed -E 's/(X-Amz-Signature=).*/\1<signature, 64 hex chars>/; s/(X-Amz-Credential=)([A-Z0-9]{4})[A-Z0-9]+/\1\2.../' \
  | sed -E 's/(X-Amz-Security-Token=)(.{12}).*/\1\2...<session token, present when signed as a role>/'
