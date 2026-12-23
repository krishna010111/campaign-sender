#!/usr/bin/env python3
"""Build REPORT.md + charts from one run's results folder.

    python3 make_report.py flash-sale/results/<run-id>

Everything in the report is computed from the CSVs the runner collected; the explanations around
the numbers are fixed text (SCENARIOS below). Works on partial runs: sections whose data is missing
say so instead of failing.
"""
import csv
import json
import os
import statistics
import sys
from collections import defaultdict

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt  # noqa: E402

D = sys.argv[1] if len(sys.argv) > 1 else "."
CHARTS = os.path.join(D, "charts")
os.makedirs(CHARTS, exist_ok=True)

NAIVE_COLOR, FIXED_COLOR, BASE_COLOR = "#c0392b", "#1e8449", "#7f8c8d"


# ----------------------------------------------------------------------------------------------
# Loading
# ----------------------------------------------------------------------------------------------
def read_csv(name):
    path = os.path.join(D, name)
    if not os.path.exists(path):
        return []
    with open(path, newline="") as f:
        return list(csv.DictReader(f))


def num(v):
    try:
        return float(v)
    except (TypeError, ValueError):
        return None


def read_text(*parts):
    path = os.path.join(D, *parts)
    if not os.path.exists(path):
        return None
    with open(path, errors="replace") as f:
        return f.read()


META = json.loads(read_text("run.json") or "{}")
EVENTS = read_csv("events.csv")
K6 = read_csv("k6.csv")
K6E = read_csv("k6_errors.csv")
K6L = read_csv("k6_load.csv")
REDIS = read_csv("redis.csv")
PG = read_csv("postgres.csv")
APP = read_csv("app.csv")
K8S = read_csv("k8s.csv")
PODS = read_csv("pods.csv")

SHAPE = META.get("shape_s", {"pre": 30, "ramp": 20, "post": 40, "hold": {}})


def phase_window(phase):
    """(start, end) epoch seconds of a phase, from events.csv."""
    start = end = None
    for e in EVENTS:
        ev = e.get("event", "")
        if ev == f"phase-start {phase}":
            start = int(e["ts"])
        elif ev.startswith(f"phase-end {phase}") and (ev == f"phase-end {phase}" or ev[len(f"phase-end {phase}")] == " "):
            end = int(e["ts"])
    return start, end


def hold_window(phase):
    """The part of a spike phase where the load is at its peak."""
    start, end = phase_window(phase)
    if start is None:
        return None, None
    letter = phase.split("-")[0]
    hold = SHAPE.get("hold", {}).get(letter)
    if hold is None or phase == "baseline":
        return start, end
    s = start + SHAPE["pre"] + SHAPE["ramp"]
    return s, s + hold


def rows_in(rows, start, end, phase=None):
    if start is None:
        return []
    out = []
    for r in rows:
        t = num(r.get("ts"))
        if t is None or t < start or (end is not None and t > end):
            continue
        if phase and r.get("phase") not in (phase, None, ""):
            continue
        out.append(r)
    return out


def series(rows, col, start, name=None):
    xs, ys = [], []
    for r in rows:
        if name is not None and r.get("name") != name:
            continue
        v = num(r.get(col))
        t = num(r.get("ts"))
        if v is None or t is None:
            continue
        xs.append(t - start)
        ys.append(v)
    return xs, ys


def agg(rows, col, fn, name=None):
    vals = [num(r.get(col)) for r in rows if (name is None or r.get("name") == name)]
    vals = [v for v in vals if v is not None]
    if not vals:
        return None
    return fn(vals)


def avg(v):
    return statistics.fmean(v)


def k6_stats(phase, name="all"):
    """Totals over the hold window: requests, failures, latency percentiles (avg of 5 s buckets' p95, etc.)."""
    s, e = hold_window(phase)
    rows = [r for r in rows_in(K6, s, e) if r["phase"] == phase and r["name"] == name]
    if not rows:
        return None
    reqs = sum(int(r["reqs"]) for r in rows)
    fail = sum(int(r["fail"]) for r in rows)
    secs = max(5, (len(rows)) * 5)
    p95s = [num(r["p95"]) for r in rows if num(r["p95"]) is not None]
    p99s = [num(r["p99"]) for r in rows if num(r["p99"]) is not None]
    p50s = [num(r["p50"]) for r in rows if num(r["p50"]) is not None]
    return {
        "reqs": reqs, "fail": fail, "fail_pct": 100.0 * fail / reqs if reqs else 0, "ok_rps": (reqs - fail) / secs,
        "p50": statistics.median(p50s) if p50s else None,
        "p95": statistics.median(p95s) if p95s else None,
        "p95_worst": max(p95s) if p95s else None,
        "p99_worst": max(p99s) if p99s else None,
    }


def k6_errors(phase):
    counts = defaultdict(int)
    for r in K6E:
        if r["phase"] == phase:
            counts[(r["name"], r["reason"])] += int(r["count"])
    return sorted(counts.items(), key=lambda kv: -kv[1])


def k6_load(phase):
    s, e = hold_window(phase)
    rows = [r for r in rows_in(K6L, s, e) if r["phase"] == phase]
    it = sum(int(r["iterations"]) for r in rows)
    at = sum(int(r["attempts"]) for r in rows)
    dropped = sum(int(r["dropped"]) for r in rows)
    vus = max([int(r["vus"]) for r in rows] or [0])
    return {"iterations": it, "attempts": at, "dropped": dropped, "vus": vus, "amplification": at / it if it else None}


def fmt(v, unit="", digits=0):
    if v is None:
        return "–"
    if isinstance(v, float):
        v = round(v, digits)
        if digits == 0:
            v = int(v)
    return f"{v:,}{unit}" if isinstance(v, int) else f"{v}{unit}"


def phase_event_times(phase, contains):
    s, _ = phase_window(phase)
    return [int(e["ts"]) - s for e in EVENTS if e.get("phase") == phase and contains in e.get("event", "") and s]


