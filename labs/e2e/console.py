#!/usr/bin/env python3
"""Lab console: serves the browser page (labs/e2e/ui) and a small admin API next to it.

The page itself logs users in through Cognito and calls the campaign API through Kong with their
access token, exactly like a real client. The admin API is the lab's shortcut for what you'd
otherwise do with the CLI scripts: it runs `aws cognito-idp ...` and `kubectl ...` here, in the
toolbox, with the LAB'S OWN AWS keys.

That makes it powerful, so it only answers requests that come from this page:
  - every /admin call must carry the header X-Lab-Console: 1. A page on another site can't add a
    custom header to a cross-site request without a CORS preflight, and this server never
    approves one (it has no CORS headers at all).
  - Origin, when sent, must be http://localhost:8080 (or http://127.0.0.1:8080).
  - Host must be localhost or 127.0.0.1, which blocks DNS-rebinding tricks.
In production none of this would exist: admins would log in through Cognito like everyone else
(an "admins" group in their token) and a backend with its own IAM role would do these calls.

Usage (from the repo root, inside the toolbox): python3 labs/e2e/console.py      (ui.sh does this)
"""
import json
import os
import re
import secrets
import string
import subprocess
import sys
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", ".."))
UI_DIR = os.path.join(HERE, "ui")
LOGS = os.path.join(REPO, ".logs")
TF = os.environ.get("TF", "terraform")
PORT = int(os.environ.get("CONSOLE_PORT", "8080"))
# The page itself sends anyone on 127.0.0.1 to localhost (Cognito's callback URL), but accept both.
ALLOWED_ORIGINS = {f"http://localhost:{PORT}", f"http://127.0.0.1:{PORT}"}
TENANTS = ["acme", "globex"]
USERNAME_RE = re.compile(r"^[a-z][a-z0-9_-]{1,30}$")


def run(cmd, timeout=60):
    proc = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
    if proc.returncode != 0:
        raise RuntimeError((proc.stderr or proc.stdout).strip()[-500:] or f"{cmd[0]} failed")
    return proc.stdout


def cognito(*args):
    out = run(["aws", "cognito-idp", *args, "--output", "json"])
    return json.loads(out) if out.strip() else {}


def new_password():
    # 18 characters, every class the pool requires; no "=" or "," (see cognito-user.sh). It may
    # start with "-", so callers pass it as --password=<pw>: the CLI would read "--password -x..."
    # as a missing value followed by an unknown option.
    pick = secrets.choice
    chars = [pick(string.ascii_lowercase), pick(string.ascii_uppercase), pick(string.digits), pick("!#%+-?@^_")]
    chars += [pick(string.ascii_letters + string.digits) for _ in range(14)]
    secrets.SystemRandom().shuffle(chars)
    return "".join(chars)


