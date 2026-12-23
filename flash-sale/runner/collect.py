#!/usr/bin/env python3
"""Samples every layer every 5 seconds and appends to CSV files in $OUT.

    redis.csv     Redis CPU, ops/s, bandwidth, hit/miss, the hot list's length, slow commands, PING time
    postgres.csv  connections by state, lock waits, longest running query, commits/s, rows read/s
    k8s.csv       pods ready/pending, restarts, HPA replicas and CPU, app nodes, ASG desired
    app.csv       all pods summed: CPU, Hikari pool (active/idle/pending/timeouts), Tomcat threads,
                  cache hits/misses, rebuilds, errors, shed requests
    pods.csv      the same per pod (to see one pod starve while others are fine)

Every row carries the current phase name (read from $PHASE_FILE, written by run.sh).
Every source is optional and failures are recorded, never fatal: an overloaded component that
stops answering is itself a symptom.

Env: OUT PHASE_FILE REDIS_HOST PGHOST PGPASSWORD [PGUSER=postgres PGDATABASE=shop]
     [NAMESPACE=shop] [POD_TARGETS=host:port,...] [APP_ASG] [INTERVAL=5] [MAX_CONNECTIONS=60]
"""
import csv
import json
import os
import re
import shutil
import subprocess
import sys
import time
import urllib.request
from concurrent.futures import ThreadPoolExecutor

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from rcli import Redis, info  # noqa: E402

OUT = os.environ.get("OUT", ".")
PHASE_FILE = os.environ.get("PHASE_FILE", os.path.join(OUT, ".phase"))
STOP_FILE = os.environ.get("STOP_FILE", os.path.join(OUT, ".stop-collector"))
INTERVAL = float(os.environ.get("INTERVAL", "5"))
NS = os.environ.get("NAMESPACE", "shop")
KUBECTL = shutil.which("kubectl") if not os.environ.get("NO_KUBECTL") else None


LIVE = {}           # csv name -> latest row as a dict (served on /metrics for Prometheus)
LIVE_PODS = {}      # pod name -> latest row from pods.csv


class Writer:
    def __init__(self, name, header):
        self.name = name
        self.header = header
        path = os.path.join(OUT, name)
        new = not os.path.exists(path)
        self.f = open(path, "a", newline="")
        self.w = csv.writer(self.f)
        if new:
            self.w.writerow(header)
            self.f.flush()

    def row(self, values):
        self.w.writerow(values)
        self.f.flush()
        d = dict(zip(self.header, values))
        if self.name == "pods.csv":
            LIVE_PODS[str(d.get("pod"))] = (time.time(), d)
        elif self.name != "redis_slowlog.csv":
            LIVE[self.name] = d


def phase():
    try:
        with open(PHASE_FILE) as f:
            return f.read().strip() or "-"
    except OSError:
        return "-"


def rate(prev, cur, key, dt):
    """Per-second rate of a cumulative counter; handles resets (CONFIG RESETSTAT, pod restarts)."""
    if prev is None or key not in prev or key not in cur or dt <= 0:
        return ""
    d = cur[key] - prev[key]
    if d < 0:
        d = cur[key]
    return round(d / dt, 2)