# ----------------------------------------------------------------------------------------------
# Charts
# ----------------------------------------------------------------------------------------------
def chart(fname, title, panels, phases):
    """panels: list of (title, [(rows, col, name_filter, label_suffix, scale)], ylabel).
    phases: list of (phase, color, label). X axis = seconds since the phase started."""
    present = [(p, c, lbl) for p, c, lbl in phases if phase_window(p)[0] is not None]
    if not present:
        return None
    fig, axes = plt.subplots(len(panels), 1, figsize=(10, 2.6 * len(panels)), sharex=True)
    if len(panels) == 1:
        axes = [axes]
    for ax, (ptitle, lines, ylabel) in zip(axes, panels):
        for phase, color, plabel in present:
            s, e = phase_window(phase)
            for i, (rows, col, name, suffix, scale) in enumerate(lines):
                rws = [r for r in rows_in(rows, s, e) if r.get("phase") in (phase, "gap")]
                xs, ys = series(rws, col, s, name)
                if not xs:
                    continue
                ys = [y * scale for y in ys]
                ax.plot(xs, ys, color=color, linestyle=["-", "--", ":"][i % 3], linewidth=1.6,
                        label=f"{plabel}{suffix}")
        hs, hl = s, None
        letter = present[0][0].split("-")[0]
        hold = SHAPE.get("hold", {}).get(letter)
        if hold:
            ax.axvspan(SHAPE["pre"] + SHAPE["ramp"], SHAPE["pre"] + SHAPE["ramp"] + hold, color="#f4d03f", alpha=0.12)
        for phase, color, _ in present:
            for t in phase_event_times(phase, "brownout-start"):
                ax.axvline(t, color=color, alpha=0.5, linewidth=1)
            for t in phase_event_times(phase, "brownout-end"):
                ax.axvline(t, color=color, alpha=0.5, linewidth=1, linestyle="--")
        ax.set_title(ptitle, fontsize=10, loc="left")
        ax.set_ylabel(ylabel, fontsize=9)
        ax.grid(alpha=0.25)
        ax.spines[["top", "right"]].set_visible(False)
        handles, labels = ax.get_legend_handles_labels()
        if handles:
            ax.legend(fontsize=8, loc="upper right", frameon=False)
    axes[-1].set_xlabel("seconds since the phase started (yellow band = peak load)")
    fig.suptitle(title, fontsize=12, x=0.01, ha="left")
    fig.tight_layout()
    path = os.path.join(CHARTS, fname)
    fig.savefig(path, dpi=110)
    plt.close(fig)
    return f"charts/{fname}"


def pair(x):
    return [(f"{x}-naive", NAIVE_COLOR, "naive"), (f"{x}-fixed", FIXED_COLOR, "fixed")]


