# Campaign Sender

A marketer asks to "send this SMS to 10,000 users". The API splits the audience into batches
and puts them on a Redis queue. Workers take batches and deliver each message through a
deliberately unreliable, rate-limited fake SMS provider. The goal: **every recipient gets the
message exactly once**, even when workers crash, get scaled in, or the provider misbehaves.

The app comes first. Later it runs on EKS, where KEDA scales workers 0 → N on queue length and
a node scaler adds and removes nodes for them (Cluster Autoscaler in a normal account).

```
 curl POST /campaigns
        │
        ▼
 ┌──────────────┐  RPUSH 10 batches   ┌───────────────────────┐
 │ campaign-api │ ──────────────────► │ Redis                 │
 │  :8080       │ ◄── reaper (10 s) ─ │  queue:jobs (list)    │◄── KEDA watches LLEN (later)
 └──────────────┘                     │  queue:processing:<w> │
                                      │  worker:alive:<w> TTL │
                                      │  campaign:<id>:*      │
                                      └──────────┬────────────┘
                                   BLMOVE batch  │  SADD delivered
                                                 ▼
                                      ┌───────────────────────┐   POST /send    ┌───────────────────┐
                                      │ campaign-worker × N   │ ──────────────► │ fake-sms-provider │
                                      │ plain Java, 3 threads │ Idempotency-Key │ :8081  40 msg/s   │
                                      └───────────────────────┘ ◄── 200/429/500 │ 2% 500s, 50-200ms │
                                                                                └───────────────────┘
```

## Modules

| Module | What it is | Read in this order |
|---|---|---|
| `campaign-api` | Spring Boot 4.1. Creates campaigns, reports progress, requeues dead workers' batches. | `CampaignController` → `CampaignService` → `QueueReaper` |
| `campaign-worker` | Plain Java 21 + Jedis. No framework, so the queue, the retries and the shutdown are all visible. | `WorkerMain` → `BatchProcessor` → `SmsClient` → `Backoff` |
| `fake-sms-provider` | Spring Boot 4.1. Rate-limits, is slow, fails sometimes, and keeps score of duplicates. | `SendController` → `TokenBucket` |

Versions: Java 21, Spring Boot 4.1.2, Jedis 7.5.3, Redis 7+ (needs `BLMOVE`, Redis ≥ 6.2).

## Redis contract

| Key | Type | Written by | Meaning |
|---|---|---|---|
| `queue:jobs` | list | api (RPUSH), reaper (LMOVE back) | Batches waiting. Its length is what KEDA will scale on. |
| `queue:processing:<workerId>` | list | worker (BLMOVE in, LREM out) | The batch a worker is busy with. Reliable mode only. |
| `worker:alive:<workerId>` | string, 15 s TTL | worker, every 5 s | Heartbeat. Gone = worker dead, so the reaper requeues its batch. |
| `campaign:<id>` | hash | api | message, total, batchSize, batches, createdAt |
| `campaign:<id>:delivered` | set | worker | Recipients the provider confirmed |
| `campaign:<id>:failed` | set | worker | Recipients that failed after all retries |

A batch on the queue is JSON:
`{"campaignId":"c-1a2b3c4d","batchNo":7,"fromIndex":700,"toIndex":800,"message":"..."}`.
Recipients are generated as `user-00700` … `user-00799`.

## The two worker modes

`WORKER_MODE=naive` is the version most people write first. `WORKER_MODE=reliable` (the default) is
the fixed one. Same code base, so you can run the experiments below against both.

| Concern | Naive | Reliable | Why it matters |
|---|---|---|---|
| Taking a batch | `BLPOP`: the batch leaves Redis and lives only in the worker's memory | `BLMOVE` into `queue:processing:<me>`; `LREM` (ack) only after the batch is finished | A crash (SIGKILL, OOM, node gone) loses nothing; the batch is still in Redis |
| Dead workers | nobody notices | heartbeat with TTL + `QueueReaper` requeues orphaned batches | This is a **lease**: you own work only while you keep renewing it |
| 429 / 500 from provider | log, drop the recipient | retry up to 6× with exponential backoff + jitter, honouring `Retry-After` | Transient errors are normal; dropping them loses ~2% of messages |
| Retrying after "500 but actually sent" | n/a (never retries) | sends the same `Idempotency-Key` (`campaignId:recipient`); provider answers "already-sent" | Without a key, safe retries become **duplicate SMS** |
| Requeued, half-done batch | n/a | skips recipients already in `:delivered` | Less work, and fewer chances of duplicates |
| SIGTERM (scale-in, deploy) | JVM exits immediately, mid-batch | shutdown hook stops taking work, finishes and acks the current batch (25 s budget) | KEDA scale-in sends SIGTERM to busy workers all the time |
| Outcome you can check | campaign stuck in `SENDING` forever | `delivered + failed == total`, `COMPLETED` | You can't alert on what you don't record |

Delivery is **at-least-once** (a batch may be processed twice) made **effectively-once** by
idempotency (the provider never sends twice). Exactly-once delivery over a network does not
exist; this combination is what real systems do.

## Run it locally