# ------------------------------------------------------------------------------------------------
# Redis
# ------------------------------------------------------------------------------------------------
class RedisSampler:
    def __init__(self, host):
        self.host = host
        self.r = None
        self.prev = None
        self.prev_t = None
        self.out = Writer("redis.csv", ["ts", "phase", "cpu_pct", "ops", "clients", "mem_mb", "net_out_mbs",
                                        "hits_s", "misses_s", "recent_len", "slow_cmds", "ping_ms", "error"])
        self.slow = Writer("redis_slowlog.csv", ["ts", "phase", "id", "duration_us", "command"])

    def sample(self, ts, ph):
        try:
            if self.r is None:
                self.r = Redis(self.host, timeout=3)
            t0 = time.time()
            self.r.cmd("PING")
            ping_ms = round((time.time() - t0) * 1000, 2)
            i = info(self.r)
            cur = {
                "cpu": float(i.get("used_cpu_sys", 0)) + float(i.get("used_cpu_user", 0)),
                "net": float(i.get("total_net_output_bytes", 0)),
                "hits": float(i.get("keyspace_hits", 0)),
                "misses": float(i.get("keyspace_misses", 0)),
            }
            now = time.time()
            dt = now - self.prev_t if self.prev_t else 0
            cpu = rate(self.prev, cur, "cpu", dt)
            net = rate(self.prev, cur, "net", dt)
            recent_len = self.r.cmd("LLEN", "recent:1")
            slow = self.r.cmd("SLOWLOG", "GET", 20) or []
            self.r.cmd("SLOWLOG", "RESET")
            for e in slow:
                if isinstance(e, list) and len(e) >= 4:
                    cmd = " ".join(str(x) for x in (e[3] or []))[:120]
                    self.slow.row([ts, ph, e[0], e[2], cmd])
            self.out.row([ts, ph, "" if cpu == "" else round(cpu * 100, 1), i.get("instantaneous_ops_per_sec", ""),
                          i.get("connected_clients", ""), round(int(i.get("used_memory", 0)) / 1e6, 1),
                          "" if net == "" else round(net / 1e6, 2), rate(self.prev, cur, "hits", dt),
                          rate(self.prev, cur, "misses", dt), recent_len, len(slow), ping_ms, ""])
            self.prev, self.prev_t = cur, now
        except Exception as e:  # noqa: BLE001
            self.r = None
            self.out.row([ts, ph] + [""] * 10 + [type(e).__name__])


# ------------------------------------------------------------------------------------------------
# Postgres (psql as the superuser: it may use the reserved connection slots, so it still gets in
# when the application has used up max_connections)
# ------------------------------------------------------------------------------------------------
PG_SQL = """
SELECT
 (SELECT count(*) FROM pg_stat_activity WHERE backend_type = 'client backend'),
 (SELECT count(*) FROM pg_stat_activity WHERE backend_type = 'client backend' AND state = 'active'),
 (SELECT count(*) FROM pg_stat_activity WHERE backend_type = 'client backend' AND state = 'idle in transaction'),
 (SELECT count(*) FROM pg_stat_activity WHERE wait_event_type = 'Lock'),
 (SELECT count(*) FROM pg_stat_activity WHERE wait_event_type = 'LWLock'),
 (SELECT count(*) FROM pg_stat_activity WHERE wait_event_type = 'IO'),
 (SELECT round(coalesce(max(extract(epoch FROM now() - query_start)), 0)::numeric, 2) FROM pg_stat_activity
   WHERE state = 'active' AND backend_type = 'client backend' AND pid <> pg_backend_pid()),
 d.xact_commit, d.xact_rollback, d.tup_returned, d.tup_fetched, d.blks_read, d.deadlocks,
 (SELECT coalesce(seq_tup_read, 0) FROM pg_stat_user_tables WHERE relname = 'orders'),
 (SELECT coalesce(idx_scan, 0) FROM pg_stat_user_tables WHERE relname = 'orders'),
 (SELECT coalesce(sum(calls), 0) FROM pg_stat_statements),
 (SELECT stock FROM products WHERE id = 1)
FROM pg_stat_database d WHERE d.datname = current_database();
"""


