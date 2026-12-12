#!/usr/bin/env bash
# Creates a Cognito user with a random, policy-compliant password and puts them in a tenant group.
# The password goes to .logs/pw-<user> (gitignored). The user still has to set up MFA at first login.
#
# Usage: labs/e2e/cognito-user.sh <username> <tenant>      e.g.  bob globex
set -euo pipefail
cd "$(dirname "$0")/../.."
TF="${TF:-terraform}"
USER_NAME="${1:?usage: cognito-user.sh <username> <tenant>}"
TENANT="${2:?usage: cognito-user.sh <username> <tenant>}"
POOL=$($TF -chdir=infra/30-auth output -raw user_pool_id)
mkdir -p .logs

# 18 characters with at least one of each class the pool requires. No "=" or "," among the
# symbols: they are separators in the AWS CLI's shorthand syntax, so such a password is easy to
# break when someone pastes it into a `--auth-parameters USERNAME=..,PASSWORD=..` command.
PW=$(python3 - <<'PY'
import secrets, string
pick = secrets.choice
chars = [pick(string.ascii_lowercase), pick(string.ascii_uppercase), pick(string.digits), pick("!#%+-?@^_")]
chars += [pick(string.ascii_letters + string.digits) for _ in range(14)]
secrets.SystemRandom().shuffle(chars)
print("".join(chars))
PY
)

# Safe to re-run: an existing user keeps its MFA device and just gets a new password.
if aws cognito-idp admin-get-user --user-pool-id "$POOL" --username "$USER_NAME" >/dev/null 2>&1; then
  echo "$USER_NAME already exists: setting a new password"
else
  aws cognito-idp admin-create-user --user-pool-id "$POOL" --username "$USER_NAME" --message-action SUPPRESS >/dev/null
fi
# --permanent skips the "set a new password" challenge at first login. --password=<pw> in one
# word: the password may start with "-", which the CLI would otherwise read as an option.
aws cognito-idp admin-set-user-password --user-pool-id "$POOL" --username "$USER_NAME" "--password=$PW" --permanent
aws cognito-idp admin-add-user-to-group --user-pool-id "$POOL" --username "$USER_NAME" --group-name "tenant-$TENANT"
umask 077; echo "$PW" > ".logs/pw-$USER_NAME"
echo "created $USER_NAME in tenant-$TENANT; password in .logs/pw-$USER_NAME"