# ----------------------------------------------------------------------------------------------
# Scenario texts (fixed) + measured symptoms (computed)
# ----------------------------------------------------------------------------------------------
SCENARIOS = {
    "A": {
        "title": "A. Hot key + cache stampede (Redis)",
        "what": "85% of the spike opens the same product page. Every request reads the same Redis keys, "
                "and the cached page expires every 30 s.",
        "naive": "Every request does `GET product:1`, `LRANGE recent:1 0 -1` (the whole, growing list of recent buyers: "
                 "a big key that is also hot) and `INCR views:1`. When `product:1` expires, every request that misses "
                 "rebuilds it from Postgres at the same moment (stampede). Fixed 30 s TTL, no jitter.",
        "fix": "A 1-second copy of the page inside each pod (Caffeine), so Redis sees ~1 read per pod per second instead of "
               "one per request; `LRANGE 0 9` + `LTRIM` (bounded list); views counted in memory and flushed with one "
               "`INCRBY` per second; single-flight rebuilds; stale-while-revalidate; ±20% TTL jitter.",
        "look": [
            "Redis: `redis-cli --hotkeys` (needs an LFU eviction policy), `redis-cli --bigkeys`, `SLOWLOG GET 10`, "
            "`INFO commandstats` (which command eats the CPU), `--latency` from a client.",
            "Who saturates first? Redis CPU near its limit while app pods are fine = Redis is the bottleneck; app CPU at 100% "
            "while Redis idles = the clients pay for the big key (decoding thousands of elements per request). Watch "
            "`instantaneous_ops_per_sec` and `instantaneous_output_kbps`: a big key shows up as bandwidth, not ops.",
            "Stampede: a sawtooth in Postgres queries/s and in p99 latency, one tooth per TTL; `pg_stat_statements` shows the "
            "rebuild queries (rating histogram) with a huge call count.",
        ],
        "real": "In Redis Cluster a hot key lives on ONE shard, so adding shards doesn't help: that shard's CPU or network "
                "saturates while the others idle. The same fixes apply, plus key splitting (`views:1:{0..15}`) for hot "
                "counters and client-side caching (RESP3 tracking) for hot reads.",
    },
    "B": {
        "title": "B. Connection-pool exhaustion + scaling lag (EKS + Postgres)",
        "what": "A broad traffic spike arrives while the shop runs 1 pod on 1 node. The HPA must add pods, "
                "the new pods need new nodes, and every pod opens its own database pool.",
        "naive": "HPA at 80% CPU, starting from 1 pod; no spare nodes (the node scaler adds them only once pods are Pending); "
                 "Hikari pool 30 per pod with a 30 s wait for a connection. Postgres allows 60 connections "
                 "(57 for the app), so the third pod can't get any.",
        "fix": "Capacity warmed BEFORE the spike (3 nodes, 2 pods), HPA at 50%; pool 8 per pod "
               "(3 × 8 = 24, well under 57) and a 1 s connection wait so requests fail fast instead of tying up threads.",
        "look": [
            "`kubectl get hpa -w` (TARGETS, REPLICAS), `kubectl get pods -w` (Pending → ContainerCreating → Running → Ready), "
            "`kubectl describe pod` (FailedScheduling), node join time in `kubectl get nodes -w`.",
            "Time to capacity = HPA reaction (15–30 s) + node boot and join (2–3 min) + image pull + JVM start (~60 s at 250m).",
            "Postgres: `SELECT count(*), state FROM pg_stat_activity GROUP BY 2` vs `SHOW max_connections`; app logs "
            "`FATAL: sorry, too many clients already` and Hikari `Connection is not available, request timed out`.",
            "Hikari metrics: `hikaricp_connections_pending` > 0 means requests are queueing for a connection.",
        ],
        "real": "Total connections = pods × pool size, and the HPA multiplies it. Size pools from the database's limit down "
                "(max_connections − reserve) / max pods, or put PgBouncer / RDS Proxy in front. Keep warm capacity "
                "(minReplicas, overprovisioning pods, Karpenter) for spikes you can predict, like a flash sale.",
    },
    "C": {
        "title": "C. Row-lock contention (Postgres)",
        "what": "Everyone buys the same product: every checkout updates the same row in `products`.",
        "naive": "`SELECT … FOR UPDATE`, then the payment call (~40 ms) INSIDE the transaction, then `UPDATE`. "
                 "The row stays locked for the whole payment, so buyers go through one at a time: ~25/s at most, "
                 "whatever the number of pods.",
        "fix": "Pay first, holding nothing; then one short transaction with "
               "`UPDATE products SET stock = stock - 1 WHERE id = ? AND stock >= 1 RETURNING …`. "
               "The lock lives ~1 ms instead of ~40, and the `stock >= 1` condition keeps stock from going negative.",
        "look": [
            "`SELECT wait_event_type, wait_event, count(*) FROM pg_stat_activity GROUP BY 1,2`: many sessions in "
            "`Lock / transactionid` or `tuple`.",
            "`SELECT pid, pg_blocking_pids(pid), now()-query_start, query FROM pg_stat_activity WHERE cardinality(pg_blocking_pids(pid)) > 0` "
            "shows who waits for whom; `log_lock_waits=on` writes waits longer than `deadlock_timeout` to the log.",
            "Throughput stays flat while CPU stays low everywhere: the classic sign of contention rather than capacity.",
        ],
        "real": "Never hold a lock across a network call. For extreme hot rows: pre-split inventory into N rows "
                "(sum them), reserve stock in Redis (`DECR`) and write orders asynchronously, or queue purchases per product.",
    },
    "D": {
        "title": "D. Retry storm after a dependency brownout",
        "what": "Normal traffic (browsing + buying). In the middle of the phase the payment provider becomes slow (2.5 s, "
                "longer than the 2 s client timeout) for 60 s, then recovers.",
        "naive": "Clients retry immediately, up to 3 times. The server waits on the provider forever, holding a "
                 "Tomcat thread per request, and accepts everything (no load shedding).",
        "fix": "Server: 800 ms timeout to the provider, a bulkhead (max 40 concurrent payment calls per pod), load "
               "shedding above 150 in-flight requests (fast 503 + Retry-After). Clients: exponential backoff with full jitter, "
               "at most 2 retries, and a retry budget (retries ≤ ~10% of requests).",
        "look": [
            "Compare requests SENT (attempts) with requests USERS made (iterations): the ratio is the retry amplification.",
            "Watch what happens AFTER the brownout ends: a healthy system recovers in seconds; a metastable one stays down "
            "because retries keep it overloaded.",
            "Tomcat busy threads at the maximum (200 per pod) and product pages failing even though only checkout depends on the "
            "provider: one slow dependency took the whole service down.",
        ],
        "real": "Budgets (retry tokens), backoff with jitter, timeouts shorter than the caller's, bulkheads per dependency, "
                "circuit breakers and load shedding are what keep a partial outage partial.",
    },
    "E": {
        "title": "E. Missing index + N+1 queries (Postgres)",
        "what": "After the sale, everyone opens \"my orders\". The orders table has 400k+ rows.",
        "naive": "No index on `orders.customer_id`, so each request reads the whole table (sequential scan); then one query "
                 "per order for its items and one per item for the product name (N+1: ~60 queries per page).",
        "fix": "`CREATE INDEX CONCURRENTLY orders_customer_idx ON orders (customer_id, created_at DESC)` (built while the shop "
               "keeps running) and one query with JOINs.",
        "look": [
            "`EXPLAIN (ANALYZE, BUFFERS)` of the query: `Seq Scan … Rows Removed by Filter: 400000` vs `Index Scan`.",
            "`pg_stat_user_tables`: `seq_tup_read` climbing by millions of rows per second on `orders`.",
            "`pg_stat_statements`: the per-item query with a call count 30–60× the page count (that's the N+1).",
        ],
        "real": "Fine at 1k rows, a meltdown at 1M: missing indexes are invisible until the data or the traffic grows. "
                "Make `pg_stat_statements` (and the slow query log) part of every review; watch out for ORMs that lazy-load.",
    },
}


def symptoms_common(x, lines):
    n, f = k6_stats(f"{x}-naive"), k6_stats(f"{x}-fixed")
    b = k6_stats("baseline")
    if n and f:
        lines.append(
            f"- **Latency (p95, median of 5 s windows at peak):** {fmt(n['p95'], ' ms')} naive vs {fmt(f['p95'], ' ms')} fixed"
            + (f" (baseline: {fmt(b['p95'], ' ms')})" if b else "")
            + f". Worst 5 s window: p99 {fmt(n['p99_worst'], ' ms')} naive vs {fmt(f['p99_worst'], ' ms')} fixed.")
        lines.append(f"- **Failed requests at peak:** {fmt(n['fail_pct'], '%', 1)} naive vs {fmt(f['fail_pct'], '%', 1)} fixed; "
                     f"successful throughput {fmt(n['ok_rps'], '/s')} vs {fmt(f['ok_rps'], '/s')}.")
        ln = k6_load(f"{x}-naive")
        if ln["dropped"]:
            lines.append(f"- **Load generator ran out of virtual users** in the naive half: {ln['dropped']:,} requests were never "
                         f"sent (up to {ln['vus']} users waiting at once). That alone means responses were too slow.")
    for half in ("naive", "fixed"):
        errs = k6_errors(f"{x}-{half}")
        if errs:
            top = ", ".join(f"`{reason}` on {name} ×{c:,}" for (name, reason), c in errs[:4])
            lines.append(f"- **Errors ({half}):** {top}.")


def peak(rows, col, phase):
    s, e = hold_window(phase)
    return agg([r for r in rows_in(rows, s, e)], col, max)


def mean_at_peak(rows, col, phase):
    s, e = hold_window(phase)
    return agg([r for r in rows_in(rows, s, e)], col, avg)


