import base64, hashlib, json, time, urllib.parse
from http.server import BaseHTTPRequestHandler, HTTPServer
challenges, camps = {}, {}
def b64(d): return base64.urlsafe_b64encode(json.dumps(d).encode()).decode().rstrip("=")
def jwt(use): return f"{b64({'alg':'RS256'})}.{b64({'token_use':use,'cognito:username':'alice','cognito:groups':['tenant-acme'],'exp':int(time.time())+900})}.sig"
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def cors(self):
        self.send_header("Access-Control-Allow-Origin", "http://localhost:8080"); self.send_header("Access-Control-Allow-Headers", "Authorization, Content-Type"); self.send_header("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
    def reply(self, code, body):
        self.send_response(code); self.cors(); self.send_header("Content-Type", "application/json"); self.end_headers(); self.wfile.write(json.dumps(body).encode())
    def do_OPTIONS(self): self.send_response(200); self.cors(); self.end_headers()
    def use(self):
        t = self.headers.get("Authorization", "").removeprefix("Bearer ")
        return json.loads(base64.urlsafe_b64decode(t.split(".")[1] + "==")).get("token_use") if t.count(".") == 2 else None
    def do_GET(self):
        u = urllib.parse.urlparse(self.path); q = dict(urllib.parse.parse_qsl(u.query))
        if u.path == "/oauth2/authorize":
            challenges["abc"] = q["code_challenge"]; self.send_response(302); self.send_header("Location", f"{q['redirect_uri']}?code=abc&state={q['state']}"); self.end_headers(); return
        if self.use() != "access": return self.reply(401, {"message": "Unauthorized"})
        if u.path == "/api/queue": return self.reply(200, {"waiting": 3})
        if u.path.startswith("/api/campaigns/"):
            c = camps[u.path.split("/")[-1]]; c["delivered"] = min(c["total"], c["delivered"] + 500); c["state"] = "COMPLETED" if c["delivered"] == c["total"] else "SENDING"; return self.reply(200, c)
    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"])).decode()
        if self.path == "/oauth2/token":
            p = dict(urllib.parse.parse_qsl(body))
            if p["grant_type"] == "authorization_code":
                h = base64.urlsafe_b64encode(hashlib.sha256(p["code_verifier"].encode()).digest()).decode().rstrip("=")
                if h != challenges.get(p["code"]): return self.reply(400, {"error": "invalid_grant"})
            return self.reply(200, {"id_token": jwt("id"), "access_token": jwt("access"), "refresh_token": "r1", "expires_in": 900})
        if self.path == "/api/campaigns":
            if self.use() != "access": return self.reply(401, {"message": "Unauthorized"})
            d = json.loads(body); cid = f"c-{len(camps)+1:08d}"
            camps[cid] = {"id": cid, "state": "QUEUED", "total": d["audienceSize"], "delivered": 0, "failed": 0, "batches": d["audienceSize"] // 100, "createdAt": "2026-12-13T05:05:00Z"}
            return self.reply(202, camps[cid])
HTTPServer(("127.0.0.1", 9000), H).serve_forever()