class PgSampler:
    COLS = ["conns", "active", "idle_in_tx", "lock_waits", "lwlock_waits", "io_waits", "longest_active_s",
            "commit", "rollback", "tup_returned", "tup_fetched", "blks_read", "deadlocks", "orders_seq_tup_read",
            "orders_idx_scan", "calls", "flash_stock"]

    def __init__(self):
        self.prev = None
        self.prev_t = None
        self.out = Writer("postgres.csv", ["ts", "phase", "conns", "active", "idle_in_tx", "lock_waits", "lwlock_waits",
                                           "io_waits", "longest_active_s", "commits_s", "rollbacks_s",
                                           "rows_read_s", "orders_rows_scanned_s", "orders_idx_scans_s",
                                           "queries_s", "blks_read_s", "deadlocks", "flash_stock", "max_conns", "error"])

    def sample(self, ts, ph):
        try:
            p = subprocess.run(["psql", "-X", "-At", "-F", ",", "-c", PG_SQL], capture_output=True, text=True,
                               timeout=8, env={**os.environ, "PGCONNECT_TIMEOUT": "4"})
            if p.returncode != 0:
                raise RuntimeError(p.stderr.strip().splitlines()[-1] if p.stderr.strip() else "psql failed")
            vals = p.stdout.strip().split(",")
            cur = {k: float(v) if v not in ("", None) else 0.0 for k, v in zip(self.COLS, vals)}
            now = time.time()
            dt = now - self.prev_t if self.prev_t else 0
            self.out.row([ts, ph, int(cur["conns"]), int(cur["active"]), int(cur["idle_in_tx"]), int(cur["lock_waits"]),
                          int(cur["lwlock_waits"]), int(cur["io_waits"]), cur["longest_active_s"],
                          rate(self.prev, cur, "commit", dt), rate(self.prev, cur, "rollback", dt),
                          rate(self.prev, cur, "tup_returned", dt), rate(self.prev, cur, "orders_seq_tup_read", dt),
                          rate(self.prev, cur, "orders_idx_scan", dt), rate(self.prev, cur, "calls", dt),
                          rate(self.prev, cur, "blks_read", dt), int(cur["deadlocks"]), int(cur["flash_stock"]),
                          os.environ.get("MAX_CONNECTIONS", "60"), ""])
            self.prev, self.prev_t = cur, now
        except Exception as e:  # noqa: BLE001
            msg = str(e).replace(",", ";")[:120]
            self.out.row([ts, ph] + [""] * 17 + [msg])


# ------------------------------------------------------------------------------------------------
# Kubernetes + the app's own metrics (each pod's /actuator/prometheus, scraped directly)
# ------------------------------------------------------------------------------------------------
# Direct connections only: pod IPs are inside the VPC, never through an HTTP proxy.
OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}))
PROM_LINE = re.compile(r'^([a-zA-Z_:][a-zA-Z0-9_:]*)(\{[^}]*\})?\s+([-+0-9.eE]+|NaN|\+Inf|-Inf)')


def parse_prom(text):
    out = {}
    for line in text.splitlines():
        if not line or line[0] == "#":
            continue
        m = PROM_LINE.match(line)
        if not m:
            continue
        name, labels, val = m.group(1), m.group(2) or "", m.group(3)
        try:
            v = float(val)
        except ValueError:
            continue
        out[name + labels] = v
    return out


def pick(metrics, prefix, contains=""):
    return sum(v for k, v in metrics.items() if k.startswith(prefix) and contains in k)


def kubectl_json(*args):
    p = subprocess.run([KUBECTL, *args, "-o", "json"], capture_output=True, text=True, timeout=10)
    if p.returncode != 0:
        raise RuntimeError(p.stderr.strip()[:100])
    return json.loads(p.stdout)