def symptoms_A(lines):
    n, f = "A-naive", "A-fixed"
    lines.append(f"- **App pods' CPU** (100% = their 250m limit): average at peak {fmt(mean_at_peak(APP, 'cpu_avg_pct', n), '%')} naive vs "
                 f"{fmt(mean_at_peak(APP, 'cpu_avg_pct', f), '%')} fixed; busy Tomcat threads peak {fmt(peak(APP, 'threads_busy', n))} vs "
                 f"{fmt(peak(APP, 'threads_busy', f))}; pods that stopped answering the metrics scrape: {fmt(peak(APP, 'scrape_fail', n))} vs "
                 f"{fmt(peak(APP, 'scrape_fail', f))}. A big key costs the *clients* too: every request decodes the whole list.")
    lines.append(f"- **Redis CPU** (limit: {META.get('redis_cpus', '?')} of a core = {float(META.get('redis_cpus', 1)) * 100:.0f}%): "
                 f"peak {fmt(peak(REDIS, 'cpu_pct', n), '%')} naive vs {fmt(peak(REDIS, 'cpu_pct', f), '%')} fixed; "
                 f"average at peak load {fmt(mean_at_peak(REDIS, 'cpu_pct', n), '%')} vs {fmt(mean_at_peak(REDIS, 'cpu_pct', f), '%')}.")
    lines.append(f"- **Redis traffic:** {fmt(mean_at_peak(REDIS, 'ops', n), ' ops/s')} and {fmt(mean_at_peak(REDIS, 'net_out_mbs', n), ' MB/s', 1)} out "
                 f"(naive) vs {fmt(mean_at_peak(REDIS, 'ops', f), ' ops/s')} and {fmt(mean_at_peak(REDIS, 'net_out_mbs', f), ' MB/s', 1)} (fixed).")
    lines.append(f"- **Redis latency seen by a client (PING):** worst {fmt(peak(REDIS, 'ping_ms', n), ' ms', 1)} naive vs "
                 f"{fmt(peak(REDIS, 'ping_ms', f), ' ms', 1)} fixed: when Redis is busy, *every* key gets slow, not just the hot one.")
    rl_n = [num(r["recent_len"]) for r in rows_in(REDIS, *phase_window(n)) if num(r.get("recent_len"))]
    if rl_n:
        lines.append(f"- **The big key grew during the sale:** `recent:1` went from {int(rl_n[0]):,} to {int(max(rl_n)):,} entries "
                     f"(every purchase adds one, nothing trims it), so `LRANGE 0 -1` got slower as the sale went on.")
    slow_n = sum(1 for r in read_csv("redis_slowlog.csv") if r["phase"] == n)
    slow_f = sum(1 for r in read_csv("redis_slowlog.csv") if r["phase"] == f)
    lines.append(f"- **Redis SLOWLOG (commands over 1 ms):** {slow_n:,} naive vs {slow_f:,} fixed.")
    lines.append(f"- **Rebuilds of the flash product's page from Postgres (stampede):** peak {fmt(peak(APP, 'rebuilds_hot_s', n), '/s', 1)} naive vs "
                 f"{fmt(peak(APP, 'rebuilds_hot_s', f), '/s', 1)} fixed (each one aggregates 150k reviews; with single-flight + "
                 f"stale-while-revalidate it should be ~1 per TTL across all pods); Postgres queries peaked at {fmt(peak(PG, 'queries_s', n), '/s')} vs "
                 f"{fmt(peak(PG, 'queries_s', f), '/s')}; requests waiting for a DB connection peaked at "
                 f"{fmt(peak(APP, 'hikari_pending', n))} vs {fmt(peak(APP, 'hikari_pending', f))}.")


def first_time(rows, phase, cond):
    s, e = phase_window(phase)
    for r in rows_in(rows, s, e):
        try:
            if cond(r):
                return int(r["ts"]) - s
        except (TypeError, ValueError):
            continue
    return None


def symptoms_B(lines):
    for half in ("naive", "fixed"):
        p = f"B-{half}"
        s, e = phase_window(p)
        if s is None:
            continue
        spike_at = SHAPE["pre"]
        t_desired = first_time(K8S, p, lambda r: num(r["hpa_desired"]) and num(r["hpa_desired"]) > num(r["hpa_min"] or 1))
        t_ready2 = first_time(K8S, p, lambda r: (num(r["pods_ready"]) or 0) >= 2)
        t_ready3 = first_time(K8S, p, lambda r: (num(r["pods_ready"]) or 0) >= 3)
        pend = peak(K8S, "pods_pending", p)
        nodes_max = agg(rows_in(K8S, s, e), "app_nodes_ready", max)
        txt = f"- **{half}:** spike starts at {spike_at}s. "
        if t_desired is not None:
            txt += f"HPA asked for more pods at {t_desired}s; "
        txt += f"2 pods ready at {fmt(t_ready2, 's')}, 3 pods ready at {fmt(t_ready3, 's')}; up to {fmt(pend)} pods Pending; " \
               f"app nodes up to {fmt(nodes_max)}."
        lines.append(txt)
    n, f = "B-naive", "B-fixed"
    lines.append(f"- **Postgres connections:** peak {fmt(peak(PG, 'conns', n))} naive vs {fmt(peak(PG, 'conns', f))} fixed "
                 f"(max_connections {PG[0]['max_conns'] if PG else '60'}).")
    lines.append(f"- **Requests queueing for a DB connection (Hikari pending):** peak {fmt(peak(APP, 'hikari_pending', n))} naive vs "
                 f"{fmt(peak(APP, 'hikari_pending', f))} fixed; Tomcat busy threads peak {fmt(peak(APP, 'threads_busy', n))} vs "
                 f"{fmt(peak(APP, 'threads_busy', f))}.")
    starving = defaultdict(int)
    s, e = phase_window(n)
    for r in rows_in(PODS, s, e):
        if (num(r.get("hikari_total")) == 0 or num(r.get("hikari_pending")) and num(r.get("hikari_pending")) > 0):
            starving[r["pod"]] += 1
    if starving:
        lines.append("- **Pods starved of connections (naive):** " + ", ".join(f"`{p}` in {c} samples" for p, c in starving.items()) + ".")


