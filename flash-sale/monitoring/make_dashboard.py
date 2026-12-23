#!/usr/bin/env python3
"""Generates grafana/dashboards/flash-sale.json (committed; re-run after editing this file).

Layout follows how you'd debug:
  Now           which phase is running, what it is, how long is left, the phase timeline
  Users (RED)   Rate, Errors, Duration as the load generator sees them, with the SLO line
  App (USE)     Utilization / Saturation / Errors of the app pods: CPU, threads, DB pool, cache
  Redis, Postgres, Kubernetes   USE for each dependency and for the cluster
"""
import json
import os

PHASES = ["setup", "gap", "baseline", "capacity", "A-naive", "A-fixed", "B-naive", "B-fixed",
          "C-naive", "C-fixed", "D-naive", "D-fixed", "E-naive", "E-fixed", "end"]


def color(p):
    if p.endswith("-naive"):
        return "red"
    if p.endswith("-fixed"):
        return "green"
    return {"baseline": "blue", "capacity": "purple"}.get(p, "#808080")


PHASE_MAPPING = [{"type": "value", "options": {str(i): {"text": p, "color": color(p), "index": i}
                                               for i, p in enumerate(PHASES)}}]

panels = []
y = 0
pid = 1


def nid():
    global pid
    pid += 1
    return pid


def row(title):
    global y
    panels.append({"type": "row", "title": title, "id": nid(), "collapsed": False,
                   "gridPos": {"h": 1, "w": 24, "x": 0, "y": y}})
    y += 1


def ts(title, targets, x, w, h=7, unit="short", desc="", line=None, line_label=""):
    """Time series panel. line = a threshold drawn as a dashed red line (SLO, limit)."""
    fc = {"defaults": {"unit": unit, "custom": {"lineWidth": 2, "fillOpacity": 8, "spanNulls": False}},
          "overrides": []}
    if line is not None:
        fc["defaults"]["thresholds"] = {"mode": "absolute",
                                        "steps": [{"color": "transparent", "value": None},
                                                  {"color": "red", "value": line}]}
        fc["defaults"]["custom"]["thresholdsStyle"] = {"mode": "dashed"}
    panels.append({
        "type": "timeseries", "title": title, "id": nid(), "description": desc,
        "datasource": {"type": "prometheus", "uid": "prom"},
        "gridPos": {"h": h, "w": w, "x": x, "y": y},
        "fieldConfig": fc,
        "options": {"legend": {"displayMode": "list", "placement": "bottom"}, "tooltip": {"mode": "multi"}},
        "targets": [{"refId": chr(65 + i), "expr": e, "legendFormat": l, "datasource": {"type": "prometheus", "uid": "prom"}}
                    for i, (e, l) in enumerate(targets)],
    })


def stat(title, expr, legend, x, w, h=4, unit="none", text_mode="value", mappings=None, desc=""):
    panels.append({
        "type": "stat", "title": title, "id": nid(), "description": desc,
        "datasource": {"type": "prometheus", "uid": "prom"},
        "gridPos": {"h": h, "w": w, "x": x, "y": y},
        "fieldConfig": {"defaults": {"unit": unit, "mappings": mappings or [],
                                     "thresholds": {"mode": "absolute", "steps": [{"color": "text", "value": None}]}},
                        "overrides": []},
        "options": {"reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False},
                    "textMode": text_mode, "colorMode": "value", "graphMode": "none", "justifyMode": "auto"},
        "targets": [{"refId": "A", "expr": expr, "legendFormat": legend, "instant": True,
                     "datasource": {"type": "prometheus", "uid": "prom"}}],
    })


# ---------------------------------------------------------------------------------------------
row("Now: which experiment is running")
stat("Phase", "flash_phase_index", "", 0, 5, mappings=PHASE_MAPPING,
     desc="naive = the bottleneck is ON (red); fixed = the fix is ON (green)")
stat("What's happening", "flash_phase", "{{desc}}", 5, 14, text_mode="name")
stat("Time left in this phase", "flash_phase_remaining_seconds", "", 19, 5, unit="s")
y += 4
panels.append({
    "type": "state-timeline", "title": "Phase timeline", "id": nid(),
    "datasource": {"type": "prometheus", "uid": "prom"},
    "gridPos": {"h": 4, "w": 24, "x": 0, "y": y},
    "fieldConfig": {"defaults": {"mappings": PHASE_MAPPING, "color": {"mode": "thresholds"},
                                 "thresholds": {"mode": "absolute", "steps": [{"color": "#808080", "value": None}]}},
                    "overrides": []},
    "options": {"showValue": "auto", "rowHeight": 0.8, "mergeValues": True, "legend": {"showLegend": False}},
    "targets": [{"refId": "A", "expr": "flash_phase_index", "legendFormat": "phase",
                 "datasource": {"type": "prometheus", "uid": "prom"}}],
})
y += 4

# ---------------------------------------------------------------------------------------------
row("Users (RED): what the load generator sees. SLO: p95 < 300 ms, 99.5% success")
ts("Latency p95 by endpoint", [("max by (name) (k6_http_req_duration_p95{name!=\"\"})", "{{name}}")], 0, 8,
   unit="s", line=0.3, desc="Duration. Dashed line = the 300 ms SLO.")
ts("Requests per second by endpoint", [("sum by (name) (rate(k6_http_reqs_total{name!=\"\"}[30s]))", "{{name}}")], 8, 8,
   unit="reqps", desc="Rate")