class ClusterSampler:
    APP_COUNTERS = ["timeouts", "local_hit", "redis_hit", "redis_miss", "stale", "rebuilds", "rebuilds_hot", "sf_waits",
                    "errors", "shed", "payments"]

    def __init__(self):
        self.k8s = Writer("k8s.csv", ["ts", "phase", "pods_total", "pods_ready", "pods_pending", "restarts", "hpa_current",
                                      "hpa_desired", "hpa_cpu_pct", "hpa_min", "hpa_max", "app_nodes_ready", "asg_desired",
                                      "error"])
        self.app = Writer("app.csv", ["ts", "phase", "pods_scraped", "scrape_fail", "cpu_avg_pct", "cpu_max_pct",
                                      "hikari_active", "hikari_idle", "hikari_pending", "hikari_max", "hikari_timeouts_s",
                                      "threads_busy", "inflight", "local_hit_s", "redis_hit_s", "redis_miss_s", "stale_s",
                                      "rebuilds_s", "rebuilds_hot_s", "singleflight_waits_s", "errors_s", "shed_s",
                                      "payments_s"])
        self.pods = Writer("pods.csv", ["ts", "phase", "pod", "ready", "cpu_pct", "hikari_active", "hikari_pending",
                                        "hikari_total", "threads_busy", "inflight", "errors_s", "scrape_ok"])
        self.prev = {}
        self.asg_desired = ""
        self.asg_t = 0
        self.pool = ThreadPoolExecutor(4)

    def targets(self):
        static = os.environ.get("POD_TARGETS")
        if static:
            return [(t, t, True) for t in static.split(",")], {}
        pods = kubectl_json("-n", NS, "get", "pods", "-l", "app=shop")["items"]
        return [(p["metadata"]["name"], f'{p["status"].get("podIP")}:8080',
                 any(c["type"] == "Ready" and c["status"] == "True" for c in p["status"].get("conditions", [])))
                for p in pods if p["status"].get("podIP") and p["metadata"].get("deletionTimestamp") is None], pods

    @staticmethod
    def scrape(target):
        try:
            with OPENER.open(f"http://{target}/actuator/prometheus", timeout=2.5) as r:
                return parse_prom(r.read().decode())
        except Exception:  # noqa: BLE001
            return None

    def sample(self, ts, ph):
        err = ""
        try:
            targets, pods = self.targets()
        except Exception as e:  # noqa: BLE001
            targets, pods, err = [], [], str(e).replace(",", ";")[:100]

        # --- kubernetes objects
        if KUBECTL and not os.environ.get("POD_TARGETS"):
            try:
                total = len([p for p in pods if p["metadata"].get("deletionTimestamp") is None])
                ready = sum(1 for p in pods if any(c["type"] == "Ready" and c["status"] == "True"
                                                   for c in p["status"].get("conditions", [])))
                pending = sum(1 for p in pods if p["status"].get("phase") == "Pending")
                restarts = sum(cs.get("restartCount", 0) for p in pods for cs in p["status"].get("containerStatuses", []))
                hpa = kubectl_json("-n", NS, "get", "hpa", "shop")
                st, sp = hpa.get("status", {}), hpa.get("spec", {})
                cpu = ""
                for m in st.get("currentMetrics", []) or []:
                    if m.get("type") == "Resource":
                        cpu = m["resource"]["current"].get("averageUtilization", "")
                nodes = kubectl_json("get", "nodes", "-l", "role=app")["items"]
                nready = sum(1 for n in nodes if any(c["type"] == "Ready" and c["status"] == "True"
                                                     for c in n["status"].get("conditions", [])))
                asg = os.environ.get("APP_ASG")
                if asg and time.time() - self.asg_t > 15:
                    self.asg_t = time.time()
                    p = subprocess.run(["aws", "autoscaling", "describe-auto-scaling-groups", "--auto-scaling-group-names",
                                        asg, "--query", "AutoScalingGroups[0].DesiredCapacity", "--output", "text"],
                                       capture_output=True, text=True, timeout=10)
                    self.asg_desired = p.stdout.strip() if p.returncode == 0 else ""
                self.k8s.row([ts, ph, total, ready, pending, restarts, st.get("currentReplicas", ""),
                              st.get("desiredReplicas", ""), cpu, sp.get("minReplicas", ""), sp.get("maxReplicas", ""),
                              nready, self.asg_desired, err])
            except Exception as e:  # noqa: BLE001
                self.k8s.row([ts, ph] + [""] * 11 + [str(e).replace(",", ";")[:100]])

        # --- the app
        results = list(self.pool.map(lambda t: (t, self.scrape(t[1])), targets))
        agg = {k: 0.0 for k in ["active", "idle", "pending", "max", "busy", "inflight"]}
        rates = {k: 0.0 for k in self.APP_COUNTERS}
        cpus, ok, fail = [], 0, 0
        now = time.time()
        for (name, target, ready), m in results:
            if m is None:
                fail += 1
                self.pods.row([ts, ph, name, int(ready)] + [""] * 7 + [0])
                continue
            ok += 1
            cur = {
                "timeouts": pick(m, "hikaricp_connections_timeout_total"),
                "local_hit": pick(m, "shop_cache_total", 'layer="local",result="hit"'),
                "redis_hit": pick(m, "shop_cache_total", 'layer="redis",result="hit"'),
                "redis_miss": pick(m, "shop_cache_total", 'layer="redis",result="miss"'),
                "stale": pick(m, "shop_cache_total", 'result="stale"'),
                "rebuilds": pick(m, "shop_product_rebuilds_total"),
                "rebuilds_hot": pick(m, "shop_product_rebuilds_total", 'product="hot"'),
                "sf_waits": pick(m, "shop_singleflight_waits_total"),
                "errors": pick(m, "shop_errors_total"),
                "shed": pick(m, "shop_shed_total"),
                "payments": pick(m, "shop_payment_seconds_count"),
            }
            prev = self.prev.get(name)
            dt = now - prev[1] if prev else 0
            for k in self.APP_COUNTERS:
                r = rate(prev[0] if prev else None, cur, k, dt)
                rates[k] += r if r != "" else 0
            self.prev[name] = (cur, now)
            cpu = pick(m, "process_cpu_usage") * 100
            cpus.append(cpu)
            active = pick(m, "hikaricp_connections_active")
            pending = pick(m, "hikaricp_connections_pending")
            total = pick(m, "hikaricp_connections{")
            agg["active"] += active
            agg["idle"] += pick(m, "hikaricp_connections_idle")
            agg["pending"] += pending
            agg["max"] += pick(m, "hikaricp_connections_max")
            busy = pick(m, "tomcat_threads_busy_threads")
            agg["busy"] += busy
            inflight = pick(m, "shop_inflight_requests")
            agg["inflight"] += inflight
            perr = rate(prev[0] if prev else None, cur, "errors", dt)
            self.pods.row([ts, ph, name, int(ready), round(cpu, 1), int(active), int(pending), int(total), int(busy),
                           int(inflight), perr, 1])
        if ok == 0:
            # No pod answered: leave the numbers empty (a 0 would look like "idle" on the charts).
            self.app.row([ts, ph, ok, fail] + [""] * 19)
            return
        self.app.row([ts, ph, ok, fail, round(sum(cpus) / len(cpus), 1) if cpus else "",
                      round(max(cpus), 1) if cpus else "", int(agg["active"]), int(agg["idle"]), int(agg["pending"]),
                      int(agg["max"]), round(rates["timeouts"], 2), int(agg["busy"]), int(agg["inflight"]),
                      round(rates["local_hit"], 1), round(rates["redis_hit"], 1), round(rates["redis_miss"], 1),
                      round(rates["stale"], 1), round(rates["rebuilds"], 2), round(rates["rebuilds_hot"], 2),
                      round(rates["sf_waits"], 1),
                      round(rates["errors"], 1), round(rates["shed"], 1), round(rates["payments"], 1)])


