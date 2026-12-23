#!/bin/bash
# Starts the flash-sale lab in the current AWS account (a fresh KodeKloud playground), then exits.
# Everything else happens on an EC2 "runner" instance; you can close CloudShell / your laptop.
#
#   export GH_TOKEN=github_pat_...     # fine-grained token: this repo only, Contents: Read and write
#   export AWS_ACCESS_KEY_ID=...        # the lab's access key (optional in CloudShell: see below)
#   export AWS_SECRET_ACCESS_KEY=...
#   curl -fsSL https://raw.githubusercontent.com/krishna010111/campaign-sender/flash-sale/flash-sale/bootstrap.sh | bash
#
# Optional:
#   LAB_ENDS_AT=14:35     when the lab's 2 hours end (your local time, or any `date -d` string).
#                         Default: read from the lab's IAM policy, else now + 115 min.
#   LAB_ELAPSED_MIN=10    minutes since you started the lab, if LAB_ENDS_AT and the policy are unknown
#   LAPTOP_IP=203.0.113.7 your laptop's public IP (run `curl -s ifconfig.me` ON THE LAPTOP): opens the
#                         live Grafana dashboard and a public shop URL to that IP only
#   EXPERIMENTS="K A B"   run only some experiments (default: K A B C D E; K = capacity curve)
set -euo pipefail

