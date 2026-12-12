#!/usr/bin/env bash
# Day 30, Task 0: find out which identity features this lab account allows, one call each.
# Each probe creates something tiny and deletes it again, or calls with a fake target:
# an AccessDenied error means "not allowed"; any OTHER error (not found, invalid) means the
# permission check passed, which is all we want to know.
#
# Usage: labs/day30/probe.sh [cluster-name]     (the EKS probes need the cluster to exist)
set -uo pipefail

CLUSTER="${1:-}"
ACCOUNT=$(aws sts get-caller-identity --query Account --output text) || { echo "no AWS credentials"; exit 1; }
ME=$(aws sts get-caller-identity --query Arn --output text)
printf '%-44s %s\n' "PROBE" "RESULT"

verdict() { # $1 = label, $2 = combined output, $3 = exit code
  if [[ $3 -eq 0 ]]; then printf '%-44s %s\n' "$1" "ALLOWED"
  elif grep -qiE 'AccessDenied|not authorized|UnauthorizedOperation' <<<"$2"; then printf '%-44s %s\n' "$1" "DENIED"
  else printf '%-44s %s\n' "$1" "ALLOWED (call failed for another reason: $(head -c 90 <<<"$2" | tr '\n' ' '))"
  fi
}

# 1. Create an IAM role with our own name (needed for Task 2's read-only role and Task 3's IRSA role)
trust=$(printf '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"AWS":"%s"},"Action":"sts:AssumeRole"}]}' "$ME")
out=$(aws iam create-role --role-name campaign-probe-role --assume-role-policy-document "$trust" 2>&1); rc=$?
verdict "iam:CreateRole (name campaign-probe-role)" "$out" $rc
[[ $rc -eq 0 ]] && aws iam delete-role --role-name campaign-probe-role >/dev/null 2>&1

# 2. Create an IAM OIDC identity provider (what IRSA needs: it lets STS trust the cluster's tokens)
# A dummy thumbprint, so IAM doesn't try (and fail) to fetch a certificate from the fake host.
out=$(aws iam create-open-id-connect-provider --url https://oidc.probe.invalid/id/PROBE \
  --client-id-list sts.amazonaws.com --thumbprint-list 0000000000000000000000000000000000000000 2>&1); rc=$?
verdict "iam:CreateOpenIDConnectProvider" "$out" $rc
[[ $rc -eq 0 ]] && aws iam delete-open-id-connect-provider \
  --open-id-connect-provider-arn "arn:aws:iam::${ACCOUNT}:oidc-provider/oidc.probe.invalid/id/PROBE" >/dev/null 2>&1

# 3. Tag a subnet (Task 4 tags the default subnets so Kubernetes can find them for load balancers)
subnet=$(aws ec2 describe-subnets --filters Name=default-for-az,Values=true --query 'Subnets[0].SubnetId' --output text)
out=$(aws ec2 create-tags --resources "$subnet" --tags Key=campaign-probe,Value=1 2>&1); rc=$?
verdict "ec2:CreateTags (default subnet)" "$out" $rc
[[ $rc -eq 0 ]] && aws ec2 delete-tags --resources "$subnet" --tags Key=campaign-probe >/dev/null 2>&1

# 4. Change instance metadata options (Task 3 blocks IMDS for pods). Fake instance id: we only
#    want to know whether the call is allowed.
out=$(aws ec2 modify-instance-metadata-options --instance-id i-00000000000000000 --http-put-response-hop-limit 1 2>&1); rc=$?
verdict "ec2:ModifyInstanceMetadataOptions" "$out" $rc

if [[ -n "$CLUSTER" ]]; then
  # 5. Attach an EKS access policy (the AWS-managed alternative to Kubernetes RBAC for Task 2)
  out=$(aws eks associate-access-policy --cluster-name "$CLUSTER" \
    --principal-arn "arn:aws:iam::${ACCOUNT}:role/does-not-exist" \
    --policy-arn arn:aws:eks::aws:cluster-access-policy/AmazonEKSViewPolicy \
    --access-scope type=cluster 2>&1); rc=$?
  verdict "eks:AssociateAccessPolicy" "$out" $rc

  # 6. EKS Pod Identity (the newer alternative to IRSA)
  out=$(aws eks create-pod-identity-association --cluster-name "$CLUSTER" --namespace lab30 \
    --service-account probe --role-arn "arn:aws:iam::${ACCOUNT}:role/does-not-exist" 2>&1); rc=$?
  verdict "eks:CreatePodIdentityAssociation" "$out" $rc
else
  echo "(run again with the cluster name once 'make eks' is done, for the EKS probes)"
fi
