# Flash-sale lab report: run example-local

> **Note:** Example only: produced by a local test of the runner before any lab, with ONE shop pod (250m CPU) on a 2-core machine, Postgres and Redis on the same machine, short phases and lower rates, and no Kubernetes (so scenario B and C were not run). It shows what the report looks like; the numbers are not the lab's.

Status: **complete**. Phases recorded: baseline, A-naive, A-fixed, D-naive, D-fixed, E-naive, E-fixed.

| Setting | Value |
|---|---|
| EKS Kubernetes | – |
| Postgres | – |
| Redis | – |
| Redis CPU limit (cores) | 0.35 |
| Load (requests/s) | normal 15 · spikes A 100 · B 450 · C 100 · D 85 · E 60 |
| App | 1–3 pods × 250m CPU / 512Mi (playground cap), Spring Boot 4, Tomcat 200 threads |
| Data host | one t3.medium running Postgres (max_connections 60) and Redis (CPU-limited container) |

How to read this: each experiment ran twice with the same load, first with the naive code/config, then with the fix switched on at runtime (no redeploy). Numbers are measured; the explanations are the lab's. Times on the charts are seconds since that half started; the yellow band is the peak.

## Baseline (normal traffic)

13 successful requests/s, p50 6 ms, p95 80 ms, 0.0% failed. Redis CPU 0%, Postgres connections 9, app CPU 55%.

## A. Hot key + cache stampede (Redis)

**What it simulates:** 85% of the spike opens the same product page. Every request reads the same Redis keys, and the cached page expires every 30 s.

**Naive:** Every request does `GET product:1`, `LRANGE recent:1 0 -1` (the whole, growing list of recent buyers: a big key that is also hot) and `INCR views:1`. When `product:1` expires, every request that misses rebuilds it from Postgres at the same moment (stampede). Fixed 30 s TTL, no jitter.

**Fix:** A 1-second copy of the page inside each pod (Caffeine), so Redis sees ~1 read per pod per second instead of one per request; `LRANGE 0 9` + `LTRIM` (bounded list); views counted in memory and flushed with one `INCRBY` per second; single-flight rebuilds; stale-while-revalidate; ±20% TTL jitter.

![A. Hot key + cache stampede (Redis)](charts/A.png)

**Symptoms measured in this run:**

- **Latency (p95, median of 5 s windows at peak):** 190 ms naive vs 52 ms fixed (baseline: 80 ms). Worst 5 s window: p99 598 ms naive vs 183 ms fixed.
- **Failed requests at peak:** 0.0% naive vs 0.0% fixed; successful throughput 113/s vs 113/s.
- **App pods' CPU** (100% = their 250m limit): average at peak 99% naive vs 52% fixed; busy Tomcat threads peak 31 vs 4; pods that stopped answering the metrics scrape: 0 vs 0. A big key costs the *clients* too: every request decodes the whole list.
- **Redis CPU** (limit: 0.35 of a core = 35%): peak 3% naive vs 1% fixed; average at peak load 3% vs 1%.
- **Redis traffic:** 332 ops/s and 10.0 MB/s out (naive) vs 101 ops/s and 0.1 MB/s (fixed).
- **Redis latency seen by a client (PING):** worst 1.8 ms naive vs 2.5 ms fixed: when Redis is busy, *every* key gets slow, not just the hot one.
- **The big key grew during the sale:** `recent:1` went from 3,000 to 3,344 entries (every purchase adds one, nothing trims it), so `LRANGE 0 -1` got slower as the sale went on.
- **Redis SLOWLOG (commands over 1 ms):** 0 naive vs 0 fixed.
- **Rebuilds of the flash product's page from Postgres (stampede):** peak – naive vs – fixed (each one aggregates 150k reviews; with single-flight + stale-while-revalidate it should be ~1 per TTL across all pods); Postgres queries peaked at 86/s vs 82/s; requests waiting for a DB connection peaked at 0 vs 0.

**How to spot it yourself:**

- Redis: `redis-cli --hotkeys` (needs an LFU eviction policy), `redis-cli --bigkeys`, `SLOWLOG GET 10`, `INFO commandstats` (which command eats the CPU), `--latency` from a client.
- Who saturates first? Redis CPU near its limit while app pods are fine = Redis is the bottleneck; app CPU at 100% while Redis idles = the clients pay for the big key (decoding thousands of elements per request). Watch `instantaneous_ops_per_sec` and `instantaneous_output_kbps`: a big key shows up as bandwidth, not ops.
- Stampede: a sawtooth in Postgres queries/s and in p99 latency, one tooth per TTL; `pg_stat_statements` shows the rebuild queries (rating histogram) with a huge call count.