def save_password(username, password):
    # Same file the CLI scripts use, so cognito-login.sh and smoke.sh work for UI-made users too.
    os.makedirs(LOGS, exist_ok=True)
    path = os.path.join(LOGS, f"pw-{username}")
    with open(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
        f.write(password + "\n")


POOL = None  # read on start-up


def list_users():
    # One call per tenant group instead of one per user: each `aws` call costs ~1 s of start-up.
    # The CLI follows PaginationToken by itself, so these return every user.
    tenants_of = {}
    for t in TENANTS:
        for u in cognito("list-users-in-group", "--user-pool-id", POOL, "--group-name", f"tenant-{t}").get("Users", []):
            tenants_of.setdefault(u["Username"], []).append(t)
    users = []
    for u in cognito("list-users", "--user-pool-id", POOL).get("Users", []):
        name = u["Username"]
        users.append({
            "username": name,
            "status": u.get("UserStatus"),
            "enabled": u.get("Enabled"),
            "created": u.get("UserCreateDate"),
            "tenants": tenants_of.get(name, []),
            "has_cli_mfa_secret": os.path.exists(os.path.join(LOGS, f"totp-{name}.secret")),
        })
    return sorted(users, key=lambda x: x["username"])


def user_exists(username):
    try:
        cognito("admin-get-user", "--user-pool-id", POOL, "--username", username)
        return True
    except RuntimeError as e:
        if "UserNotFoundException" in str(e):
            return False
        raise   # expired keys, throttling...: show the real error, don't try to create the user


def create_user(username, tenant):
    if not USERNAME_RE.match(username or ""):
        raise ValueError("username: 2-31 characters, lower-case letters, digits, - or _, starting with a letter")
    if tenant not in TENANTS:
        raise ValueError(f"tenant must be one of {TENANTS}")
    existed = user_exists(username)
    if not existed:
        cognito("admin-create-user", "--user-pool-id", POOL, "--username", username, "--message-action", "SUPPRESS")
    password = new_password()
    cognito("admin-set-user-password", "--user-pool-id", POOL, "--username", username,
            f"--password={password}", "--permanent")
    for other in TENANTS:   # one tenant per user
        if other != tenant:
            try:
                cognito("admin-remove-user-from-group", "--user-pool-id", POOL, "--username", username,
                        "--group-name", f"tenant-{other}")
            except RuntimeError:
                pass
    cognito("admin-add-user-to-group", "--user-pool-id", POOL, "--username", username, "--group-name", f"tenant-{tenant}")
    save_password(username, password)
    return {"username": username, "tenant": tenant, "password": password, "existed": existed}


def reset_password(username):
    password = new_password()
    cognito("admin-set-user-password", "--user-pool-id", POOL, "--username", username,
            f"--password={password}", "--permanent")
    save_password(username, password)
    return {"username": username, "password": password}


def sign_out_everywhere(username):
    # Revokes the user's refresh tokens. Access tokens already issued stay valid until they expire,
    # because Kong checks them offline (signature + exp) and never asks Cognito.
    cognito("admin-user-global-sign-out", "--user-pool-id", POOL, "--username", username)
    return {"username": username, "signed_out": True}


def delete_user(username):
    cognito("admin-delete-user", "--user-pool-id", POOL, "--username", username)
    for f in (f"pw-{username}", f"totp-{username}.secret", f"totp-{username}.last", f"token-{username}", f"idtoken-{username}"):
        try:
            os.remove(os.path.join(LOGS, f))
        except FileNotFoundError:
            pass
    return {"username": username, "deleted": True}


def provider_stats():
    out = run(["kubectl", "-n", "tools", "exec", "deploy/redis-cli", "--",
               "wget", "-qO-", "http://provider.campaign.svc.cluster.local:8081/stats"], timeout=20)
    return json.loads(out)


def cluster_view():
    nodes = json.loads(run(["kubectl", "get", "nodes", "-o", "json"], timeout=20))["items"]
    pods = json.loads(run(["kubectl", "get", "pods", "-A", "-o", "json"], timeout=20))["items"]
    return {
        "nodes": [{
            "name": n["metadata"]["name"],
            "role": n["metadata"].get("labels", {}).get("role", ""),
            "type": n["metadata"].get("labels", {}).get("node.kubernetes.io/instance-type", ""),
            "ready": next((c["status"] for c in n["status"].get("conditions", []) if c["type"] == "Ready"), "Unknown"),
            "created": n["metadata"]["creationTimestamp"],
        } for n in nodes],
        "pods": [{
            "namespace": p["metadata"]["namespace"],
            "name": p["metadata"]["name"],
            "phase": "Terminating" if p["metadata"].get("deletionTimestamp") else p["status"].get("phase", ""),
            "node": p["spec"].get("nodeName", ""),
            "created": p["metadata"]["creationTimestamp"],
        } for p in pods if p["metadata"]["namespace"] in ("campaign", "workers", "kong", "lab30", "tools")],
    }


class Handler(SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=UI_DIR, **kwargs)

    def end_headers(self):
        # config.js changes with every lab; a cached copy would send the login to last lab's pool.
        self.send_header("Cache-Control", "no-store")
        super().end_headers()

    def log_message(self, fmt, *args):
        sys.stdout.write(f"{self.log_date_time_string()}  {fmt % args}\n")

    def refuse_reason(self):
        if self.headers.get("X-Lab-Console") != "1":
            return "missing X-Lab-Console header"
        origin = self.headers.get("Origin")
        if origin and origin not in ALLOWED_ORIGINS:
            return f"origin {origin} not allowed"
        host = (self.headers.get("Host") or "").rsplit(":", 1)[0]
        if host not in ("localhost", "127.0.0.1"):
            return f"host {host} not allowed"
        return None

    def reply(self, status, body):
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def admin(self, method):
        reason = self.refuse_reason()
        if reason:
            return self.reply(403, {"error": reason})
        parts = [p for p in urlparse(self.path).path.split("/") if p][1:]   # drop "admin"
        try:
            body = {}
            if method == "POST" and int(self.headers.get("Content-Length") or 0):
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            if method == "GET" and parts == ["users"]:
                return self.reply(200, {"users": list_users()})
            if method == "POST" and parts == ["users"]:
                return self.reply(200, create_user(body.get("username", "").strip(), body.get("tenant", "")))
            if len(parts) == 3 and parts[0] == "users" and USERNAME_RE.match(parts[1]) and method == "POST":
                if parts[2] == "reset":
                    return self.reply(200, reset_password(parts[1]))
                if parts[2] == "signout":
                    return self.reply(200, sign_out_everywhere(parts[1]))
            if len(parts) == 2 and parts[0] == "users" and USERNAME_RE.match(parts[1]) and method == "DELETE":
                return self.reply(200, delete_user(parts[1]))
            if method == "GET" and parts == ["provider"]:
                return self.reply(200, provider_stats())
            if method == "GET" and parts == ["cluster"]:
                return self.reply(200, cluster_view())
            return self.reply(404, {"error": "no such admin endpoint"})
        except ValueError as e:
            return self.reply(400, {"error": str(e)})
        except Exception as e:   # aws/kubectl failures: show their message in the page
            return self.reply(500, {"error": str(e)})

    def do_GET(self):
        if self.path.startswith("/admin/"):
            return self.admin("GET")
        return super().do_GET()

    def do_POST(self):
        if self.path.startswith("/admin/"):
            return self.admin("POST")
        self.reply(405, {"error": "method not allowed"})

    def do_DELETE(self):
        if self.path.startswith("/admin/"):
            return self.admin("DELETE")
        self.reply(405, {"error": "method not allowed"})


def main():
    global POOL
    POOL = run([TF, f"-chdir={os.path.join(REPO, 'infra', '30-auth')}", "output", "-raw", "user_pool_id"]).strip()
    # 0.0.0.0 inside the container; Docker publishes it only on your Mac's 127.0.0.1 (toolbox.sh).
    server = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    print(f"lab console for user pool {POOL}: open http://localhost:{PORT} on your Mac (Ctrl-C to stop)")
    server.serve_forever()


if __name__ == "__main__":
    main()