def symptoms_C(lines):
    n, f = "C-naive", "C-fixed"
    lines.append(f"- **Sessions waiting on a lock:** peak {fmt(peak(PG, 'lock_waits', n))} naive vs {fmt(peak(PG, 'lock_waits', f))} fixed; "
                 f"longest running statement {fmt(peak(PG, 'longest_active_s', n), ' s', 1)} vs {fmt(peak(PG, 'longest_active_s', f), ' s', 1)}.")
    cn, cf = k6_stats(n, "checkout"), k6_stats(f, "checkout")
    if cn and cf:
        lines.append(f"- **Checkouts that succeeded:** {fmt(cn['ok_rps'], '/s', 1)} naive vs {fmt(cf['ok_rps'], '/s', 1)} fixed "
                     f"(offered: {META.get('rates', {}).get('C', '?')}/s). The naive ceiling is ~1 / payment time ≈ 25/s.")
    lines.append(f"- **Database commits/s at peak:** {fmt(mean_at_peak(PG, 'commits_s', n))} naive vs {fmt(mean_at_peak(PG, 'commits_s', f))} fixed; "
                 f"Hikari pending peak {fmt(peak(APP, 'hikari_pending', n))} vs {fmt(peak(APP, 'hikari_pending', f))}; "
                 f"app CPU avg {fmt(mean_at_peak(APP, 'cpu_avg_pct', n), '%')} vs {fmt(mean_at_peak(APP, 'cpu_avg_pct', f), '%')} "
                 f"(low CPU + low throughput = waiting, not working).")


def window_stats(phase, t0, t1, name="all"):
    s, _ = phase_window(phase)
    if s is None:
        return None
    rows = [r for r in rows_in(K6, s + t0, s + t1) if r["phase"] == phase and r["name"] == name]
    reqs = sum(int(r["reqs"]) for r in rows)
    fail = sum(int(r["fail"]) for r in rows)
    return {"reqs": reqs, "fail_pct": 100.0 * fail / reqs if reqs else None}


def recovery_after(phase):
    """Seconds from brownout-end until the first 5 s window with < 5% failures."""
    ends = phase_event_times(phase, "brownout-end")
    if not ends:
        return None
    s, e = phase_window(phase)
    t_end = ends[0]
    for r in rows_in(K6, s + t_end, e):
        if r["phase"] == phase and r["name"] == "all" and int(r["reqs"]) > 0 and int(r["fail"]) / int(r["reqs"]) < 0.05:
            return int(r["ts"]) - s - t_end
    return "never (within the phase)"


def symptoms_D(lines):
    for half in ("naive", "fixed"):
        p = f"D-{half}"
        if phase_window(p)[0] is None:
            continue
        ld = k6_load(p)
        st, en = (phase_event_times(p, "brownout-start") or [None])[0], (phase_event_times(p, "brownout-end") or [None])[0]
        during = window_stats(p, st, en) if st is not None and en is not None else None
        during_pp = window_stats(p, st, en, "product") if st is not None and en is not None else None
        rec = recovery_after(p)
        txt = f"- **{half}:** retry amplification {fmt(ld['amplification'], '×', 2)} (requests sent per user action); "
        if during:
            txt += f"during the brownout {fmt(during['fail_pct'], '%', 1)} of all requests failed"
            if during_pp and during_pp["fail_pct"] is not None:
                txt += f" (product pages, which don't need the payment provider: {fmt(during_pp['fail_pct'], '%', 1)})"
            txt += "; "
        txt += f"recovered {fmt(rec, ' s') if isinstance(rec, int) else rec} after the provider recovered."
        lines.append(txt)
    n, f = "D-naive", "D-fixed"
    lines.append(f"- **Tomcat busy threads:** peak {fmt(peak(APP, 'threads_busy', n))} naive vs {fmt(peak(APP, 'threads_busy', f))} fixed "
                 f"(max 200 per pod); requests shed with a fast 503: peak {fmt(peak(APP, 'shed_s', f), '/s')} (fixed).")


def symptoms_E(lines):
    n, f = "E-naive", "E-fixed"
    lines.append(f"- **Rows scanned in `orders` per second:** {fmt(mean_at_peak(PG, 'orders_rows_scanned_s', n))} naive vs "
                 f"{fmt(mean_at_peak(PG, 'orders_rows_scanned_s', f))} fixed (index scans/s: {fmt(mean_at_peak(PG, 'orders_idx_scans_s', f))}).")
    lines.append(f"- **Queries per second:** {fmt(mean_at_peak(PG, 'queries_s', n))} naive vs {fmt(mean_at_peak(PG, 'queries_s', f))} fixed "
                 f"for the same page views (the N+1 multiplier).")
    lines.append(f"- **Requests waiting for a DB connection:** peak {fmt(peak(APP, 'hikari_pending', n))} naive vs "
                 f"{fmt(peak(APP, 'hikari_pending', f))} fixed.")
    for half in ("naive", "fixed"):
        ex = read_text("snapshots", f"E-{half}", "explain_orders.txt")
        if ex:
            plan = [ln.strip() for ln in ex.splitlines() if any(k in ln for k in ("Scan", "Rows Removed", "Execution Time"))][:4]
            if plan:
                lines.append(f"- **Plan ({half}):** " + " · ".join(f"`{p}`" for p in plan))


SYMPTOMS = {"A": symptoms_A, "B": symptoms_B, "C": symptoms_C, "D": symptoms_D, "E": symptoms_E}


