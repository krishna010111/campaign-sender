# Flash-sale lab report: run 20261222-1923

Status: **setup**. Phases recorded: none yet.

| Setting | Value |
|---|---|
| EKS Kubernetes | – |
| Postgres | – |
| Redis | – |
| Redis CPU limit (cores) | 0.1 |
| Load (requests/s) | normal 40 · spikes A 200 · B 450 · C 100 · D 250 · E 80 |
| App | 1–3 pods × 250m CPU / 512Mi (playground cap), Spring Boot 4, Tomcat 200 threads |
| Data host | one t3.medium running Postgres (max_connections 60) and Redis (CPU-limited container) |

How to read this: each experiment ran twice with the same load, first with the naive code/config, then with the fix switched on at runtime (no redeploy). Numbers are measured; the explanations are the lab's. Times on the charts are seconds since that half started; the yellow band is the peak.

## A. Hot key + cache stampede (Redis)

_Not run in this lab._

## B. Connection-pool exhaustion + scaling lag (EKS + Postgres)

_Not run in this lab._

## C. Row-lock contention (Postgres)

_Not run in this lab._

## D. Retry storm after a dependency brownout

_Not run in this lab._

## E. Missing index + N+1 queries (Postgres)

_Not run in this lab._

## Raw data

All CSVs are in this folder (5-second samples): `k6.csv` (latency/errors per endpoint), `k6_errors.csv`, `k6_load.csv`, `redis.csv`, `postgres.csv`, `app.csv`, `pods.csv`, `k8s.csv`, `events.csv` (phase boundaries and every flag change), `snapshots/<phase>/` (end-of-phase evidence), `runner-events.log`.
