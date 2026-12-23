# Flash-sale lab: what breaks first when traffic spikes

A small shop (1,000 products) on EKS, with Postgres and Redis. Ten minutes of normal traffic, then
five flash-sale spikes, each built to hit one classic scaling bottleneck. Each spike runs twice
with the same load: first with the naive code or config, then with the fix switched on **while the
app keeps running**. Only one thing changes between the two halves, so the difference is the lesson.

It runs **unattended** in a KodeKloud AWS playground: you paste one command into CloudShell and close
the tab. A runner instance builds everything, runs the experiments, and pushes the data after every
phase to `flash-sale/results/<run-id>/`. A GitHub Action turns the data into `REPORT.md` with charts.

| # | Bottleneck | Naive | Fix (applied at runtime) |
|---|---|---|---|
| A | **Redis hot key + cache stampede** | every request reads the same keys, including a big list that keeps growing; 30 s TTL with no jitter, so expiry → everyone rebuilds | 1 s copy in each pod, bounded list, batched counters, single-flight, stale-while-revalidate, TTL jitter |
| B | **DB pool exhaustion + EKS scaling lag** | 1 pod on 1 node, HPA at 80%, pool of 30 per pod against max_connections 60, 30 s wait for a connection | capacity warmed before the spike (2 pods, 3 nodes), HPA at 50%, pool of 8 per pod, 1 s wait |
| C | **Postgres row-lock contention** | `SELECT … FOR UPDATE`, then the payment call inside the transaction | pay first, then one conditional `UPDATE … WHERE stock >= 1` |
| D | **Retry storm** after a 60 s payment-provider brownout | instant client retries ×3, no timeouts, no load shedding | backoff + jitter + retry budget, 800 ms timeout, bulkhead, load shedding |
| E | **Missing index + N+1** on "my orders" | sequential scan of 400k orders, ~60 queries per page | `CREATE INDEX CONCURRENTLY` + one JOIN |

## Starting a run

**Once, before your first run:** create a fine-grained GitHub token (Settings → Developer settings →
Fine-grained tokens): repository access **only `campaign-sender`**, permission **Contents: Read and
write**, expiry 7 days. The runner uses it only to push results.

**Each run:**