def charts_for(x):
    k6 = (K6, "p95", "all", "", 1)
    if x == "A":
        panels = [
            ("Latency p95, all requests (ms)", [k6], "ms"),
            ("CPU %: app pods average (solid), Redis (dashed; 100 = one full core)", [(APP, "cpu_avg_pct", None, " app", 1), (REDIS, "cpu_pct", None, " redis", 1)], "%"),
            ("Redis output bandwidth (MB/s) and PING (ms, dashed)", [(REDIS, "net_out_mbs", None, " MB/s", 1), (REDIS, "ping_ms", None, " ping ms", 1)], ""),
            ("Flash product page rebuilt from Postgres, per second (stampede = spikes at each expiry)", [(APP, "rebuilds_hot_s", None, "", 1)], "/s"),
        ]
    elif x == "B":
        panels = [
            ("Latency p95 (ms) and failed requests per 5 s (dashed)", [k6, (K6, "fail", "all", " failed/5s", 1)], ""),
            ("Shop pods: ready (solid), pending (dashed)", [(K8S, "pods_ready", None, " ready", 1), (K8S, "pods_pending", None, " pending", 1)], "pods"),
            ("App nodes ready (solid), HPA desired replicas (dashed)", [(K8S, "app_nodes_ready", None, " nodes", 1), (K8S, "hpa_desired", None, " desired", 1)], ""),
            ("Postgres connections (solid), requests waiting for a connection (dashed)", [(PG, "conns", None, " pg conns", 1), (APP, "hikari_pending", None, " hikari pending", 1)], ""),
        ]
    elif x == "C":
        panels = [
            ("Checkout latency p95 (ms)", [(K6, "p95", "checkout", "", 1)], "ms"),
            ("Successful checkouts per 5 s", [(K6, "ok", "checkout", "", 1)], "per 5 s"),
            ("Postgres sessions waiting on a lock", [(PG, "lock_waits", None, "", 1)], "sessions"),
            ("Requests waiting for a DB connection", [(APP, "hikari_pending", None, "", 1)], ""),
        ]
    elif x == "D":
        panels = [
            ("Failed requests per 5 s: all (solid), product pages (dashed). Vertical lines: brownout start/end", [(K6, "fail", "all", " all", 1), (K6, "fail", "product", " product", 1)], "per 5 s"),
            ("Requests sent (solid) vs user actions (dashed) per 5 s", [(K6L, "attempts", None, " sent", 1), (K6L, "iterations", None, " actions", 1)], "per 5 s"),
            ("Tomcat busy threads (all pods)", [(APP, "threads_busy", None, "", 1)], "threads"),
            ("Latency p95 (ms)", [k6], "ms"),
        ]
    else:
        panels = [
            ("Orders page latency p95 (ms)", [(K6, "p95", "orders", "", 1)], "ms"),
            ("Rows scanned in orders per second", [(PG, "orders_rows_scanned_s", None, "", 1)], "rows/s"),
            ("Postgres queries per second", [(PG, "queries_s", None, "", 1)], "/s"),
            ("Requests waiting for a DB connection", [(APP, "hikari_pending", None, "", 1)], ""),
        ]
    return chart(f"{x}.png", SCENARIOS[x]["title"], panels, pair(x))



# ----------------------------------------------------------------------------------------------
# Capacity curve, SLO, leading signals, write-ups
# ----------------------------------------------------------------------------------------------
SLO_P95_MS = META.get("slo", {}).get("p95_ms", 300)
SLO_SUCCESS = META.get("slo", {}).get("success_pct", 99.5)


def capacity_steps():
    """One row per load step: offered rate, achieved, latency, and what the app/DB looked like."""
    c = META.get("capacity")
    s, e = phase_window("capacity")
    if not c or s is None:
        return []
    out = []
    for i in range(int(c["steps"])):
        t0 = s + i * c["step_s"] + 15          # skip the climb and let it settle
        t1 = s + (i + 1) * c["step_s"]
        rows = [r for r in rows_in(K6, t0, t1) if r["phase"] == "capacity" and r["name"] == "all"]
        if not rows:
            continue
        secs = max(5, len(rows) * 5)
        reqs = sum(int(r["reqs"]) for r in rows)
        fail = sum(int(r["fail"]) for r in rows)
        med = lambda col: statistics.median([num(r[col]) for r in rows if num(r[col]) is not None] or [0])  # noqa: E731
        app = rows_in(APP, t0, t1)
        out.append({
            "offered": c["start"] + i * c["step"], "ok_rps": (reqs - fail) / secs, "fail_pct": 100.0 * fail / reqs if reqs else 0,
            "p50": med("p50"), "p95": med("p95"), "p99": med("p99"),
            "cpu": agg(app, "cpu_avg_pct", avg), "inflight": agg(app, "inflight", avg),
            "pending": agg(app, "hikari_pending", max),
            "redis_cpu": agg(rows_in(REDIS, t0, t1), "cpu_pct", avg), "pg_active": agg(rows_in(PG, t0, t1), "active", avg),
        })
    return out