# ------------------------------------------------------------------------------------------------
# Live view: the same numbers as the CSVs, served for Prometheus/Grafana and the laptop probe
# ------------------------------------------------------------------------------------------------
PHASE_JSON = os.environ.get("PHASE_JSON", os.path.join(os.path.dirname(PHASE_FILE), "phase.json"))


# Same order as monitoring/make_dashboard.py: Grafana maps these numbers back to names and colours.
PHASES = ["setup", "gap", "baseline", "capacity", "A-naive", "A-fixed", "B-naive", "B-fixed",
          "C-naive", "C-fixed", "D-naive", "D-fixed", "E-naive", "E-fixed", "end"]


def phase_info():
    try:
        with open(PHASE_JSON) as f:
            info = json.load(f)
    except (OSError, ValueError):
        info = {"phase": phase(), "desc": "", "started": 0, "duration": 0}
    now = time.time()
    info["elapsed"] = int(now - info.get("started", now)) if info.get("started") else 0
    info["remaining"] = max(0, int(info.get("started", 0) + info.get("duration", 0) - now)) if info.get("duration") else 0
    return info


def esc(v):
    return str(v).replace("\\", "\\\\").replace('"', "'").replace("\n", " ")


def metrics_text():
    out = []
    info = phase_info()
    out.append(f'flash_phase{{phase="{esc(info.get("phase", "-"))}",desc="{esc(info.get("desc", ""))}"}} 1')
    out.append(f"flash_phase_index {PHASES.index(info.get('phase')) if info.get('phase') in PHASES else 1}")
    out.append(f"flash_phase_elapsed_seconds {info['elapsed']}")
    out.append(f"flash_phase_remaining_seconds {info['remaining']}")
    for csvname, row in list(LIVE.items()):
        src = csvname.replace(".csv", "")
        for k, v in row.items():
            if k in ("ts", "phase"):
                continue
            try:
                out.append(f"flash_{src}_{k} {float(v)}")
            except (TypeError, ValueError):
                continue
    cutoff = time.time() - 30   # forget pods that stopped answering 30 s ago
    for pod, (t, row) in list(LIVE_PODS.items()):
        if t < cutoff:
            continue
        for k, v in row.items():
            if k in ("ts", "phase", "pod"):
                continue
            try:
                out.append(f'flash_pod_{k}{{pod="{esc(pod)}"}} {float(v)}')
            except (TypeError, ValueError):
                continue
    return "\n".join(out) + "\n"