**In a real system:** In Redis Cluster a hot key lives on ONE shard, so adding shards doesn't help: that shard's CPU or network saturates while the others idle. The same fixes apply, plus key splitting (`views:1:{0..15}`) for hot counters and client-side caching (RESP3 tracking) for hot reads.

<details><summary>Redis hot keys (A-naive)</summary>

```
# Top keys by access frequency (LFU counter, logarithmic: 255 = extremely hot)
  47  recent:1  (115344 bytes)
  40  views:1  (56 bytes)
  15  product:1  (6200 bytes)
   9  views:40  (56 bytes)
   9  shop:flags  (440 bytes)
   8  views:9  (56 bytes)
   8  views:5  (56 bytes)
   8  views:48  (56 bytes)
   8  views:41  (56 bytes)
   8  views:3  (56 bytes)
```
</details>

<details><summary>Big keys (A-naive)</summary>

```
recent:1 length: 3344  memory: 115344 bytes
product:1 memory: 6200 bytes
```
</details>

<details><summary>Top queries (pg_stat_statements) (A-naive)</summary>

```
calls,total_ms,mean_ms,max_ms,rows,query
774,761.5,0.98,24.4,3870,SELECT rating, count(*) AS n FROM reviews WHERE product_id = $1 GROUP BY rating ORDER BY rating
508,719.0,1.42,110.8,508,UPDATE products SET stock = stock - $1 WHERE id = $2 AND stock >= $3 RETURNING price_cents
508,137.3,0.27,3.8,508,INSERT INTO orders (customer_id, status, total_cents) VALUES ($1, 'paid', $2) RETURNING id
774,53.9,0.07,2.1,15480,SELECT id, customer_id, rating, title, body, created_at FROM reviews WHERE product_id = $1 ORDER BY created_at DESC LIMIT $2
774,37.2,0.05,1.4,774,SELECT id, category_id, name, description, price_cents, stock, attributes::text AS attributes FROM products WHERE id = $1
774,32.2,0.04,0.7,6192,SELECT id, name, price_cents FROM products WHERE category_id = $1 AND id <> $2 ORDER BY price_cents LIMIT $3
508,18.8,0.04,0.9,508,INSERT INTO order_items (order_id, product_id, qty, price_cents) VALUES ($1, $2, $3, $4)
84,14.9,0.18,0.6,1400,SELECT id, name, price_cents, stock FROM products WHERE category_id = $1 ORDER BY id LIMIT 20 OFFSET $2
18,13.7,0.76,1.2,18,SELECT (SELECT count(*) FROM pg_stat_activity WHERE backend_type = $1), (SELECT count(*) FROM pg_stat_activity WHERE backend_type = $2 AND state = $3), (SELE
1,3.8,3.83,3.8,1000,UPDATE products SET stock = CASE WHEN id = $1 THEN $2 ELSE $3 END
1,2.0,1.98,2.0,0,EXPLAIN (ANALYZE, BUFFERS) SELECT id, status, total_cents, created_at FROM orders WHERE customer_id = $1 ORDER BY created_at DESC LIMIT $2
508,1.2,0.00,0.0,0,BEGIN
1,0.5,0.45,0.5,1,SELECT pg_stat_statements_reset()
1,0.1,0.14,0.1,1,SELECT state, wait_event_type, wait_event, count(*), round(max(extract($1 FROM now()-query_start))::numeric,$2) AS max_s, left(max(query), $3) AS 
(14 rows)
```
</details>

<details><summary>Connections at the end (A-naive)</summary>

```
state | wait_event_type | wait_event | count | max_s |                                   sample_query                                   
-------+-----------------+------------+-------+-------+----------------------------------------------------------------------------------
 idle  | Client          | ClientRead |     8 | 13.48 | SELECT id, name, price_cents, stock FROM products WHERE category_id = $1 ORDER B
(1 row)
```
</details>

<details><summary>App error lines (A-naive)</summary>

```
# Error and warning lines from all shop pods in the last 115s, grouped (count, message).
```
</details>

<details><summary>Kubernetes state (A-naive)</summary>

```
# pods
runner/snapshot.sh: line 50: kubectl: command not found

# hpa
runner/snapshot.sh: line 51: kubectl: command not found

# nodes
runner/snapshot.sh: line 52: kubectl: command not found

# events (shop namespace, newest last)
runner/snapshot.sh: line 53: kubectl: command not found
```
</details>