REPO=${REPO:-krishna010111/campaign-sender}
BRANCH=${BRANCH:-flash-sale}
export AWS_REGION=${AWS_REGION:-us-east-1}
export AWS_DEFAULT_REGION=$AWS_REGION
say() { printf '\033[1m==> %s\033[0m\n' "$*"; }
die() { printf '\033[31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

command -v aws >/dev/null || die "aws CLI not found"
command -v jq >/dev/null || die "jq not found"

# --- 1. GitHub token: can it push to the repo? ---------------------------------------------------
[[ -n "${GH_TOKEN:-}" ]] || die "export GH_TOKEN first (fine-grained token, repo $REPO, Contents: Read and write)"
gh_api() { curl -fsS -H "Authorization: Bearer $GH_TOKEN" -H "Accept: application/vnd.github+json" "$@"; }
COMMIT=$(gh_api "https://api.github.com/repos/$REPO/git/ref/heads/$BRANCH" | jq -r .object.sha) \
  || die "GH_TOKEN cannot read $REPO (expired, or not given access to this repo?)"
probe="refs/heads/token-check-$RANDOM$RANDOM"
gh_api -X POST "https://api.github.com/repos/$REPO/git/refs" -d "{\"ref\":\"$probe\",\"sha\":\"$COMMIT\"}" >/dev/null \
  || die "GH_TOKEN cannot push to $REPO: give it 'Contents: Read and write'"
gh_api -X DELETE "https://api.github.com/repos/$REPO/git/$probe" >/dev/null || true
say "GitHub token OK (can push). Code: $BRANCH @ ${COMMIT:0:7}"

# --- 2. AWS keys for the runner -------------------------------------------------------------------
# The runner needs keys that work for the whole lab. CloudShell's own credentials are short-lived
# and tied to the CloudShell session, so we need an access key: the lab's (export it), or a new one.
if [[ -z "${AWS_ACCESS_KEY_ID:-}" ]]; then
  user=$(aws sts get-caller-identity --query Arn --output text | awk -F/ '{print $NF}')
  say "No AWS_ACCESS_KEY_ID exported: trying to create an access key for IAM user $user"
  key=$(aws iam create-access-key --user-name "$user" --output json 2>/dev/null) \
    || die "could not create an access key. Export the lab's AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY and run again."
  AK=$(jq -r .AccessKey.AccessKeyId <<<"$key"); SK=$(jq -r .AccessKey.SecretAccessKey <<<"$key"); ST=""
  sleep 10  # new keys take a few seconds to work
else
  AK=$AWS_ACCESS_KEY_ID; SK=${AWS_SECRET_ACCESS_KEY:?export AWS_SECRET_ACCESS_KEY too}; ST=${AWS_SESSION_TOKEN:-}
fi
ACCOUNT=$(AWS_ACCESS_KEY_ID=$AK AWS_SECRET_ACCESS_KEY=$SK AWS_SESSION_TOKEN=$ST aws sts get-caller-identity --query Account --output text) \
  || die "these AWS keys don't work"
say "AWS keys OK: account $ACCOUNT, region $AWS_REGION"

# --- 3. When does the lab end? ---------------------------------------------------------------------
deadline=""
if [[ -n "${LAB_ENDS_AT:-}" ]]; then
  deadline=$(date -d "$LAB_ENDS_AT" +%s) || die "cannot parse LAB_ENDS_AT=$LAB_ENDS_AT"
else
  # The playground's policies carry an aws:CurrentTime "DateLessThan" condition: the lab's end.
  for name in AWS_EKSECSWithConditions AWSDATAServicesWithDateCondtions; do
    arn="arn:aws:iam::$ACCOUNT:policy/$name"
    v=$(aws iam get-policy --policy-arn "$arn" --query Policy.DefaultVersionId --output text 2>/dev/null) || continue
    t=$(aws iam get-policy-version --policy-arn "$arn" --version-id "$v" --output json 2>/dev/null \
        | jq -r '[.. | objects | .DateLessThan? // empty | .["aws:CurrentTime"]? // empty] | sort | first // empty') || continue
    [[ -n "$t" ]] && deadline=$(date -d "$t" +%s 2>/dev/null) && { say "Lab end read from policy $name: $t"; break; }
  done
fi
if [[ -z "$deadline" ]]; then
  deadline=$(( $(date +%s) + (120 - ${LAB_ELAPSED_MIN:-5}) * 60 ))
  say "Lab end not found in the policies: assuming ${LAB_ELAPSED_MIN:-5} min have passed (set LAB_ENDS_AT to be exact)"
fi
left=$(( (deadline - $(date +%s)) / 60 ))
(( left >= 75 )) || die "only $left min of lab left; the run needs ~105. Start a fresh lab."
say "Lab ends $(date -d "@$deadline" '+%H:%M %Z') ($left min from now)"

# --- 4. Instance budget ------------------------------------------------------------------------------
# The playground kills instances beyond ~5 running at once. The lab uses exactly 5 at its peak:
# runner + data host + 3 nodes. Anything else running will push it over the limit.
running=$(aws ec2 describe-instances --filters Name=instance-state-name,Values=pending,running \
  --query 'length(Reservations[].Instances[])' --output text)
if (( running > 0 )); then
  say "WARNING: $running instance(s) already running in this account. The lab needs 5 at its peak and the"
  say "playground kills instances beyond ~5, so these may break the run. Best: start a fresh lab."
fi

# --- 5. Launch the runner --------------------------------------------------------------------------
VPC=$(aws ec2 describe-vpcs --filters Name=is-default,Values=true --query 'Vpcs[0].VpcId' --output text)
[[ "$VPC" == vpc-* ]] || die "no default VPC"
SUBNET=$(aws ec2 describe-subnets --filters "Name=vpc-id,Values=$VPC" Name=default-for-az,Values=true Name=availability-zone,Values=us-east-1a \
  --query 'Subnets[0].SubnetId' --output text)
[[ "$SUBNET" == subnet-* ]] || SUBNET=$(aws ec2 describe-subnets --filters "Name=vpc-id,Values=$VPC" Name=default-for-az,Values=true \
  --query 'Subnets[0].SubnetId' --output text)
AMI=$(aws ec2 describe-images --owners amazon --filters 'Name=name,Values=al2023-ami-2023.*-x86_64' Name=state,Values=available \
  --query 'sort_by(Images,&CreationDate)[-1].ImageId' --output text)
SG=$(aws ec2 describe-security-groups --filters "Name=vpc-id,Values=$VPC" Name=group-name,Values=flash-runner \
  --query 'SecurityGroups[0].GroupId' --output text 2>/dev/null || true)
if [[ "$SG" != sg-* ]]; then
  SG=$(aws ec2 create-security-group --group-name flash-runner --description "flash-sale runner: outbound only" \
    --vpc-id "$VPC" --query GroupId --output text)
fi

if [[ -n "${LAPTOP_IP:-}" ]]; then
  [[ "$LAPTOP_IP" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || die "LAPTOP_IP must look like 203.0.113.7 (got '$LAPTOP_IP')"
  for port in 3000 9500; do   # Grafana, and the phase endpoint the laptop probe reads
    aws ec2 authorize-security-group-ingress --group-id "$SG" --protocol tcp --port "$port" --cidr "$LAPTOP_IP/32" >/dev/null 2>&1 || true
  done
  say "Live dashboard and shop URL will be open to $LAPTOP_IP only"
else
  say "No LAPTOP_IP: the experiments run, but there's no live dashboard or shop URL for your laptop"
fi

RUN_ID=$(date -u +%Y%m%d-%H%M)
envline() { printf 'export %s=%q\n' "$1" "$2"; }
ENVFILE=$(
  envline AWS_ACCESS_KEY_ID "$AK"; envline AWS_SECRET_ACCESS_KEY "$SK"
  [[ -n "$ST" ]] && envline AWS_SESSION_TOKEN "$ST"
  envline AWS_REGION "$AWS_REGION"; envline GH_TOKEN "$GH_TOKEN"; envline REPO "$REPO"; envline BRANCH "$BRANCH"
  envline COMMIT "$COMMIT"; envline RUN_ID "$RUN_ID"; envline DEADLINE_EPOCH "$deadline"
  for v in LAPTOP_IP EXPERIMENTS BASE_RATE RATE_A RATE_B RATE_C RATE_D RATE_E BASELINE_S REDIS_CPUS RECENT_SEED; do
    [[ -n "${!v:-}" ]] && envline "$v" "${!v}"
  done
  true
)
USERDATA=$(cat <<EOF
#!/bin/bash
umask 077
cat > /etc/flash-runner.env <<'ENVEOF'
$ENVFILE
ENVEOF
curl -fsSL --retry 5 "https://raw.githubusercontent.com/$REPO/$COMMIT/flash-sale/runner/install.sh" -o /root/install.sh
nohup bash /root/install.sh >/dev/null 2>&1 &
EOF
)

IID=$(aws ec2 run-instances --image-id "$AMI" --instance-type t3.medium --subnet-id "$SUBNET" \
  --security-group-ids "$SG" --associate-public-ip-address \
  --block-device-mappings 'DeviceName=/dev/xvda,Ebs={VolumeSize=30,VolumeType=gp3,DeleteOnTermination=true}' \
  --metadata-options HttpTokens=required \
  --tag-specifications 'ResourceType=instance,Tags=[{Key=Name,Value=flash-runner},{Key=project,Value=flash-sale}]' \
  --user-data "$USERDATA" --query 'Instances[0].InstanceId' --output text) || die "run-instances failed"

URL="https://github.com/$REPO/tree/$BRANCH/flash-sale/results/$RUN_ID"
cat <<EOF

$(say "Runner started: $IID (run $RUN_ID)")
  First results in ~10 min, the experiments start ~35 min from now, everything is done
  ~$(( left - 10 )) min from now. Results and the report appear here as each phase finishes:

    $URL

  When setup is done (~30 min), LIVE.md in that folder has your Grafana and shop links,
  the laptop probe command and the phase schedule. REPORT.md is rebuilt after every phase.
  You can close this window now.
EOF
