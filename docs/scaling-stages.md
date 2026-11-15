# Scaling on EKS: break it first, then fix it

Five stages, one variable. Each stage is the obvious next step someone would take, and each
one has a scaling problem you can see. You run it, watch it fail, write down why, then move on to
the stage that fixes it.

```
make deploy STAGE=1   fixed size               -> slow, and paying for idle capacity
make deploy STAGE=2   HPA on CPU               -> never scales: wrong signal
make deploy STAGE=3   KEDA on queue length     -> pods scale, nodes don't: Pending
make deploy STAGE=4   + Cluster Autoscaler     -> scales up and down... and loses messages
make deploy STAGE=5   reliable worker, sane    -> scales 0 -> 3 -> 0, nothing lost
                      scale-down
```

All five run on the same cluster: moving between stages takes about 1 minute (the playbook adds
what the stage needs and removes what it doesn't). Stage settings live in `ansible/vars.yml`.

> **The numbers below are what to expect, not a recording.** The app's numbers were measured
> locally (README). On EKS your timings will differ by tens of seconds. Write yours in the
> "you saw" lines; comparing them with these is part of the exercise.

---

## The 2-hour lab plan

| Time | Step | Notes |
|---|---|---|
| 0:00 | Start the lab, paste its keys into `lab.env`, `scripts/toolbox.sh`, then `make check` | Everything below runs inside the toolbox shell |
| 0:03 | `make reset up` | ECR → (EKS + ElastiCache in parallel, in the background) + Jib pushes images → deploy stage 1. About 22–28 min total. **Read "Concepts" below while it runs.** |
| 0:30 | Stage 1 | 12 min |
| 0:42 | Stage 2 | 8 min (no need to wait for the campaign to finish) |
| 0:50 | Stage 3 | 10 min |
| 1:00 | Stage 4 | 15 min. The most important one: scale-up, scale-down, data loss. |
| 1:15 | Stage 5 | 15 min |
| 1:30 | Optional stage 6, notes for tomorrow | |
| 1:45 | Buffer | The lab ends at 2:00 and takes everything with it. Nothing to tear down. |

If you are running late, cut stage 2 short (5 minutes is enough to see it doesn't scale) and skip stage 6.

**Before the lab (on your Mac, not lab time): Docker is the only thing to install.**

```bash
brew install --cask docker            # or OrbStack; start it once
cp lab.env.example lab.env            # gitignored; you'll paste each lab's keys here
scripts/toolbox.sh                    # first run builds the toolbox image (~3-5 min), then a shell
(toolbox) make check                  # every tool "ok"; the AWS line fails until a lab is running
```

The toolbox container holds terraform, aws, kubectl, helm, ansible, Java 21, Maven and jq.
Exiting it loses nothing: the repo (including Terraform state and `.kube/config`) is your Mac's
folder mounted at `/work`. Images are built by **Jib** from Maven, so no Docker-in-Docker is needed.

### Terminals you'll keep open

Open each one with `scripts/toolbox.sh`. The 2nd and 3rd join the same container, so they share
the port-forwards. Exit terminal A last, because the container stops with it.

| Terminal | Command | What it's for |
|---|---|---|
| A | `make watch` | Nodes, worker pods, HPA/ScaledObject, queue length, autoscaler decisions |
| B | `kubectl -n workers logs -f -l app=campaign-worker --prefix --max-log-requests 5` | Worker logs, including from pods that are about to be killed. Re-run it after new pods appear. |
| C | `make forward` once, then campaigns: `make reset-data && ID=$(scripts/send-campaign.sh 6000) && scripts/watch.sh $ID` | Progress, msg/s, duplicates |

---

## Concepts (read while EKS builds)

**Two autoscalers, two different jobs.**

```
   queue length ──► KEDA ──► Deployment replicas ──► new pods
                                                        │
                                       fits on a node? ─┤
                                                 yes    │ no
                                                  ▼     ▼
                                              Running  Pending ──► Cluster Autoscaler
                                                                     │ "a node from group
                                                                     │  'workers' would fit it"
                                                                     ▼
                                                    ASG desired +1 ──► EC2 boots ──► node Ready
                                                                       (~1.5–3 min)    │
                                                                                       ▼
                                                                         pod scheduled, Running
```

- **Pod autoscaler** (HPA, or KEDA, which drives an HPA for you) decides *how many pods*. It does
  not know or care whether there is room for them.
- **Cluster Autoscaler** decides *how many nodes*. It does **not look at CPU usage**. It reacts to
  pods that are **Pending** because they don't fit anywhere, and it removes nodes whose pods could
  fit elsewhere (or that are empty) for `scale-down-unneeded-time` (2 min here; default 10).
- **Time to capacity** = KEDA poll (≤10 s) + Cluster Autoscaler scan (≤10 s) + EC2 boot and join
  (~90–180 s) + image pull + JVM start. Scaling from zero nodes costs **2–3 minutes**. That delay
  is the price of paying nothing while idle.
- **Scale from zero**: with 0 nodes in the group there is no node to inspect, so Cluster
  Autoscaler reads the ASG tags Terraform added (`node-template/label/role`, `node-template/taint/dedicated`)
  to know that a new node would have the `role=workers` label and the taint the pod tolerates.
- **Requests, not usage, drive scheduling.** A pod that requests 150m CPU takes 150m of a node's
  allocatable capacity whether it uses 5m or 250m. Our anti-affinity rule (one worker per node)
  makes the effect easy to see: 3 workers need 3 nodes.

**Where everything runs:**

```
 your Mac ─ Docker ─ toolbox container ── terraform / jib / ansible / kubectl ──► AWS + EKS API
                                                                               (public endpoint)
 default VPC ──────────────────────────────────────────────────────────────────────────────────
 │  EKS node group "system" (1 × t3.medium)      EKS node group "workers" (0–3 × t3.small)
 │    campaign: api, provider                       workers: campaign-worker × 0..3
 │    keda, metrics-server, cluster-autoscaler
 │    tools: redis-cli (for you)                         │
 │             │                                         │ TLS :6379, allowed only from the
 │             └───────────────┬─────────────────────────┘   cluster security group
 │                             ▼
 │                  ElastiCache Redis 7.1 (1 × cache.t3.micro, noeviction)
 ─────────────────────────────────────────────────────────────────────────────────────────────
 ECR: campaign-api, campaign-worker, fake-sms-provider   (pushed by Jib, pulled by the nodes)
```

Look inside Redis any time with `scripts/rcli.sh` (interactive) or `scripts/rcli.sh LLEN queue:jobs`.
ElastiCache has no public endpoint, so this runs `redis-cli` in the `tools` pod.

**Playground limits that shaped the design:** max 3 nodes per node group, max 3 pods per
namespace (so workers get their own namespace and max out at 3 replicas; `campaign` has exactly
3 pods, which is why its Deployments use `Recreate`, since a rolling update needs a 4th pod), 2000m
CPU per cluster, ≤256m CPU / 512Mi per pod (why every Helm chart gets small resource overrides).

---

## Stage 1: fixed size

**What you deploy:** 1 worker pod, 1 worker node, no autoscaling of any kind. Naive worker code.

```bash
make forward
make reset-data && ID=$(scripts/send-campaign.sh 6000) && scripts/watch.sh $ID
```

**What you'll see**
- `make watch`: one `workers` node, one worker pod. Nothing ever changes.
- `watch.sh`: about **23 msg/s** and a backlog that drains slowly (60 batches → about 4–5 min).
- When the queue is empty the campaign is **not** `COMPLETED`: ~2% of recipients were dropped
  by the naive worker on provider errors (you know this one from the README).
- After it finishes, the node and the pod stay up, idle, still costing money.

**The problem:** capacity is fixed. It's too small during a campaign and wasted the rest of the
day. The fix seems obvious: autoscale.

You saw: ____ msg/s, done in ____, delivered ____/6000.

---

## Stage 2: HPA on CPU

```bash
make deploy STAGE=2        # adds a HorizontalPodAutoscaler: target 50% CPU, 1..3 pods
make reset-data && ID=$(scripts/send-campaign.sh 6000) && scripts/watch.sh $ID
kubectl -n workers get hpa -w
kubectl -n workers top pods
```

**What you'll see**
- `kubectl get hpa`: `TARGETS` like `cpu: 12%/50%`, `REPLICAS 1`. It stays at 1 for the whole
  campaign. (You may see a short blip right after a pod starts, while the JVM warms up.)
- `kubectl top pods`: the worker uses a few tens of millicores out of its 150m request.
- Throughput is exactly stage 1's ~23 msg/s.

**Why:** the worker is **I/O-bound**. Its 3 threads spend nearly all their time waiting
50–200 ms for the provider, which costs almost no CPU. The queue can hold 60 batches or 60,000;
CPU looks the same. CPU says "busy", not "behind".

**Lesson:** scale on the signal that measures the *work waiting*: queue length, consumer lag,
request latency. CPU is the right signal only for CPU-bound work. (Our worker would need ~50
concurrent sends before CPU showed the backlog.)

You saw: HPA target ____ %, replicas ____.

---

## Stage 3: KEDA on queue length, nodes still fixed

```bash
make deploy STAGE=3        # removes the HPA, adds a KEDA ScaledObject on LLEN queue:jobs
make reset-data && ID=$(scripts/send-campaign.sh 6000) && scripts/watch.sh $ID
kubectl -n workers get scaledobject,hpa        # KEDA created an HPA named keda-hpa-campaign-worker
kubectl -n workers describe pod <a Pending one> | tail -5
```

**What you'll see**
- Before the campaign: **0 worker pods**, because KEDA scaled the idle worker to zero. The node is still there (pinned).
- Within ~10–20 s of creating the campaign: KEDA asks for 3 replicas (60 batches ÷ 5 per worker,
  capped at 3).
- **1 pod Running, 2 pods Pending.** `describe` says something like
  `0/2 nodes are available: 1 node(s) didn't match pod anti-affinity rules, 1 node(s) didn't match Pod's node affinity/selector.`
- Throughput: still ~23 msg/s. You asked for 3× the workers and got 1×.

**Why:** pod scaling only creates *demand* for capacity. Nothing in this stage turns Pending
pods into nodes. The worker node group is pinned at 1, and the anti-affinity rule allows one
worker per node. (Without the anti-affinity you'd fit 2–3 workers on one t3.small, then hit the
same wall at the next level of load.)

**Lesson:** pod autoscaling without node autoscaling only moves the bottleneck. Pending is the
signal the next layer has to act on.

You saw: running ____, pending ____, the FailedScheduling message: ____________.

---

## Stage 4: Cluster Autoscaler, scale-down tuned to 0 s "to save money"

```bash
make deploy STAGE=4        # installs Cluster Autoscaler, releases the node group (min 0),
                           # sets the ScaledObject's scale-down stabilization window to 0 s
```

Give it ~3 minutes before sending the campaign. The idle worker node is now *unneeded*, and
Cluster Autoscaler should remove it, so you start from **zero worker nodes**:
`kubectl -n cluster-autoscaler logs deploy/cluster-autoscaler | grep -i "removing"`.

```bash
make reset-data && ID=$(scripts/send-campaign.sh 6000) && scripts/watch.sh $ID
```

**What you'll see (scale-up)**

| ~Time | Event | Where |
|---|---|---|
| 0:00 | campaign created, 60 batches queued | watch.sh |
| 0:10 | KEDA: 0 → 1 → 3 replicas. All 3 **Pending** (no worker nodes) | make watch |
| 0:20 | Cluster Autoscaler: `Scale-up: setting group eks-workers-… size to 3` (or 1, then 3) | make watch, last decisions |
| 1:30–3:00 | nodes join, `READY True`; pods Running; JVMs start | make watch |
| then | throughput climbs to **~40 msg/s** (provider limit), and `429s` start counting | watch.sh |

**What you'll see (scale-down and the damage)**
- As the queue drains below 10, then 5 batches, KEDA's desired count drops (3 → 2 → 1 → 0), and with a
  0 s window the pods are killed **immediately**, while they are in the middle of a batch.
- Terminal B shows workers that just stop: no "batch … done" line, no shutdown line. The naive
  worker has no SIGTERM handler, so the JVM exits mid-batch, and the batch it popped is gone.
- When the queue is empty: `state: SENDING` forever, `delivered` short by a few hundred
  (the killed batches plus the ~2% dropped errors). `curl -s localhost:8080/queue` shows
  `processing: 0`, so nothing even remembers the missing work.
- 2 minutes after the pods are gone, Cluster Autoscaler removes the empty nodes:
  `removing empty node ip-…`. Back to 0 worker nodes.

**Why:** autoscaling turns *scale-in* into a routine, frequent event. Every scale-in sends
SIGTERM to a worker that is probably busy. Code that was "fine" when pods lived for days now loses
data several times per campaign. The 0 s window makes it worse: the desired count drops the moment
the queue dips, so pods are killed (and sometimes started again) as the number flaps.

**Lesson:** a workload is only autoscalable if any instance can be killed at any moment without
losing or duplicating work. That is a property of the *code* (ack after processing, idempotency,
graceful shutdown), not of the autoscaler.

You saw: time from campaign to first Running worker ____, nodes max ____,
delivered ____/6000, time until worker nodes were back to 0 ____.

---

## Stage 5: the fix

```bash
make deploy STAGE=5        # WORKER_MODE=reliable, scale-down stabilization 60 s
make reset-data && ID=$(scripts/send-campaign.sh 6000) && scripts/watch.sh $ID
```

What changed, and why each change matters:

| Change | Where | Effect |
|---|---|---|
| Reliable worker: `BLMOVE` into a processing list, ack after the batch | worker code | A killed worker's batch is still in Redis; the reaper requeues it |
| SIGTERM handler: stop taking work, finish the batch, then exit | worker code | Scale-in normally loses nothing and needs no reaper |
| `terminationGracePeriodSeconds: 30` > `SHUTDOWN_GRACE_MS` 25 s | `k8s/40-worker.yml.j2` | Kubernetes waits for the batch (~5 s) before SIGKILL |
| Idempotency key + retries with backoff | worker code | Provider errors and requeued batches never cause a duplicate SMS |
| Scale-down stabilization 60 s | `ansible/vars.yml` stage 5 | No flapping; pods are removed only once the lower count has held for a minute |

**What you'll see**
- Scale-up exactly like stage 4.
- On scale-in, terminal B shows
  `SIGTERM received: finishing current batch` → `batch … done` → `worker … stopping after N batches`.
- `COMPLETED`, `delivered 6000/6000`, provider `duplicateDeliveries: 0`, `dedupedByKey` > 0.
- Throughput ~40 msg/s with 3 workers on 3 nodes, with `429s` climbing the whole time.

**Try a hard kill too:** during a campaign, terminate a worker node out from under its pod (like
a Spot interruption):

```bash
aws ec2 terminate-instances --instance-ids $(aws ec2 describe-instances \
  --filters Name=tag:Name,Values=campaign-workers Name=instance-state-name,Values=running \
  --query 'Reservations[0].Instances[0].InstanceId' --output text)
```

Expect: that worker's batch sits in `processing` until its heartbeat expires, then the API logs
`worker … is dead: requeued 1 unfinished batch(es)`. Cluster Autoscaler replaces the node, and the
campaign still completes with 0 duplicates.

You saw: delivered ____/6000, duplicates ____, dedupedByKey ____.

---

## Stage 6 (optional): the bottleneck isn't where you're scaling

In stage 5, 3 workers give ~40 msg/s, while 1 worker gave ~23. The provider allows 40/s, so the
third worker and its **whole EC2 node** add only `429`s.

```bash
# ansible/vars.yml: worker_max_replicas: 2
make deploy STAGE=5
make reset-data && ID=$(scripts/send-campaign.sh 6000) && scripts/watch.sh $ID
```

Expect about the same total time, one node fewer, and far fewer 429s. The right maximum is set by
the **downstream limit** (provider throughput ÷ per-worker throughput ≈ 40 ÷ 23 ≈ 2), not by how
long the queue is.

---

## Playground gotchas

- **`AccessDenied` on `aws_iam_role_policy.cluster_autoscaler`**: the playground may not allow
  adding a policy to `AmazonEKSNodeRole`. Run `terraform -chdir=infra/10-eks apply -var manage_autoscaler_iam=false`.
  Stages 1–3 still work. For 4–5, Cluster Autoscaler logs AccessDenied and won't resize. You can
  still play its part by hand:
  `aws eks update-nodegroup-config --cluster-name campaign --nodegroup-name workers --scaling-config minSize=0,maxSize=3,desiredSize=3`.
- **`ImagePullBackOff` from ECR**: the node role needs `AmazonEC2ContainerRegistryReadOnly` (the
  pre-made role normally has it): `aws iam list-attached-role-policies --role-name AmazonEKSNodeRole`.
- **ElastiCache denied, or the node type isn't allowed**: `terraform -chdir=infra/10-eks apply -var use_elasticache=false`,
  then `make deploy STAGE=n`. The playbook notices that `redis_host` is empty and deploys the Redis pod instead.
- **Ansible's "Check Redis is reachable" step fails**: if it's a *timeout*, the security group rule
  is missing (`aws ec2 describe-security-group-rules --filters Name=group-id,Values=<redis sg>`).
  If it's *Connection reset*, one side uses TLS and the other doesn't (`REDIS_SSL` must be `true`
  for ElastiCache). Locally we tested the second one: a client without TLS against a TLS-only
  Redis fails with exactly `java.net.SocketException: Connection reset`.
- **`CROSSSLOT Keys in request don't hash to the same slot`**: you turned on ElastiCache *cluster
  mode*. The worker's `BLMOVE queue:jobs → queue:processing:<id>` touches two keys. Keep cluster
  mode off (as in `redis.tf`), or rename the keys with a hash tag, e.g. `{queue}:jobs`.
- **`make up` takes longer to tear down**: ElastiCache deletion takes 5–10 min. It doesn't matter
  in the lab (it's wiped), but `make down` will be slow.
- **Kubernetes version not offered**: if `1.36` is rejected, check
  `aws eks describe-cluster-versions --query 'clusterVersions[].clusterVersion'`, set
  `kubernetes_version`, and move `cluster_autoscaler_image_tag` to the same minor.
- **Pods stuck `Pending` with `exceeded quota`**: you hit the 3-pods-per-namespace cap,
  usually during a rolling update. The manifests avoid it (Recreate, `maxSurge: 0`); check that no
  extra pods were created by hand.
- **Going back from stage 3+ to stage 2 leaves the worker at 0 replicas**, and an HPA never scales up from 0.
  `kubectl -n workers scale deploy/campaign-worker --replicas=1` (or go to stage 1, which sets 1).
- **Port-forward drops** when the api or provider pod restarts: run `make forward` again.
- **Next lab = new account**: always `make reset up`. Old local state points at resources that
  no longer exist.

---

## Staff-engineer questions

1. Stage 4 lost messages because of *scale-in*. Name two other everyday events on a real cluster
   that send the same SIGTERM (hint: think about what platform teams do on Tuesdays).
2. Scaling from zero nodes costs ~2–3 minutes per campaign. When is it worth keeping one warm
   node, and how would you do it (min size 1? a low-priority "placeholder" pod)?
3. Cluster Autoscaler vs Karpenter: Karpenter picks instance types per Pending pod instead of
   resizing fixed node groups. Which of today's problems would that change, and which not at all?
4. At 10× (100k recipients, a provider that allows 400 msg/s), what's the first bottleneck now:
   worker count, the 3-node cap, Redis, or the per-recipient Redis round trips?
5. ElastiCache here is one node with `noeviction`. What happens to campaigns when it fails over (or
   restarts) with no replica? What does a replica buy you, and what does it NOT protect against
   (hint: replication is asynchronous)?