def serve(port):
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

    class H(BaseHTTPRequestHandler):
        def do_GET(self):  # noqa: N802
            if self.path.startswith("/metrics"):
                body, ctype = metrics_text().encode(), "text/plain; version=0.0.4"
            elif self.path.startswith("/phase"):
                body, ctype = json.dumps(phase_info()).encode(), "application/json"
            else:
                self.send_response(404)
                self.end_headers()
                return
            self.send_response(200)
            self.send_header("Content-Type", ctype)
            self.send_header("Access-Control-Allow-Origin", "*")
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *a):
            pass

    import threading
    srv = ThreadingHTTPServer(("0.0.0.0", port), H)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    print(f"collector: live metrics on :{port}/metrics and :{port}/phase", flush=True)


def main():
    os.makedirs(OUT, exist_ok=True)
    try:
        serve(int(os.environ.get("LIVE_PORT", "9500")))
    except OSError as e:
        print(f"collector: live endpoint disabled: {e}", flush=True)
    samplers = []
    if os.environ.get("REDIS_HOST"):
        samplers.append(RedisSampler(os.environ["REDIS_HOST"]))
    if os.environ.get("PGHOST"):
        samplers.append(PgSampler())
    samplers.append(ClusterSampler())
    print(f"collector: {len(samplers)} samplers, every {INTERVAL}s -> {OUT}", flush=True)
    while True:
        t0 = time.time()
        ts = int(t0)
        ph = phase()
        with ThreadPoolExecutor(len(samplers)) as ex:
            list(ex.map(lambda s: s.sample(ts, ph), samplers))
        if os.path.exists(STOP_FILE):
            break
        time.sleep(max(0.5, INTERVAL - (time.time() - t0)))


if __name__ == "__main__":
    main()
