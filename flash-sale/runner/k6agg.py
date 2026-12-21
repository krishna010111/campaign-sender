#!/usr/bin/env python3
"""Aggregate a k6 raw CSV (one row per sample) into 5-second buckets.

    k6agg.py raw.csv.gz OUTDIR PHASE

Writes (appending, with a header if the file is new):
    OUTDIR/k6.csv         ts,phase,name,reqs,ok,fail,p50,p95,p99,max   (latency ms, per endpoint and "all")
    OUTDIR/k6_errors.csv  ts,phase,name,reason,count                  (failed attempts by reason)
    OUTDIR/k6_load.csv    ts,phase,iterations,attempts,retries,dropped,vus

Only these small files are pushed to GitHub; the raw file stays on the runner.
"""
import csv
import gzip
import os
import sys
from collections import defaultdict

BUCKET = 5


def pct(sorted_vals, p):
    if not sorted_vals:
        return ""
    k = min(len(sorted_vals) - 1, int(round(p / 100.0 * (len(sorted_vals) - 1))))
    return f"{sorted_vals[k]:.1f}"


def tags(extra):
    out = {}
    for part in (extra or "").split("&"):
        if "=" in part:
            k, v = part.split("=", 1)
            out[k] = v
    return out


def append(path, header, rows):
    new = not os.path.exists(path)
    with open(path, "a", newline="") as f:
        w = csv.writer(f)
        if new:
            w.writerow(header)
        w.writerows(rows)


def main():
    raw, outdir, phase = sys.argv[1], sys.argv[2], sys.argv[3]
    durations = defaultdict(list)          # (bucket, name) -> [ms]
    fails = defaultdict(int)               # (bucket, name) -> n
    errs = defaultdict(int)                # (bucket, name, reason) -> n
    load = defaultdict(lambda: defaultdict(float))  # bucket -> metric -> value

    opener = gzip.open if raw.endswith(".gz") else open
    with opener(raw, "rt", newline="") as f:
        r = csv.DictReader(f)
        for row in r:
            try:
                m = row["metric_name"]
                b = int(float(row["timestamp"])) // BUCKET * BUCKET
                v = float(row["metric_value"])
            except (KeyError, ValueError, TypeError):
                continue
            name = row.get("name") or "-"
            if m == "http_req_duration":
                durations[(b, name)].append(v)
                durations[(b, "all")].append(v)
                if row.get("expected_response") == "false":
                    fails[(b, name)] += 1
                    fails[(b, "all")] += 1
            elif m == "shop_errors":
                t = tags(row.get("extra_tags"))
                errs[(b, name, t.get("reason", "?"))] += int(v)
            elif m == "iterations":
                load[b]["iterations"] += v
            elif m == "shop_attempts":
                load[b]["attempts"] += v
            elif m == "shop_retries":
                load[b]["retries"] += v
            elif m == "dropped_iterations":
                load[b]["dropped"] += v
            elif m == "vus":
                load[b]["vus"] = max(load[b]["vus"], v)

    rows = []
    for (b, name), vals in sorted(durations.items()):
        vals.sort()
        n = len(vals)
        fl = fails.get((b, name), 0)
        rows.append([b, phase, name, n, n - fl, fl, pct(vals, 50), pct(vals, 95), pct(vals, 99), f"{vals[-1]:.1f}"])
    append(os.path.join(outdir, "k6.csv"),
           ["ts", "phase", "name", "reqs", "ok", "fail", "p50", "p95", "p99", "max"], rows)

    append(os.path.join(outdir, "k6_errors.csv"), ["ts", "phase", "name", "reason", "count"],
           [[b, phase, n, rs, c] for (b, n, rs), c in sorted(errs.items())])

    append(os.path.join(outdir, "k6_load.csv"), ["ts", "phase", "iterations", "attempts", "retries", "dropped", "vus"],
           [[b, phase, int(d["iterations"]), int(d["attempts"]), int(d["retries"]), int(d["dropped"]), int(d["vus"])]
            for b, d in sorted(load.items())])
    print(f"k6agg: {phase}: {sum(len(v) for (b, n), v in durations.items() if n == 'all')} requests")


if __name__ == "__main__":
    main()