<details><summary>Redis hot keys (A-fixed)</summary>

```
# Top keys by access frequency (LFU counter, logarithmic: 255 = extremely hot)
  34  recent:1  (3720 bytes)
   9  views:1  (56 bytes)
   9  product:1  (6200 bytes)
   8  views:9  (56 bytes)
   8  views:44  (56 bytes)
   8  views:26  (56 bytes)
   8  views:23  (56 bytes)
   8  shop:flags  (376 bytes)
   8  recent:51  (248 bytes)
   7  views:6  (56 bytes)
```
</details>

<details><summary>Big keys (A-fixed)</summary>

```
recent:1 length: 100  memory: 3720 bytes
product:1 memory: 6200 bytes
```
</details>

<details><summary>Top queries (pg_stat_statements) (A-fixed)</summary>

```
calls,total_ms,mean_ms,max_ms,rows,query
767,539.0,0.70,15.6,3835,SELECT rating, count(*) AS n FROM reviews WHERE product_id = $1 GROUP BY rating ORDER BY rating
526,170.8,0.32,58.0,526,UPDATE products SET stock = stock - $1 WHERE id = $2 AND stock >= $3 RETURNING price_cents
526,88.0,0.17,2.6,526,INSERT INTO orders (customer_id, status, total_cents) VALUES ($1, 'paid', $2) RETURNING id
767,43.1,0.06,0.3,15340,SELECT id, customer_id, rating, title, body, created_at FROM reviews WHERE product_id = $1 ORDER BY created_at DESC LIMIT $2
767,38.9,0.05,0.7,767,SELECT id, category_id, name, description, price_cents, stock, attributes::text AS attributes FROM products WHERE id = $1
767,29.4,0.04,1.9,6136,SELECT id, name, price_cents FROM products WHERE category_id = $1 AND id <> $2 ORDER BY price_cents LIMIT $3
526,16.6,0.03,1.8,526,INSERT INTO order_items (order_id, product_id, qty, price_cents) VALUES ($1, $2, $3, $4)
86,15.2,0.18,0.4,1410,SELECT id, name, price_cents, stock FROM products WHERE category_id = $1 ORDER BY id LIMIT 20 OFFSET $2
18,14.1,0.78,1.2,18,SELECT (SELECT count(*) FROM pg_stat_activity WHERE backend_type = $1), (SELECT count(*) FROM pg_stat_activity WHERE backend_type = $2 AND state = $3), (SELE
1,6.6,6.55,6.6,1000,UPDATE products SET stock = CASE WHEN id = $1 THEN $2 ELSE $3 END
526,1.3,0.00,0.1,0,BEGIN
1,0.9,0.94,0.9,0,EXPLAIN (ANALYZE, BUFFERS) SELECT id, status, total_cents, created_at FROM orders WHERE customer_id = $1 ORDER BY created_at DESC LIMIT $2
1,0.5,0.45,0.5,1,SELECT pg_stat_statements_reset()
1,0.3,0.29,0.3,1,SELECT state, wait_event_type, wait_event, count(*), round(max(extract($1 FROM now()-query_start))::numeric,$2) AS max_s, left(max(query), $3) AS 
(14 rows)
```
</details>

<details><summary>Connections at the end (A-fixed)</summary>

```
state | wait_event_type | wait_event | count | max_s |                                   sample_query                                   
-------+-----------------+------------+-------+-------+----------------------------------------------------------------------------------
 idle  | Client          | ClientRead |     8 | 16.00 | SELECT id, name, price_cents, stock FROM products WHERE category_id = $1 ORDER B
(1 row)
```
</details>

<details><summary>App error lines (A-fixed)</summary>

```
# Error and warning lines from all shop pods in the last 115s, grouped (count, message).
```
</details>

<details><summary>Kubernetes state (A-fixed)</summary>

```
# pods
runner/snapshot.sh: line 50: kubectl: command not found

# hpa
runner/snapshot.sh: line 51: kubectl: command not found

# nodes
runner/snapshot.sh: line 52: kubectl: command not found

# events (shop namespace, newest last)
runner/snapshot.sh: line 53: kubectl: command not found
```
</details>

## B. Connection-pool exhaustion + scaling lag (EKS + Postgres)

_Not run in this lab._

## C. Row-lock contention (Postgres)

_Not run in this lab._

## D. Retry storm after a dependency brownout

**What it simulates:** Normal traffic (browsing + buying). In the middle of the phase the payment provider becomes slow (2.5 s, longer than the 2 s client timeout) for 60 s, then recovers.