### Option A: plain processes (fastest feedback)

Needs Java 21, Maven, Redis (`brew install redis` / `apt install redis-server`), `jq`, `curl`.

```bash
mvn -B package                       # builds 3 jars, runs unit tests
redis-server --save '' --daemonize yes

java -jar fake-sms-provider/target/fake-sms-provider.jar &   # :8081
java -jar campaign-api/target/campaign-api.jar &             # :8080
WORKER_ID=w1 java -jar campaign-worker/target/campaign-worker.jar &
```

### Option B: Docker Compose

```bash
mvn -B package
docker compose up --build -d
docker compose up -d --scale worker=3                         # more workers
WORKER_MODE=naive docker compose up -d --force-recreate worker # naive mode
docker compose logs -f worker
```

### Scripts

```bash
ID=$(scripts/send-campaign.sh 2000)   # create a campaign of 2,000 recipients, prints its ID
scripts/watch.sh $ID                  # live table until COMPLETED (Ctrl-C to stop)
scripts/reset.sh                      # wipe Redis + provider score between experiments
```

`watch.sh` columns: `waiting` = batches on the queue, `inflt` = batches being processed,
`sent` = messages the provider actually delivered, `dupes` = recipients who got it twice,
`dedup` = retries the idempotency key caught, `429s` = rate-limit rejections,
`msg/s` = delivery rate.

## Experiments

Stop workers before `scripts/reset.sh` (`pkill -f campaign-worker.jar` or
`docker compose stop worker`). The outputs below are from a real run of this code.

### 1. Happy path: one reliable worker

```bash
WORKER_ID=w1 java -jar campaign-worker/target/campaign-worker.jar &
ID=$(scripts/send-campaign.sh 2000); scripts/watch.sh $ID
```

Expected: about **23 msg/s** (3 threads × ~125 ms per call), done in about 90 s. `dedup` is greater
than 0, because some 500s happened after the send and the retry was caught by the key:

```
time     state     waiting inflt  delivered  failed  sent  dupes  dedup  429s  msg/s
14:36:51 SENDING   19      1      48/2000    0       48    0      0      0     24
...
14:38:21 COMPLETED 0       0      2000/2000  0       2000  0      15     0     10
```

### 2. Naive worker killed mid-batch

```bash
WORKER_MODE=naive WORKER_ID=n1 java -jar campaign-worker/target/campaign-worker.jar &
ID=$(scripts/send-campaign.sh 1000); sleep 10; pkill -TERM -f campaign-worker.jar
WORKER_MODE=naive WORKER_ID=n2 java -jar campaign-worker/target/campaign-worker.jar &
# wait until `curl -s localhost:8080/queue` shows waiting: 0
curl -s localhost:8080/campaigns/$ID; curl -s localhost:8081/stats
```

Expected: the queue drains, but the campaign **never completes**:

```
{"state":"SENDING","total":1000,"delivered":908,"failed":0}
{"requests":929,"sent":919,"uniqueRecipients":919,"duplicateDeliveries":0,"failedBeforeSend":10,"failedAfterSend":8}
```

Read the numbers:
- **81 people never got the SMS.** Most were in the batch n1 popped and died with. The other 10 are 500s that were dropped.
- **sent 919 vs delivered 908.** 11 people *did* get the SMS, but the worker thinks they didn't (500 after send). Your records and reality disagree.
- Nothing in Redis says anything is missing (`processing: 0`). The loss is silent.

### 3. Reliable worker killed with SIGKILL (node dies, OOM kill)

```bash
WORKER_ID=r1 java -jar campaign-worker/target/campaign-worker.jar &
ID=$(scripts/send-campaign.sh 1000); sleep 10; pkill -KILL -f campaign-worker.jar
curl -s localhost:8080/queue      # processing: 1, the dead worker's batch is still in Redis
WORKER_ID=r2 java -jar campaign-worker/target/campaign-worker.jar &
scripts/watch.sh $ID
```

Expected: within 15–25 s (heartbeat TTL plus reaper interval) the API logs
`worker r1 is dead: requeued 1 unfinished batch(es)`. r2 processes it, skipping the
recipients r1 had already finished (`batch …#2 done … delivered=96 skipped=4`), and the campaign completes:

```
{"state":"COMPLETED","total":1000,"delivered":1000,"failed":0}
{"requests":1020,"sent":1000,"uniqueRecipients":1000,"duplicateDeliveries":0,"dedupedByKey":12,...}
```

### 4. Graceful shutdown (what KEDA scale-in does)

```bash
WORKER_ID=g1 java -jar campaign-worker/target/campaign-worker.jar &
ID=$(scripts/send-campaign.sh 1000); sleep 6; pkill -TERM -f campaign-worker.jar
```

Expected worker log:

```
SIGTERM received: finishing current batch (up to 25000 ms)
batch c-…#1 done in 4400 ms: delivered=100 ...
worker g1 stopping after 2 batches
```

Nothing goes to the reaper. Compare this with experiment 2, where the same signal lost a batch.

### 5. More workers don't help past the provider's limit

