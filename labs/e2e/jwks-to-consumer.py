#!/usr/bin/env python3
"""Turn the Cognito pool's signing key into a Kong consumer with a JWT credential.

Kong OSS's jwt plugin can't fetch a JWKS URL itself: it needs the public key as PEM, stored on a
consumer credential whose "key" equals the token's "iss" claim. Cognito publishes TWO keys (one
signs ID tokens, the other access tokens) under the same issuer, and a Kong credential holds one.
So we pick the key that signed a real ACCESS token (matched by the token's "kid" header).
That is also why Kong will reject an ID token: wrong key, "Invalid signature".

Usage: python3 labs/e2e/jwks-to-consumer.py <issuer> <access-token-file> | kubectl apply -f -
Needs the 'cryptography' package (installed with Ansible in the toolbox).
"""
import base64
import json
import sys
import urllib.request

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric.rsa import RSAPublicNumbers


def b64url_decode(s: str) -> bytes:
    return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))


def main() -> None:
    issuer, token_file = sys.argv[1], sys.argv[2]
    token = open(token_file).read().strip()
    kid = json.loads(b64url_decode(token.split(".")[0]))["kid"]

    with urllib.request.urlopen(f"{issuer}/.well-known/jwks.json", timeout=10) as resp:
        keys = json.load(resp)["keys"]
    jwk = next((k for k in keys if k["kid"] == kid), None)
    if jwk is None:
        sys.exit(f"no key with kid {kid} in {issuer}/.well-known/jwks.json")

    n = int.from_bytes(b64url_decode(jwk["n"]), "big")
    e = int.from_bytes(b64url_decode(jwk["e"]), "big")
    pem = RSAPublicNumbers(e, n).public_key().public_bytes(
        serialization.Encoding.PEM, serialization.PublicFormat.SubjectPublicKeyInfo
    ).decode()

    secret = {
        "apiVersion": "v1",
        "kind": "Secret",
        "metadata": {
            "name": "cognito-jwt",
            "namespace": "campaign",
            "labels": {"konghq.com/credential": "jwt"},
        },
        "stringData": {"key": issuer, "algorithm": "RS256", "rsa_public_key": pem},
    }
    consumer = {
        "apiVersion": "configuration.konghq.com/v1",
        "kind": "KongConsumer",
        "metadata": {
            "name": "cognito-users",
            "namespace": "campaign",
            "annotations": {"kubernetes.io/ingress.class": "kong"},
        },
        "username": "cognito-users",
        "credentials": ["cognito-jwt"],
    }
    # JSON is valid YAML; kubectl accepts a List of both.
    print(json.dumps({"apiVersion": "v1", "kind": "List", "items": [secret, consumer]}, indent=2))
    print(f"# signing key kid={kid} for issuer {issuer}", file=sys.stderr)


if __name__ == "__main__":
    main()