**Naive:** Clients retry immediately, up to 3 times. The server waits on the provider forever, holding a Tomcat thread per request, and accepts everything (no load shedding).

**Fix:** Server: 800 ms timeout to the provider, a bulkhead (max 40 concurrent payment calls per pod), load shedding above 150 in-flight requests (fast 503 + Retry-After). Clients: exponential backoff with full jitter, at most 2 retries, and a retry budget (retries ≤ ~10% of requests).

![D. Retry storm after a dependency brownout](charts/D.png)

**Symptoms measured in this run:**

- **Latency (p95, median of 5 s windows at peak):** 2,001 ms naive vs 802 ms fixed (baseline: 80 ms). Worst 5 s window: p99 2,018 ms naive vs 885 ms fixed.
- **Failed requests at peak:** 86.6% naive vs 30.5% fixed; successful throughput 34/s vs 76/s.
- **Load generator ran out of virtual users** in the naive half: 665 requests were never sent (up to 801 users waiting at once). That alone means responses were too slow.
- **Errors (naive):** `client_timeout` on product ×14,600, `client_timeout` on checkout ×13,588, `client_timeout` on listing ×1,168.
- **Errors (fixed):** `payment_timeout` on checkout ×2,955, `payment_bulkhead` on checkout ×1,213.
- **naive:** retry amplification 2.94× (requests sent per user action); during the brownout 99.0% of all requests failed (product pages, which don't need the payment provider: 98.2%); recovered never (within the phase) after the provider recovered.
- **fixed:** retry amplification 1.11× (requests sent per user action); during the brownout 52.0% of all requests failed (product pages, which don't need the payment provider: 0.0%); recovered 6 s after the provider recovered.
- **Tomcat busy threads:** peak 188 naive vs 41 fixed (max 200 per pod); requests shed with a fast 503: peak 0/s (fixed).

**How to spot it yourself:**

- Compare requests SENT (attempts) with requests USERS made (iterations): the ratio is the retry amplification.
- Watch what happens AFTER the brownout ends: a healthy system recovers in seconds; a metastable one stays down because retries keep it overloaded.
- Tomcat busy threads at the maximum (200 per pod) and product pages failing even though only checkout depends on the provider: one slow dependency took the whole service down.

**In a real system:** Budgets (retry tokens), backoff with jitter, timeouts shorter than the caller's, bulkheads per dependency, circuit breakers and load shedding are what keep a partial outage partial.

<details><summary>Top queries (pg_stat_statements) (D-naive)</summary>

```
calls,total_ms,mean_ms,max_ms,rows,query
13268,5557.3,0.42,710.7,13268,UPDATE products SET stock = stock - $1 WHERE id = $2 AND stock >= $3 RETURNING price_cents
1754,1098.0,0.63,7.7,8770,SELECT rating, count(*) AS n FROM reviews WHERE product_id = $1 GROUP BY rating ORDER BY rating
13268,681.0,0.05,5.9,13268,INSERT INTO orders (customer_id, status, total_cents) VALUES ($1, 'paid', $2) RETURNING id
13268,350.1,0.03,3.0,13268,INSERT INTO order_items (order_id, product_id, qty, price_cents) VALUES ($1, $2, $3, $4)
1752,114.9,0.07,1.8,35040,SELECT id, customer_id, rating, title, body, created_at FROM reviews WHERE product_id = $1 ORDER BY created_at DESC LIMIT $2
1751,80.3,0.05,2.2,14008,SELECT id, name, price_cents FROM products WHERE category_id = $1 AND id <> $2 ORDER BY price_cents LIMIT $3
1755,70.8,0.04,0.9,1755,SELECT id, category_id, name, description, price_cents, stock, attributes::text AS attributes FROM products WHERE id = $1
32,25.2,0.79,1.8,32,SELECT (SELECT count(*) FROM pg_stat_activity WHERE backend_type = $1), (SELECT count(*) FROM pg_stat_activity WHERE backend_type = $2 AND state = $3), (SELE
134,23.3,0.17,0.5,2200,SELECT id, name, price_cents, stock FROM products WHERE category_id = $1 ORDER BY id LIMIT 20 OFFSET $2
13268,18.5,0.00,0.5,0,BEGIN
1,4.2,4.22,4.2,1000,UPDATE products SET stock = CASE WHEN id = $1 THEN $2 ELSE $3 END
1,0.9,0.89,0.9,0,EXPLAIN (ANALYZE, BUFFERS) SELECT id, status, total_cents, created_at FROM orders WHERE customer_id = $1 ORDER BY created_at DESC LIMIT $2
1,0.5,0.54,0.5,1,SELECT pg_stat_statements_reset()
1,0.3,0.34,0.3,1,SELECT state, wait_event_type, wait_event, count(*), round(max(extract($1 FROM now()-query_start))::numeric,$2) AS max_s, left(max(query), $3) AS 
(14 rows)
```
</details>

<details><summary>Connections at the end (D-naive)</summary>

```
state        | wait_event_type | wait_event | count | max_s |                                   sample_query                                   
---------------------+-----------------+------------+-------+-------+----------------------------------------------------------------------------------
 idle                | Client          | ClientRead |     4 |  0.03 | COMMIT
 idle in transaction | Client          | ClientRead |     4 |  0.03 | INSERT INTO order_items (order_id, product_id, qty, price_cents) VALUES ($1, $2,
(2 rows)
```
</details>

<details><summary>App error lines (D-naive)</summary>

```
# Error and warning lines from all shop pods in the last 175s, grouped (count, message).
```
</details>

<details><summary>Kubernetes state (D-naive)</summary>

```
# pods
runner/snapshot.sh: line 50: kubectl: command not found

# hpa
runner/snapshot.sh: line 51: kubectl: command not found

# nodes
runner/snapshot.sh: line 52: kubectl: command not found

# events (shop namespace, newest last)
runner/snapshot.sh: line 53: kubectl: command not found
```
</details>

<details><summary>Top queries (pg_stat_statements) (D-fixed)</summary>

```
calls,total_ms,mean_ms,max_ms,rows,query
2318,1391.2,0.60,5.7,11590,SELECT rating, count(*) AS n FROM reviews WHERE product_id = $1 GROUP BY rating ORDER BY rating
3441,435.9,0.13,27.3,3441,UPDATE products SET stock = stock - $1 WHERE id = $2 AND stock >= $3 RETURNING price_cents
1,180.2,180.16,180.2,1000,UPDATE products SET stock = CASE WHEN id = $1 THEN $2 ELSE $3 END
3443,167.1,0.05,3.6,3443,INSERT INTO orders (customer_id, status, total_cents) VALUES ($1, 'paid', $2) RETURNING id
2320,139.4,0.06,2.9,46400,SELECT id, customer_id, rating, title, body, created_at FROM reviews WHERE product_id = $1 ORDER BY created_at DESC LIMIT $2
2318,101.7,0.04,2.8,2318,SELECT id, category_id, name, description, price_cents, stock, attributes::text AS attributes FROM products WHERE id = $1
2320,86.8,0.04,2.6,18560,SELECT id, name, price_cents FROM products WHERE category_id = $1 AND id <> $2 ORDER BY price_cents LIMIT $3
3443,85.2,0.02,2.1,3443,INSERT INTO order_items (order_id, product_id, qty, price_cents) VALUES ($1, $2, $3, $4)
156,28.1,0.18,1.5,2580,SELECT id, name, price_cents, stock FROM products WHERE category_id = $1 ORDER BY id LIMIT 20 OFFSET $2
30,21.6,0.72,1.4,30,SELECT (SELECT count(*) FROM pg_stat_activity WHERE backend_type = $1), (SELECT count(*) FROM pg_stat_activity WHERE backend_type = $2 AND state = $3), (SELE
3441,8.2,0.00,2.3,0,BEGIN
1,3.4,3.39,3.4,0,EXPLAIN (ANALYZE, BUFFERS) SELECT id, status, total_cents, created_at FROM orders WHERE customer_id = $1 ORDER BY created_at DESC LIMIT $2
1,1.1,1.13,1.1,1,SELECT pg_stat_statements_reset()
1,0.2,0.17,0.2,2,SELECT state, wait_event_type, wait_event, count(*), round(max(extract($1 FROM now()-query_start))::numeric,$2) AS max_s, left(max(query), $3) AS 
(14 rows)
```
</details>

<details><summary>Connections at the end (D-fixed)</summary>

```
state | wait_event_type | wait_event | count | max_s |                                   sample_query                                   
-------+-----------------+------------+-------+-------+----------------------------------------------------------------------------------
 idle  | Client          | ClientRead |     8 |  5.40 | SELECT id, name, price_cents, stock FROM products WHERE category_id = $1 ORDER B
(1 row)
```
</details>

<details><summary>App error lines (D-fixed)</summary>

```
# Error and warning lines from all shop pods in the last 175s, grouped (count, message).
```
</details>

<details><summary>Kubernetes state (D-fixed)</summary>

```
# pods
runner/snapshot.sh: line 50: kubectl: command not found

# hpa
runner/snapshot.sh: line 51: kubectl: command not found

# nodes
runner/snapshot.sh: line 52: kubectl: command not found

# events (shop namespace, newest last)
runner/snapshot.sh: line 53: kubectl: command not found
```
</details>

## E. Missing index + N+1 queries (Postgres)

**What it simulates:** After the sale, everyone opens "my orders". The orders table has 400k+ rows.

**Naive:** No index on `orders.customer_id`, so each request reads the whole table (sequential scan); then one query per order for its items and one per item for the product name (N+1: ~60 queries per page).

**Fix:** `CREATE INDEX CONCURRENTLY orders_customer_idx ON orders (customer_id, created_at DESC)` (built while the shop keeps running) and one query with JOINs.

![E. Missing index + N+1 queries (Postgres)](charts/E.png)

**Symptoms measured in this run:**

- **Latency (p95, median of 5 s windows at peak):** 2,008 ms naive vs 7 ms fixed (baseline: 80 ms). Worst 5 s window: p99 2,058 ms naive vs 76 ms fixed.
- **Failed requests at peak:** 71.9% naive vs 0.0% fixed; successful throughput 21/s vs 72/s.
- **Load generator ran out of virtual users** in the naive half: 9 requests were never sent (up to 111 users waiting at once). That alone means responses were too slow.
- **Errors (naive):** `client_timeout` on orders ×846, `db_pool` on orders ×803, `db_pool` on product ×55, `db_pool` on checkout ×21.
- **Rows scanned in `orders` per second:** 20,318,811 naive vs 0 fixed (index scans/s: 56).
- **Queries per second:** 625 naive vs 88 fixed for the same page views (the N+1 multiplier).
- **Requests waiting for a DB connection:** peak 133 naive vs 0 fixed.
- **Plan (naive):** `->  Parallel Seq Scan on orders  (cost=0.00..5780.84 rows=4 width=25) (actual time=4.427..14.496 rows=3 loops=3)` · `Rows Removed by Filter: 152537` · `Execution Time: 22.905 ms`
- **Plan (fixed):** `->  Bitmap Heap Scan on orders  (cost=4.50..43.00 rows=10 width=25) (actual time=0.038..0.081 rows=8 loops=1)` · `->  Bitmap Index Scan on orders_customer_idx  (cost=0.00..4.50 rows=10 width=0) (actual time=0.025..0.025 rows=8 loops=1)` · `Execution Time: 0.141 ms`

**How to spot it yourself:**

- `EXPLAIN (ANALYZE, BUFFERS)` of the query: `Seq Scan … Rows Removed by Filter: 400000` vs `Index Scan`.
- `pg_stat_user_tables`: `seq_tup_read` climbing by millions of rows per second on `orders`.
- `pg_stat_statements`: the per-item query with a call count 30–60× the page count (that's the N+1).

**In a real system:** Fine at 1k rows, a meltdown at 1M: missing indexes are invisible until the data or the traffic grows. Make `pg_stat_statements` (and the slow query log) part of every review; watch out for ORMs that lazy-load.

<details><summary>EXPLAIN ANALYZE of the orders query (E-naive)</summary>

```
QUERY PLAN                                                           
--------------------------------------------------------------------------------------------------------------------------------
 Limit  (cost=6780.90..6781.84 rows=8 width=25) (actual time=18.780..22.851 rows=8 loops=1)
   Buffers: shared hit=3468
   ->  Gather Merge  (cost=6780.90..6781.84 rows=8 width=25) (actual time=18.778..22.847 rows=8 loops=1)
         Workers Planned: 2
         Workers Launched: 2
         Buffers: shared hit=3468
         ->  Sort  (cost=5780.88..5780.89 rows=4 width=25) (actual time=14.565..14.566 rows=3 loops=3)
               Sort Key: created_at DESC
               Sort Method: quicksort  Memory: 25kB
               Buffers: shared hit=3468
               Worker 0:  Sort Method: quicksort  Memory: 25kB
               Worker 1:  Sort Method: quicksort  Memory: 25kB
               ->  Parallel Seq Scan on orders  (cost=0.00..5780.84 rows=4 width=25) (actual time=4.427..14.496 rows=3 loops=3)
                     Filter: (customer_id = 4242)
                     Rows Removed by Filter: 152537
                     Buffers: shared hit=3394
 Planning:
   Buffers: shared hit=87 read=2
 Planning Time: 0.469 ms
 Execution Time: 22.905 ms
(20 rows)
```
</details>

<details><summary>Top queries (pg_stat_statements) (E-naive)</summary>

```
calls,total_ms,mean_ms,max_ms,rows,query
1640,194044.9,118.32,328.3,15132,SELECT id, status, total_cents, created_at FROM orders WHERE customer_id = $1 ORDER BY created_at DESC LIMIT $2
9582,5149.9,0.54,33.4,13513,SELECT product_id, qty, price_cents FROM order_items WHERE order_id = $1
280,767.6,2.74,33.6,1400,SELECT rating, count(*) AS n FROM reviews WHERE product_id = $1 GROUP BY rating ORDER BY rating
12840,187.7,0.01,13.4,12840,SELECT name FROM products WHERE id = $1
269,15.5,0.06,0.2,5380,SELECT id, customer_id, rating, title, body, created_at FROM reviews WHERE product_id = $1 ORDER BY created_at DESC LIMIT $2
13,15.3,1.18,3.7,13,SELECT (SELECT count(*) FROM pg_stat_activity WHERE backend_type = $1), (SELECT count(*) FROM pg_stat_activity WHERE backend_type = $2 AND state = $3), (SELE
100,13.3,0.13,5.2,100,UPDATE products SET stock = stock - $1 WHERE id = $2 AND stock >= $3 RETURNING price_cents
288,10.7,0.04,0.5,288,SELECT id, category_id, name, description, price_cents, stock, attributes::text AS attributes FROM products WHERE id = $1
58,10.7,0.18,1.7,960,SELECT id, name, price_cents, stock FROM products WHERE category_id = $1 ORDER BY id LIMIT $3 OFFSET $2
266,9.6,0.04,0.3,2128,SELECT id, name, price_cents FROM products WHERE category_id = $1 AND id <> $2 ORDER BY price_cents LIMIT $3
100,6.4,0.06,2.3,100,INSERT INTO orders (customer_id, status, total_cents) VALUES ($1, $3, $2) RETURNING id
1,5.1,5.09,5.1,1000,UPDATE products SET stock = CASE WHEN id = $1 THEN $2 ELSE $3 END
1,3.0,3.01,3.0,0,DROP INDEX IF EXISTS orders_customer_idx
100,3.0,0.03,0.5,100,INSERT INTO order_items (order_id, product_id, qty, price_cents) VALUES ($1, $2, $3, $4)
1,0.6,0.62,0.6,0,EXPLAIN (ANALYZE, BUFFERS) SELECT id, status, total_cents, created_at FROM orders WHERE customer_id = $1 ORDER BY created_at DESC LIMIT $2
(15 rows)
```
</details>

<details><summary>Connections at the end (E-naive)</summary>

```
state | wait_event_type | wait_event | count | max_s |              sample_query               
-------+-----------------+------------+-------+-------+-----------------------------------------
 idle  | Client          | ClientRead |     8 | 11.52 | SELECT name FROM products WHERE id = $1
(1 row)
```
</details>

<details><summary>App error lines (E-naive)</summary>

```
# Error and warning lines from all shop pods in the last 85s, grouped (count, message).
```
</details>

<details><summary>Kubernetes state (E-naive)</summary>

```
# pods
runner/snapshot.sh: line 50: kubectl: command not found

# hpa
runner/snapshot.sh: line 51: kubectl: command not found

# nodes
runner/snapshot.sh: line 52: kubectl: command not found

# events (shop namespace, newest last)
runner/snapshot.sh: line 53: kubectl: command not found
```
</details>

<details><summary>EXPLAIN ANALYZE of the orders query (E-fixed)</summary>

```
QUERY PLAN                                                                
-----------------------------------------------------------------------------------------------------------------------------------------
 Limit  (cost=43.16..43.19 rows=10 width=25) (actual time=0.104..0.106 rows=8 loops=1)
   Buffers: shared hit=13 read=1
   ->  Sort  (cost=43.16..43.19 rows=10 width=25) (actual time=0.103..0.104 rows=8 loops=1)
         Sort Key: created_at DESC
         Sort Method: quicksort  Memory: 25kB
         Buffers: shared hit=13 read=1
         ->  Bitmap Heap Scan on orders  (cost=4.50..43.00 rows=10 width=25) (actual time=0.038..0.081 rows=8 loops=1)
               Recheck Cond: (customer_id = 4242)
               Heap Blocks: exact=8
               Buffers: shared hit=10 read=1
               ->  Bitmap Index Scan on orders_customer_idx  (cost=0.00..4.50 rows=10 width=0) (actual time=0.025..0.025 rows=8 loops=1)
                     Index Cond: (customer_id = 4242)
                     Buffers: shared hit=3
 Planning:
   Buffers: shared hit=116 read=4
 Planning Time: 0.407 ms
 Execution Time: 0.141 ms
(17 rows)
```
</details>

<details><summary>Top queries (pg_stat_statements) (E-fixed)</summary>

```
calls,total_ms,mean_ms,max_ms,rows,query
2100,640.0,0.30,3.1,27457,SELECT o.id, o.status, o.total_cents, o.created_at, i.product_id, i.qty, i.price_cents, p.name FROM (SELECT id, status, total_cents, created_at FROM orders WHER
287,390.8,1.36,7.6,1435,SELECT rating, count(*) AS n FROM reviews WHERE product_id = $1 GROUP BY rating ORDER BY rating
1,288.5,288.48,288.5,0,CREATE INDEX CONCURRENTLY IF NOT EXISTS orders_customer_idx ON orders (customer_id, created_at DESC)
1,25.3,25.34,25.3,0,EXPLAIN (ANALYZE, BUFFERS) SELECT id, status, total_cents, created_at FROM orders WHERE customer_id = $1 ORDER BY created_at DESC LIMIT $2
287,14.9,0.05,0.4,5740,SELECT id, customer_id, rating, title, body, created_at FROM reviews WHERE product_id = $1 ORDER BY created_at DESC LIMIT $2
287,12.3,0.04,0.4,287,SELECT id, category_id, name, description, price_cents, stock, attributes::text AS attributes FROM products WHERE id = $1
131,11.6,0.09,0.2,131,UPDATE products SET stock = stock - $1 WHERE id = $2 AND stock >= $3 RETURNING price_cents
57,10.1,0.18,0.3,940,SELECT id, name, price_cents, stock FROM products WHERE category_id = $1 ORDER BY id LIMIT 20 OFFSET $2
131,9.6,0.07,2.2,131,INSERT INTO orders (customer_id, status, total_cents) VALUES ($1, $3, $2) RETURNING id
287,9.4,0.03,0.7,2296,SELECT id, name, price_cents FROM products WHERE category_id = $1 AND id <> $2 ORDER BY price_cents LIMIT $3
12,9.4,0.79,1.4,12,SELECT (SELECT count(*) FROM pg_stat_activity WHERE backend_type = $1), (SELECT count(*) FROM pg_stat_activity WHERE backend_type = $2 AND state = $3), (SELE
1,6.0,6.05,6.0,1000,UPDATE products SET stock = CASE WHEN id = $1 THEN $2 ELSE $3 END
131,4.1,0.03,0.8,131,INSERT INTO order_items (order_id, product_id, qty, price_cents) VALUES ($1, $2, $3, $4)
131,2.0,0.02,1.7,0,BEGIN
1,0.3,0.28,0.3,1,SELECT pg_stat_statements_reset()
(15 rows)
```
</details>

<details><summary>Connections at the end (E-fixed)</summary>

```
state | wait_event_type | wait_event | count | max_s |                                   sample_query                                   
-------+-----------------+------------+-------+-------+----------------------------------------------------------------------------------
 idle  | Client          | ClientRead |     8 | 13.04 | SELECT o.id, o.status, o.total_cents, o.created_at, i.product_id, i.qty, i.price
(1 row)
```
</details>

<details><summary>App error lines (E-fixed)</summary>

```
# Error and warning lines from all shop pods in the last 85s, grouped (count, message).
```
</details>

<details><summary>Kubernetes state (E-fixed)</summary>

```
# pods
runner/snapshot.sh: line 50: kubectl: command not found

# hpa
runner/snapshot.sh: line 51: kubectl: command not found

# nodes
runner/snapshot.sh: line 52: kubectl: command not found

# events (shop namespace, newest last)
runner/snapshot.sh: line 53: kubectl: command not found
```
</details>

## Raw data

All CSVs are in this folder (5-second samples): `k6.csv` (latency/errors per endpoint), `k6_errors.csv`, `k6_load.csv`, `redis.csv`, `postgres.csv`, `app.csv`, `pods.csv`, `k8s.csv`, `events.csv` (phase boundaries and every flag change), `snapshots/<phase>/` (end-of-phase evidence), `runner-events.log`.