def capacity_section(md):
    steps = capacity_steps()
    if not steps:
        return
    md.append("## Capacity curve: where does it bend?\n")
    md.append("Everything fixed, 3 pods, the normal traffic mix; the request rate went up one step every "
              f"{META['capacity']['step_s']} s. This is the system's *knee*: below it, more load costs almost no latency; "
              "past it, queues form and latency climbs steeply (queueing theory: wait time grows like 1 / (1 − utilization)).\n")
    knee = next((st for st in steps if st["p95"] > SLO_P95_MS or st["fail_pct"] > 1 or st["ok_rps"] < 0.9 * st["offered"]), None)
    if knee:
        prev = steps[max(0, steps.index(knee) - 1)]
        md.append(f"**Knee:** the SLO (p95 < {SLO_P95_MS} ms, < 1% errors) held up to ~{prev['offered']} req/s and broke at "
                  f"{knee['offered']} req/s (p95 {fmt(knee['p95'], ' ms')}, {fmt(knee['fail_pct'], '% failed', 1)}, app CPU "
                  f"{fmt(knee['cpu'], '%')}). Usable capacity ≈ **{prev['offered']} req/s** for 3 × 250m pods: about "
                  f"{prev['offered'] // 3} req/s per pod.\n")
    else:
        md.append(f"**No knee within the tested range:** the SLO held up to {steps[-1]['offered']} req/s.\n")
    fig, ax = plt.subplots(1, 2, figsize=(11, 3.6))
    xs = [st["ok_rps"] for st in steps]
    ax[0].plot(xs, [st["p50"] for st in steps], "o-", label="p50", color=FIXED_COLOR)
    ax[0].plot(xs, [st["p95"] for st in steps], "o-", label="p95", color="#d68910")
    ax[0].plot(xs, [st["p99"] for st in steps], "o-", label="p99", color=NAIVE_COLOR)
    ax[0].axhline(SLO_P95_MS, color="grey", linestyle="--", linewidth=1, label=f"SLO {SLO_P95_MS} ms")
    ax[0].set_xlabel("successful requests/s"); ax[0].set_ylabel("ms"); ax[0].set_title("Latency vs throughput", loc="left", fontsize=10)
    ax[0].legend(fontsize=8, frameon=False); ax[0].grid(alpha=0.25)
    offered = [st["offered"] for st in steps]
    ax[1].plot(offered, [st["cpu"] or 0 for st in steps], "o-", label="app CPU % (of limit)", color="#2e86c1")
    ax[1].plot(offered, [st["redis_cpu"] or 0 for st in steps], "o-", label="Redis CPU % (of a core)", color="#8e44ad")
    ax[1].plot(offered, [100 * st["ok_rps"] / st["offered"] for st in steps], "o--", label="achieved / offered %", color="grey")
    ax[1].set_xlabel("offered requests/s"); ax[1].set_title("Who saturates first?", loc="left", fontsize=10)
    ax[1].legend(fontsize=8, frameon=False); ax[1].grid(alpha=0.25)
    for a in ax:
        a.spines[["top", "right"]].set_visible(False)
    fig.tight_layout()
    fig.savefig(os.path.join(CHARTS, "capacity.png"), dpi=110)
    plt.close(fig)
    md.append("![capacity curve](charts/capacity.png)\n")
    md.append("| Offered req/s | Achieved | p50 ms | p95 ms | p99 ms | Failed | App CPU | In flight (measured) | λ×W (Little's law) | Pool waiting | Redis CPU | PG active |")
    md.append("|---|---|---|---|---|---|---|---|---|---|---|---|")
    for st in steps:
        little = st["ok_rps"] * st["p50"] / 1000.0
        md.append(f"| {st['offered']} | {fmt(st['ok_rps'])} | {fmt(st['p50'])} | {fmt(st['p95'])} | {fmt(st['p99'])} | "
                  f"{fmt(st['fail_pct'], '%', 1)} | {fmt(st['cpu'], '%')} | {fmt(st['inflight'], '', 1)} | {little:.1f} | "
                  f"{fmt(st['pending'])} | {fmt(st['redis_cpu'], '%', 1)} | {fmt(st['pg_active'], '', 1)} |")
    md.append("\n**Little's law** (L = λ × W): requests in flight = throughput × time each one spends inside. Compare the two "
              "columns: they should roughly agree (λ×W uses the median latency, so it runs a little low). It is how you size "
              "thread pools and connection pools: 200 req/s × 50 ms = 10 busy connections; at 500 ms, 100.\n")


def slo_table(md):
    rows = []
    for ph in ["baseline", "capacity"] + [f"{x}-{h}" for x in "ABCDE" for h in ("naive", "fixed")]:
        st = k6_stats(ph)
        if not st:
            continue
        ok = st["p95"] is not None and st["p95"] <= SLO_P95_MS and 100 - st["fail_pct"] >= SLO_SUCCESS
        rows.append(f"| {ph} | {fmt(st['p95'], ' ms')} | {fmt(100 - st['fail_pct'], '%', 2)} | {'✅ met' if ok else '❌ missed'} |")
    if rows:
        md.append(f"## SLO check (p95 < {SLO_P95_MS} ms and ≥ {SLO_SUCCESS}% success, at peak load)\n")
        md.append("| Phase | p95 | Success | SLO |\n|---|---|---|---|")
        md.extend(rows)
        md.append("")


# Signals and the level at which each counts as "moving". Ordered by how a request flows.
SIGNALS = [
    ("k6 p95 > 300 ms (users feel it)", K6, "p95", lambda v: v > 300, "all"),
    ("k6 errors > 1% (users see errors)", K6, None, None, "all"),
    ("app CPU > 90% of limit", APP, "cpu_avg_pct", lambda v: v > 90, None),
    ("Tomcat busy threads > 150", APP, "threads_busy", lambda v: v > 150, None),
    ("requests waiting for a DB connection", APP, "hikari_pending", lambda v: v > 0, None),
    ("Redis CPU > 80% of its limit", REDIS, "cpu_pct", lambda v: v > 8, None),
    ("Redis PING > 5 ms", REDIS, "ping_ms", lambda v: v > 5, None),
    ("Postgres sessions waiting on locks", PG, "lock_waits", lambda v: v > 0, None),
    ("Postgres connections > 50", PG, "conns", lambda v: v > 50, None),
    ("Postgres scanning > 1M rows/s", PG, "orders_rows_scanned_s", lambda v: v > 1e6, None),
    ("shop pods Pending", K8S, "pods_pending", lambda v: v > 0, None),
]


def signal_order(phase):
    """Seconds after the spike starts at which each signal first moved (None = never)."""
    s, e = phase_window(phase)
    if s is None:
        return []
    spike = s + SHAPE.get("pre", 30)
    found = []
    for label, rows, col, cond, name in SIGNALS:
        t_hit = None
        for r in rows_in(rows, spike, e):
            if name and r.get("name") != name:
                continue
            if r.get("phase") not in (phase,):
                continue
            if col is None:
                reqs, fl = num(r.get("reqs")), num(r.get("fail"))
                hit = reqs and fl is not None and fl / reqs > 0.01
            else:
                v = num(r.get(col))
                hit = v is not None and cond(v)
            if hit:
                t_hit = int(r["ts"]) - spike
                break
        found.append((t_hit, label))
    return sorted([f for f in found if f[0] is not None]) + [f for f in found if f[0] is None]


def signals_block(x, md):
    order = signal_order(f"{x}-naive")
    moved = [(t, l) for t, l in order if t is not None]
    if not moved:
        return
    md.append("**Which signal moved first (naive half, seconds after the spike began):**\n")
    user_t = next((t for t, l in moved if l.startswith("k6")), None)
    for t, l in moved:
        lead = ""
        if user_t is not None and not l.startswith("k6") and t < user_t:
            lead = f" — **{user_t - t} s before users noticed**"
        md.append(f"- +{t} s: {l}{lead}")
    quiet = [l for t, l in order if t is None]
    if quiet:
        md.append(f"- never moved: {', '.join(quiet)}")
    md.append("\nSignals that move *before* the users' latency does are the ones to alert on: they give you time to act.\n")