ts("Failed requests per second", [("sum by (name) (rate(k6_http_reqs_total{expected_response=\"false\"}[30s]))", "{{name}}")],
   16, 8, unit="reqps", desc="Errors: timeouts, 5xx, shed requests")
y += 7
ts("Requests sent vs user actions (retry amplification)",
   [("sum(rate(k6_shop_attempts_total[30s]))", "requests sent"), ("sum(rate(k6_iterations_total[30s]))", "user actions")],
   0, 12, unit="reqps", desc="When 'sent' pulls away from 'actions', clients are retrying (scenario D)")
ts("Latency p50 / p99, all endpoints",
   [("max(k6_http_req_duration_p50{name!=\"\"})", "p50 (worst endpoint)"),
    ("max(k6_http_req_duration_p99{name!=\"\"})", "p99 (worst endpoint)")], 12, 12, unit="s", line=0.3,
   desc="Averages hide the tail: watch p99 move long before p50")
y += 7

# ---------------------------------------------------------------------------------------------
row("App pods (USE): utilization, saturation, errors")
ts("CPU (% of the 250m limit)", [("flash_app_cpu_avg_pct", "average"), ("flash_app_cpu_max_pct", "busiest pod")], 0, 6,
   unit="percent", line=100)
ts("CPU per pod", [("flash_pod_cpu_pct", "{{pod}}")], 6, 6, unit="percent", line=100)
ts("Tomcat busy threads + requests in flight", [("flash_app_threads_busy", "busy threads"), ("flash_app_inflight", "in flight")],
   12, 6, desc="Saturation: requests waiting for a thread")
ts("DB connection pool (Hikari)", [("flash_app_hikari_active", "active"), ("flash_app_hikari_pending", "waiting for a connection"),
                                   ("flash_app_hikari_max", "pool size")], 18, 6,
   desc="Saturation: 'waiting' > 0 means requests queue for a connection")
y += 7
ts("Cache: per-pod hits, Redis hits / misses per second",
   [("flash_app_local_hit_s", "local (pod) hits"), ("flash_app_redis_hit_s", "Redis hits"), ("flash_app_redis_miss_s", "Redis misses"),
    ("flash_app_stale_s", "stale served")], 0, 8, unit="reqps")
ts("Flash product page rebuilt from Postgres (stampede)", [("flash_app_rebuilds_hot_s", "rebuilds/s")], 8, 8, unit="reqps",
   desc="Spikes at each cache expiry = stampede")
ts("App errors and shed requests per second", [("flash_app_errors_s", "errors"), ("flash_app_shed_s", "shed (fast 503)"),
                                               ("flash_app_hikari_timeouts_s", "pool timeouts")], 16, 8, unit="reqps")
y += 7

# ---------------------------------------------------------------------------------------------
row("Redis (USE)")
ts("Redis CPU (% of one core; container limit 10%)", [("flash_redis_cpu_pct", "redis")], 0, 6, unit="percent", line=10)
ts("Redis ops/s", [("flash_redis_ops", "ops/s")], 6, 6, unit="ops")
ts("Redis output bandwidth", [("flash_redis_net_out_mbs", "MB/s")], 12, 6, unit="MBs")
ts("Redis latency from a client (PING) + hot list length",
   [("flash_redis_ping_ms", "PING ms"), ("flash_redis_recent_len / 1000", "recent:1 entries (thousands)")], 18, 6)
y += 7

# ---------------------------------------------------------------------------------------------
row("Postgres (USE)")
ts("Connections (limit 57 for the app)", [("flash_postgres_conns", "connections"), ("flash_postgres_active", "active"),
                                          ("flash_postgres_idle_in_tx", "idle in transaction")], 0, 6, line=57)
ts("Waiting on locks + longest running statement",
   [("flash_postgres_lock_waits", "sessions waiting on a lock"), ("flash_postgres_longest_active_s", "longest statement (s)")], 6, 6)
ts("Queries and commits per second", [("flash_postgres_queries_s", "queries/s"), ("flash_postgres_commits_s", "commits/s")],
   12, 6, unit="ops")
ts("Rows scanned in orders per second (missing index)", [("flash_postgres_orders_rows_scanned_s", "rows/s")], 18, 6)
y += 7

# ---------------------------------------------------------------------------------------------
row("Kubernetes: pods, HPA, nodes")
ts("Shop pods", [("flash_k8s_pods_ready", "ready"), ("flash_k8s_pods_pending", "pending"), ("flash_k8s_hpa_desired", "HPA wants")],
   0, 8, desc="Pending = waiting for a node. Ready lags Running by the JVM start (~60 s at 250m)")
ts("Nodes", [("flash_k8s_app_nodes_ready", "app nodes Ready"), ("flash_k8s_asg_desired", "ASG desired")], 8, 8,
   desc="ASG desired goes up first; Ready follows 2-3 min later")
ts("HPA CPU (% of request) and restarts", [("flash_k8s_hpa_cpu_pct", "HPA CPU %"), ("flash_k8s_restarts", "container restarts")],
   16, 8)
y += 7

dashboard = {
    "uid": "flash-sale", "title": "Flash-sale lab", "tags": ["flash-sale"], "timezone": "browser",
    "schemaVersion": 39, "version": 1, "editable": True, "refresh": "5s",
    "time": {"from": "now-30m", "to": "now"},
    "panels": panels,
}
out = os.path.join(os.path.dirname(os.path.abspath(__file__)), "grafana", "dashboards", "flash-sale.json")
with open(out, "w") as f:
    json.dump(dashboard, f, indent=1)
print(f"wrote {out}: {len(panels)} panels")