```bash
for n in a b c; do WORKER_ID=w-$n java -jar campaign-worker/target/campaign-worker.jar & done
ID=$(scripts/send-campaign.sh 3000); scripts/watch.sh $ID
```

Expected: 1 worker gave ~23 msg/s, but 3 workers give **~40 msg/s, not 69**, and `429s` climbs (233 in our run):

```
time     state     waiting inflt  delivered  failed  sent  dupes  dedup  429s  msg/s
14:41:15 SENDING   15      3      1341/3000  0       1342  0      12     106   44
14:41:40 SENDING   5       3      2317/3000  0       2317  0      24     183   39
```

The third worker (and on EKS, the third *node*) costs money and only produces 429s. The
right `maxReplicaCount` for KEDA is set by the **downstream limit**, not by queue length.

## Things to think about (staff-engineer questions)

1. The reaper treats "heartbeat expired" as "dead". What happens if a worker has a 20 s GC
   pause? Which mechanism stops that from becoming a duplicate SMS?
2. The provider keeps idempotency keys in memory. Real providers keep them for 24 h or so. What
   breaks if a batch is requeued *after* the key expired?
3. Redis is a single point of failure, holding the queue and the delivered sets. What do you
   lose if it restarts without persistence? What would you change: AOF, Redis replicas, SQS, Kafka?
4. At 10× (100k recipients, 400 msg/s limit), what's the bottleneck: workers, Redis, or the
   per-recipient `SISMEMBER` + `SADD` round trips?

## Running it on EKS

**Only Docker is needed on your Mac.** Every other tool lives in a toolbox container:

```bash
cp lab.env.example lab.env      # paste the lab's AWS keys here (gitignored)
scripts/toolbox.sh              # shell with terraform, aws, kubectl, helm, ansible, mvn, jq
(toolbox) make reset up         # ~25 min: ECR, EKS + node ASGs, images, deploy stage 1
```

```
toolbox ── terraform ──► AWS API   ECR repos, EKS 1.36, self-managed node ASGs (+ ElastiCache if allowed)
        ── mvn jib ────► ECR       app images, linux/amd64, tagged with the git SHA
        ── ansible ────► EKS API   metrics-server, KEDA, the app
        ── node-scaler ► AWS API   resizes the worker ASG from Pending pods (stages 4-5)
```

| Path | What |
|---|---|
| `tools/Dockerfile`, `scripts/toolbox.sh` | The toolbox image (pinned tool versions) and the script that runs it with your repo mounted |
| `infra/00-ecr` | Three ECR repositories. Applied first (seconds) so images push while EKS builds. |
| `infra/10-eks` | EKS in the default VPC. `iam.tf`: cluster and node roles (created if the lab lacks them). `nodes.tf`: **self-managed** Auto Scaling groups (`campaign-system` 1 × t3.medium, `campaign-workers` 0–3 × t3.small, tainted), because the playground denies managed node groups. `redis.tf`: ElastiCache Redis 7.1 with TLS, **off by default** (the playground denies it). |
| `ansible/deploy.yml` | Installs add-ons and the app for one scaling **stage** (`ansible/vars.yml`) |
| `k8s/*.yml.j2` | Manifests, rendered by Ansible (registry, image tag, Redis endpoint, stage settings) |
| `Makefile`, `scripts/up.sh` | `make reset up`, `make deploy STAGE=n`, `make watch`, `make forward` |
| `scripts/rcli.sh` | `redis-cli` against the cluster's Redis, through the `tools` pod |
| `scripts/node-scaler.sh` | Stand-in for Cluster Autoscaler, run from the toolbox (the playground can't give the node role autoscaling permissions) |

Both apps take `REDIS_SSL=true` for ElastiCache's encryption in transit. Locally it defaults to
`false`, so the experiments above are unchanged.

**Start here: [docs/scaling-stages.md](docs/scaling-stages.md).** It's the 2-hour lab plan:
five stages that each break scaling in a different way (fixed size, HPA on CPU, Pending pods,
data loss on scale-in) and then fix it.

## Queue modes: Redis or SNS + SQS

`QUEUE=redis` (default) keeps batches in the Redis list `queue:jobs`, with a processing list per
worker, a heartbeat and `QueueReaper` to requeue a dead worker's batch.

`QUEUE=sqs` publishes each batch to the SNS topic `campaign-batches`, which fans out to two SQS
queues: `campaign-work` (the workers) and `campaign-audit` (a record of everything published).
SQS's visibility timeout replaces the processing list, heartbeat and reaper; a batch that fails
5 times moves to `campaign-work-dlq`. Redis still holds the campaign state in both modes.

    make queue                         # SNS topic + 3 queues (infra/40-queue)
    make deploy STAGE=6 QUEUE=sqs      # pods use the lab keys from a Secret (naive)
    make queue IRSA=true && make deploy STAGE=6 QUEUE=sqs   # per-pod roles, granted by the queue
                                                            # and topic policies (right way)

Run the same thing locally against an emulator (`pip install "moto[server]"`, `moto_server -p 5055`)
with `AWS_ENDPOINT_URL=http://localhost:5055 QUEUE_MODE=sqs`; the Day 30 doc has the commands.