def writeup_block(x, md):
    sc = SCENARIOS[x]
    order = [(t, l) for t, l in signal_order(f"{x}-naive") if t is not None]
    first = next(((t, l) for t, l in order if not l.startswith("k6")), order[0] if order else None)
    n = k6_stats(f"{x}-naive")
    md.append("**Write-up (fill in your prediction, compare with what happened):**\n")
    md.append("| | |\n|---|---|")
    md.append("| My prediction (before the phase) | _…_ |")
    md.append(f"| How you'd notice | {f'{first[1]} at +{first[0]} s' if first else '–'} |")
    if n:
        md.append(f"| User impact | p95 {fmt(n['p95'], ' ms')}, {fmt(n['fail_pct'], '% failed', 1)} at peak |")
    md.append(f"| Root cause | {sc['naive']} |")
    md.append(f"| Fix | {sc['fix']} |")
    md.append(f"| Prevention in a real system | {sc['real']} |")
    md.append("")


def snapshot_block(phase, files):
    out = []
    for fname, label in files:
        t = read_text("snapshots", phase, fname)
        if t and t.strip():
            t = t.strip()
            if len(t) > 2500:
                t = t[:2500] + "\n…"
            out.append(f"<details><summary>{label} ({phase})</summary>\n\n```\n{t}\n```\n</details>\n")
    return out


def main():
    md = []
    rid = META.get("run_id", os.path.basename(os.path.abspath(D)))
    status = META.get("status", "unknown")
    md.append(f"# Flash-sale lab report: run {rid}\n")
    if META.get("note"):
        md.append(f"> **Note:** {META['note']}\n")
    if read_text("FAILED.md"):
        md.append("> **Setup failed**, so the experiments did not run. Details:\n")
        md.append(read_text("FAILED.md"))
    done = META.get("done", "").split()
    skipped = META.get("skipped", "").split()
    md.append(f"Status: **{status}**. Phases recorded: {', '.join(done) or 'none yet'}."
              + (f" Skipped (not enough lab time): {', '.join(skipped)}." if skipped else "") + "\n")
    md.append("| Setting | Value |\n|---|---|")
    for k, label in [("kubernetes_version", "EKS Kubernetes"), ("postgres_image", "Postgres"), ("redis_image", "Redis"),
                     ("redis_cpus", "Redis CPU limit (cores)")]:
        md.append(f"| {label} | {META.get(k) or '–'} |")
    r = META.get("rates", {})
    if r:
        md.append(f"| Load (requests/s) | normal {r.get('base')} · spikes A {r.get('A')} · B {r.get('B')} · C {r.get('C')} · D {r.get('D')} · E {r.get('E')} |")
    md.append("| App | 1–3 pods × 250m CPU / 512Mi (playground cap), Spring Boot 4, Tomcat 200 threads |")
    md.append("| Data host | one t3.medium running Postgres (max_connections 60) and Redis (CPU-limited container) |\n")
    md.append("How to read this: each experiment ran twice with the same load, first with the naive code/config, then with "
              "the fix switched on at runtime (no redeploy). Numbers are measured; the explanations are the lab's. "
              "Times on the charts are seconds since that half started; the yellow band is the peak.\n")

    b = k6_stats("baseline")
    if b:
        md.append("## Baseline (normal traffic)\n")
        md.append(f"{fmt(b['ok_rps'], ' successful requests/s')}, p50 {fmt(b['p50'], ' ms')}, p95 {fmt(b['p95'], ' ms')}, "
                  f"{fmt(b['fail_pct'], '% failed', 2)}. Redis CPU {fmt(mean_at_peak(REDIS, 'cpu_pct', 'baseline'), '%')}, "
                  f"Postgres connections {fmt(mean_at_peak(PG, 'conns', 'baseline'))}, app CPU {fmt(mean_at_peak(APP, 'cpu_avg_pct', 'baseline'), '%')}.\n")

    capacity_section(md)
    slo_table(md)

    for x in "ABCDE":
        sc = SCENARIOS[x]
        if phase_window(f"{x}-naive")[0] is None:
            md.append(f"## {sc['title']}\n\n_Not run in this lab._\n")
            continue
        md.append(f"## {sc['title']}\n")
        md.append(f"**What it simulates:** {sc['what']}\n")
        md.append(f"**Naive:** {sc['naive']}\n")
        md.append(f"**Fix:** {sc['fix']}\n")
        img = charts_for(x)
        if img:
            md.append(f"![{sc['title']}]({img})\n")
        md.append("**Symptoms measured in this run:**\n")
        lines = []
        symptoms_common(x, lines)
        try:
            SYMPTOMS[x](lines)
        except Exception as e:  # noqa: BLE001 - a missing column must not kill the report
            lines.append(f"- (some measurements unavailable: {type(e).__name__})")
        md.extend(lines)
        md.append("")
        signals_block(x, md)
        writeup_block(x, md)
        md.append("**How to spot it yourself:**\n")
        md.extend(f"- {t}" for t in sc["look"])
        md.append(f"\n**In a real system:** {sc['real']}\n")
        files = [("pg_top_queries.csv", "Top queries (pg_stat_statements)"), ("pg_activity.txt", "Connections at the end"),
                 ("app_logs.txt", "App error lines"), ("k8s.txt", "Kubernetes state")]
        if x == "A":
            files = [("redis_hotkeys.txt", "Redis hot keys"), ("redis_bigkeys.txt", "Big keys")] + files
        if x == "E":
            files = [("explain_orders.txt", "EXPLAIN ANALYZE of the orders query")] + files
        for half in ("naive", "fixed"):
            md.extend(snapshot_block(f"{x}-{half}", files))

    md.append("## Raw data\n")
    md.append("All CSVs are in this folder (5-second samples): `k6.csv` (latency/errors per endpoint), `k6_errors.csv`, "
              "`k6_load.csv`, `redis.csv`, `postgres.csv`, `app.csv`, `pods.csv`, `k8s.csv`, `events.csv` (phase "
              "boundaries and every flag change), `snapshots/<phase>/` (end-of-phase evidence), `runner-events.log`.\n")
    with open(os.path.join(D, "REPORT.md"), "w") as f:
        f.write("\n".join(md))
    print(f"wrote {os.path.join(D, 'REPORT.md')}")


if __name__ == "__main__":
    main()
