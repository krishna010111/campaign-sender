#!/usr/bin/env bash
# Logs a user in from the command line: password, then MFA with an authenticator code computed here.
#
#   first login   Cognito answers MFA_SETUP: we register a software token (the same thing scanning a
#                 QR code does), keep its secret in .logs/totp-<user>.secret, and prove it with a code.
#   later logins  Cognito answers SOFTWARE_TOKEN_MFA: we send the current 6-digit code.
#
# Tokens land in .logs/token-<user> (access token) and .logs/idtoken-<user> (ID token).
# Usage: labs/e2e/cognito-login.sh <username>
set -euo pipefail
cd "$(dirname "$0")/../.."
TF="${TF:-terraform}"
USER_NAME="${1:?usage: cognito-login.sh <username>}"
CLIENT=$($TF -chdir=infra/30-auth output -raw cli_client_id)
PW=$(cat ".logs/pw-$USER_NAME")
SECRET_FILE=".logs/totp-$USER_NAME.secret"
umask 077

# RFC 6238 TOTP (HMAC-SHA1, 30 s, 6 digits), the same algorithm as Google Authenticator. Cognito
# refuses a code that was already used, so we wait for a fresh 30-second window if needed.
totp() {
  python3 - "$(cat "$SECRET_FILE")" ".logs/totp-$USER_NAME.last" <<'PY'
import base64, hashlib, hmac, os, struct, sys, time
secret, last_file = sys.argv[1], sys.argv[2]
key = base64.b32decode(secret + "=" * (-len(secret) % 8), casefold=True)
last = int(open(last_file).read()) if os.path.exists(last_file) else -1
while (counter := int(time.time()) // 30) == last:
    time.sleep(1)
digest = hmac.new(key, struct.pack(">Q", counter), hashlib.sha1).digest()
offset = digest[-1] & 0x0F
code = (struct.unpack(">I", digest[offset:offset + 4])[0] & 0x7FFFFFFF) % 1_000_000
open(last_file, "w").write(str(counter))
print(f"{code:06d}")
PY
}

# JSON, not the shorthand USERNAME=..,PASSWORD=..: a password may contain characters the
# shorthand parser treats as syntax.
resp=$(aws cognito-idp initiate-auth --client-id "$CLIENT" --auth-flow USER_PASSWORD_AUTH \
  --auth-parameters "$(jq -nc --arg u "$USER_NAME" --arg p "$PW" '{USERNAME: $u, PASSWORD: $p}')" --output json)
challenge=$(jq -r '.ChallengeName // empty' <<<"$resp")
session=$(jq -r '.Session // empty' <<<"$resp")
echo "password accepted; challenge: ${challenge:-none}"

case "$challenge" in
  MFA_SETUP)
    assoc=$(aws cognito-idp associate-software-token --session "$session" --output json)
    jq -r .SecretCode <<<"$assoc" > "$SECRET_FILE"
    session=$(jq -r .Session <<<"$assoc")
    verify=$(aws cognito-idp verify-software-token --session "$session" --user-code "$(totp)" \
      --friendly-device-name lab-script --output json)
    echo "software token verified: $(jq -r .Status <<<"$verify")"
    resp=$(aws cognito-idp respond-to-auth-challenge --client-id "$CLIENT" --challenge-name MFA_SETUP \
      --session "$(jq -r .Session <<<"$verify")" --challenge-responses "USERNAME=$USER_NAME" --output json)
    ;;
  SOFTWARE_TOKEN_MFA)
    [[ -s "$SECRET_FILE" ]] || { echo "$USER_NAME already has an authenticator but $SECRET_FILE is gone:"
      echo "delete the user (aws cognito-idp admin-delete-user) and run cognito-user.sh again"; exit 1; }
    resp=$(aws cognito-idp respond-to-auth-challenge --client-id "$CLIENT" --challenge-name SOFTWARE_TOKEN_MFA \
      --session "$session" --challenge-responses "USERNAME=$USER_NAME,SOFTWARE_TOKEN_MFA_CODE=$(totp)" --output json)
    ;;
  "") ;;
  *) echo "unexpected challenge $challenge"; exit 1 ;;
esac

jq -e '.AuthenticationResult.AccessToken' <<<"$resp" >/dev/null \
  || { echo "no tokens in Cognito's answer:"; jq . <<<"$resp"; exit 1; }
jq -r .AuthenticationResult.AccessToken <<<"$resp" > ".logs/token-$USER_NAME"
jq -r .AuthenticationResult.IdToken <<<"$resp" > ".logs/idtoken-$USER_NAME"
claims() { cut -d. -f2 "$1" | tr '_-' '/+' | awk '{s=$0; while (length(s) % 4) s = s "="; print s}' | base64 -d; }
echo "access token -> .logs/token-$USER_NAME"
claims ".logs/token-$USER_NAME" | jq '{token_use, sub, "cognito:groups", client_id, exp: (.exp | todate)}'
echo "ID token     -> .logs/idtoken-$USER_NAME"
claims ".logs/idtoken-$USER_NAME" | jq '{token_use, "cognito:username", aud, exp: (.exp | todate)}'