1. Start the KodeKloud AWS playground. Note the time: the lab's permissions last 2 hours.
2. Open the AWS console from the lab, then **CloudShell** (us-east-1).
3. Paste (with your token, and the lab's access keys if the lab shows them):

```bash
export GH_TOKEN=github_pat_...
export AWS_ACCESS_KEY_ID=...  AWS_SECRET_ACCESS_KEY=...      # optional in CloudShell, see below
curl -fsSL https://raw.githubusercontent.com/krishna010111/campaign-sender/flash-sale/flash-sale/bootstrap.sh | bash
```

It checks the token can push, checks the AWS keys, works out when the lab ends, starts the runner
instance and prints the results URL. That takes about a minute. Then close the tab.

- No access key exported? It tries to create one for the lab user (CloudShell's own credentials
  expire with the CloudShell session, so the runner can't use them).
- It reads the lab's end time from the playground's IAM policy. If that fails it assumes you
  started the lab 5 minutes ago. To be exact: `export LAB_ENDS_AT=14:35` (your local time).
- Run only some experiments: `export EXPERIMENTS="A B C"`.

## Watching it live (Lab 1)

Pass your laptop's public IP when you start the run (`curl -s ifconfig.me` **on the laptop**):

```bash
export LAPTOP_IP=203.0.113.7
```

When setup is done (~30 min), `LIVE.md` in the results folder has three links, all open to that IP only:

- **Grafana** (`http://<runner>:3000`): one dashboard, laid out the way you'd debug.
  - *Now*: the phase that is running (red = bottleneck on, green = fix on), what it is, time left, the timeline.
  - *Users (RED)*: rate, errors and p95/p99 latency per endpoint, with the 300 ms SLO line, and requests sent vs user actions (retries).
  - *App, Redis, Postgres (USE)*: utilization, saturation and errors of each resource: CPU, Tomcat threads, the DB pool, Redis CPU/ops/bandwidth/PING, Postgres connections/locks/rows scanned.
  - *Kubernetes*: pods ready/pending, HPA, nodes, ASG.
- **The shop** behind a load balancer. Run the probe on your laptop: it calls the product page, checkout and "my orders" every 2 s and colours each response (green < 300 ms, yellow < 1 s, red), next to the current phase:

  ```bash
  curl -fsSL https://raw.githubusercontent.com/krishna010111/campaign-sender/flash-sale/flash-sale/laptop-probe.sh -o laptop-probe.sh
  bash laptop-probe.sh <shop URL> <phase URL>      # both from LIVE.md
  ```

- **Phase notifications**: tell Claude the run started, and it watches the runner's phase-start pushes and notifies your phone at each phase, with the question to predict before you look.

How to use a phase: read the prediction question, write your answer, watch the probe go yellow/red, then find on the dashboard which panel moved **first**. The report later shows the measured order of signals, and a write-up table for your prediction.

**New in Lab 1:** a **capacity curve** right after the baseline: the rate steps up every 50 s until latency bends. The report plots latency against throughput, marks the knee, and checks Little's law (requests in flight = throughput × latency) with the measured numbers.

## Timeline (2-hour lab)

| From lab start | What the runner does |
|---|---|
| ~0:05 | bootstrap starts the runner |
| 0:05–0:10 | installs terraform, kubectl, helm, k6, Java, Maven |
| 0:10–0:12 | Terraform: ECR, the data host (Postgres + Redis) |
| 0:12–0:32 | Terraform: EKS + nodes (in the background); meanwhile builds the image with Jib and loads the schema and 1.7M rows |
| 0:32–0:38 | metrics-server, deploys the shop (3 pods), warms the JVMs |
| 0:38–0:48 | **baseline**: 10 minutes of normal traffic |
| 0:48–0:57 | **capacity curve** |
| 0:57–2:00 | **A, B, C, D, E**, each naive then fixed (labs have lasted ~3 h; on a 2 h lab E and D are skipped) |
| before 1:53 | watchdog stops whatever is running and pushes the final results |

Results are pushed after every phase, so if the lab dies early you keep everything up to that point.
If setup ran slow, the baseline gets shorter (never below 5 min) and the last experiments are skipped
rather than cut in half. `run.json` lists what ran and what was skipped.

## What you get

`flash-sale/results/<run-id>/`:

- `REPORT.md`: per experiment, what was simulated, a 4-panel chart (naive red, fixed green), the
  symptoms **measured in this run** (latency, errors by reason, Redis CPU, lock waits, pending pods,
  pool waits, retry amplification, recovery time…), how to spot it yourself, and the end-of-phase
  evidence (top queries, EXPLAIN plans, hot keys, app error lines, Kubernetes events).
- 5-second time series: `k6.csv` (per endpoint p50/p95/p99 and failures), `k6_errors.csv` (failures by
  reason: `client_timeout`, `db_pool`, `db_conn_limit`, `redis`, `payment_timeout`, `shed`…),
  `k6_load.csv` (user actions vs requests sent: retry amplification), `redis.csv`, `postgres.csv`,
  `app.csv` (Hikari, Tomcat threads, cache hits, rebuilds, all pods), `pods.csv` (per pod),
  `k8s.csv` (pods ready/pending, HPA, nodes, ASG), `vmstat_*.log` (data hosts' CPU, including steal).
- `events.csv`: every phase boundary and every flag change, with timestamps.

## How it's built

```
 CloudShell ── bootstrap.sh ──► runner (EC2 t3.medium, default VPC)
                                  │  terraform · jib · k6 · collector (every 5 s) · git push
                                  ▼
   ┌──────────── EKS "shop" (one self-managed node ASG, t3.small × 1–3) ────────────┐
   │ each node: 1 shop pod (anti-affinity) · coredns / metrics-server · NodePort 30080 │◄── k6
   └───────────────────────────────────┬───────────────────────────────────────────────┘
                                       ▼
                 data host (EC2 t3.medium): Postgres 18, max_connections 60
                                            Redis 8, container limited to 0.1 core
```

**Instance budget: 5.** The playground kills instances beyond ~5 running at once (seen on 22 Dec:
a 6th instance was terminated every 2–4 minutes). The lab peaks at exactly 5: runner, data host and
3 nodes. So there is no separate system node, and Postgres and Redis share one host. Start each run
in a **fresh** lab; `bootstrap.sh` warns if anything is already running.

| Path | What |
|---|---|
| `shop/` | Spring Boot 4.1 app. Every naive/fixed switch is a flag in `Flags.java`, read from the Redis hash `shop:flags` every 2 s by every pod. |
| `db/` | schema (no index on `orders.customer_id`, on purpose) and seed (1,000 products, 300k reviews, 400k orders) |
| `infra/` | one Terraform root: EKS, nodes, the data host, ECR |
| `k8s/shop.yaml` | Deployment, NodePort Service, HPA |
| `k6/shop.js` | all traffic shapes; `PHASE=A…E`, open model (arrival rate) |
| `runner/` | `install.sh` → `run.sh` (the whole plan), `collect.py`, `snapshot.sh`, `node-scaler.sh`, `k6agg.py`, `rcli.py` |
| `report/make_report.py` | builds REPORT.md from the CSVs (run it locally too: `python3 report/make_report.py results/<run>`) |

### Design decisions forced by the playground

- **Self-managed node ASGs**, `ecsInstanceRole` instance profile, roles created when missing: the
  playground denies managed node groups (15 Nov findings, same code as `last-lab`).
- **3 pods max per namespace, 256m CPU / 512Mi per pod**: the HPA goes 1 → 3, one pod per node, so
  scaling up means waiting for nodes. At 250m a Spring Boot pod takes ~60 s to start (measured): part
  of scenario B's lag.
- **No Cluster Autoscaler** (the node role can't get autoscaling permissions): `node-scaler.sh` on the
  runner raises the ASG when shop pods are Pending, the way Cluster Autoscaler would.
- **Postgres and Redis on one EC2 host, not in the cluster**: in a 256m pod, the database would be the
  bottleneck of every scenario. ElastiCache is denied in the playground; RDS is untested and slow to
  create. One host instead of two because of the 5-instance budget.
- **Redis limited to 0.1 core** (`REDIS_CPUS`, with a 10 ms CPU period so it doesn't stall in bursts):
  3 × 250m of Java can't load a full Redis core. Measured locally, the naive hot path costs Redis far
  less CPU than it costs the app: one 250m pod collapses at ~100 product pages/s from decoding the big
  list while Redis sits at a few percent. So expect scenario A to show the *clients* paying for the big
  key first, and Redis latency (PING, SLOWLOG) climbing as the list grows. In production the Redis
  side of this happens to one shard of a Redis Cluster at ~100k ops/s. The report prints both CPUs so
  you can see which one gave out.
- **Load ran inside the VPC** against a NodePort (no ALB): fewer moving parts to fail unattended.

## Try it yourself (in a lab, by hand)

Everything the runner does is a few commands. With the cluster up (`aws eks update-kubeconfig --name shop`):

```bash
cd flash-sale
PG=<data host private ip>; REDIS=$PG; NODE=<any app node ip>
# flip a flag (all pods pick it up within 2 s)
python3 runner/rcli.py $REDIS HSET shop:flags inventoryMode lock
python3 runner/rcli.py $REDIS HGETALL shop:flags
# one spike, 3 min at peak
k6 run -e TARGETS=http://$NODE:30080 -e PHASE=C -e SPIKE_RATE=100 -e HOLD_S=180 k6/shop.js
# while it runs
watch -n2 "psql -h $PG -U postgres shop -c \"SELECT wait_event_type, wait_event, count(*) FROM pg_stat_activity GROUP BY 1,2\""
kubectl -n shop get hpa,pods -w
python3 runner/rcli.py $REDIS --hotkeys 10
```

The report's "How to spot it yourself" sections list the commands for each bottleneck.

## Risks and limits

- The lab's AWS keys and the GitHub token are in the runner's user data, readable inside that
  throwaway account only. Use a short-lived token scoped to this one repo.
- The repo is public, so results are public: they contain timings and the throwaway account's ID,
  nothing secret.
- A lab is 2 hours. Setup takes ~30 min, so there is ~15 min of slack. If EKS is slow, the last
  experiment (E, then D) is skipped.
- The numbers are from a deliberately tiny system (3 × 250m pods). The *shapes* (a sawtooth per TTL,
  flat throughput under lock contention, retries outliving their trigger) are the same at any size.
