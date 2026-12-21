package dev.shop;

import com.github.benmanes.caffeine.cache.Cache;
import com.github.benmanes.caffeine.cache.Caffeine;
import io.micrometer.core.instrument.Counter;
import io.micrometer.core.instrument.MeterRegistry;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.data.redis.core.StringRedisTemplate;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.stereotype.Service;
import tools.jackson.databind.json.JsonMapper;

import java.time.Duration;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.RejectedExecutionException;
import java.util.concurrent.ThreadLocalRandom;
import java.util.concurrent.ThreadPoolExecutor;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;
import java.util.concurrent.atomic.LongAdder;

/**
 * The product page: the request a flash sale hammers.
 *
 * Redis keys:
 *   product:{id}   "<expiresAtMillis>|<json>"   cache-aside copy of the page built from Postgres
 *   recent:{id}    list                          "customer X bought N" entries, newest first
 *   views:{id}     counter                       page views
 *
 * Naive (scenarios 1 + 2): every request does GET product, LRANGE recent 0 -1 (whole list),
 * INCR views. When product:{id} expires, every request that sees the miss rebuilds it from Postgres.
 *
 * Fixed: a 1 s per-pod copy in front of Redis, a bounded list read, batched view counts,
 * single-flight rebuilds, stale-while-revalidate and TTL jitter.
 */
@Service
public class ProductService {

    private static final Logger log = LoggerFactory.getLogger(ProductService.class);

    private final ProductRepository repo;
    private final StringRedisTemplate redis;
    private final JsonMapper json;
    private final FlagsService flags;

    private volatile Cache<Integer, String> local;
    private final Map<Integer, CompletableFuture<String>> inflight = new ConcurrentHashMap<>();
    private final ExecutorService refresher = new ThreadPoolExecutor(2, 2, 0, TimeUnit.MILLISECONDS,
            new LinkedBlockingQueue<>(100));
    private final Map<Integer, LongAdder> pendingViews = new ConcurrentHashMap<>();
    private final Map<Integer, Long> knownViews = new ConcurrentHashMap<>();

    private final Counter localHit, redisHit, redisMiss, staleServed, dbRebuilds, hotRebuilds, singleFlightWaits;
    // Only to label metrics: lets the report count rebuilds of the flash-sale product separately.
    private final int hotProductId = Integer.parseInt(System.getenv().getOrDefault("HOT_PRODUCT_ID", "1"));

    public ProductService(ProductRepository repo, StringRedisTemplate redis, JsonMapper json,
                          FlagsService flags, MeterRegistry meters) {
        this.repo = repo;
        this.redis = redis;
        this.json = json;
        this.flags = flags;
        this.local = newLocal(flags.current().localCacheMs());
        flags.onChange(f -> local = newLocal(f.localCacheMs()));
        localHit = Counter.builder("shop_cache_total").tag("layer", "local").tag("result", "hit").register(meters);
        redisHit = Counter.builder("shop_cache_total").tag("layer", "redis").tag("result", "hit").register(meters);
        redisMiss = Counter.builder("shop_cache_total").tag("layer", "redis").tag("result", "miss").register(meters);
        staleServed = Counter.builder("shop_cache_total").tag("layer", "redis").tag("result", "stale").register(meters);
        dbRebuilds = Counter.builder("shop_product_rebuilds_total").tag("product", "other").register(meters);
        hotRebuilds = Counter.builder("shop_product_rebuilds_total").tag("product", "hot").register(meters);
        singleFlightWaits = Counter.builder("shop_singleflight_waits_total").register(meters);
    }

    private static Cache<Integer, String> newLocal(int ms) {
        return Caffeine.newBuilder().maximumSize(5_000).expireAfterWrite(Duration.ofMillis(ms)).build();
    }

    // ------------------------------------------------------------------------------------------
    // The page
    // ------------------------------------------------------------------------------------------

    public String productPage(int id) {
        Flags f = flags.current();
        if (f.localCache()) {
            String cached = local.getIfPresent(id);
            if (cached != null) {
                localHit.increment();
                countView(id, f);  // still count the view
                return cached;
            }
        }
        String product = cachedProduct(id, f);
        if (product == null) return null;
        List<String> recent = recentBuyers(id, f);
        long views = countView(id, f);
        String page = "{\"product\":" + product + ",\"recentBuyers\":" + write(recent) + ",\"views\":" + views + "}";
        if (f.localCache()) local.put(id, page);
        return page;
    }

    public String listing(int categoryId, int page) {
        String key = "listing:" + categoryId + ":" + page;
        String v = redis.opsForValue().get(key);
        if (v != null) return v;
        v = write(repo.listing(categoryId, page));
        redis.opsForValue().set(key, v, Duration.ofSeconds(60));
        return v;
    }

    // ------------------------------------------------------------------------------------------
    // Cache-aside with (or without) stampede protection
    // ------------------------------------------------------------------------------------------

    String cachedProduct(int id, Flags f) {
        String key = "product:" + id;
        String raw = redis.opsForValue().get(key);
        if (raw != null) {
            int bar = raw.indexOf('|');
            long expiresAt = Long.parseLong(raw.substring(0, bar));
            String data = raw.substring(bar + 1);
            if (f.staleWhileRevalidate() && System.currentTimeMillis() > expiresAt) {
                // Logically expired: serve the old copy now, rebuild once in the background.
                staleServed.increment();
                refreshInBackground(id, f);
            } else {
                redisHit.increment();
            }
            return data;
        }
        redisMiss.increment();
        if (!f.singleFlight()) {
            // NAIVE: every request that missed rebuilds the page. At a flash sale that's hundreds at once.
            return rebuild(id, f);
        }
        // Single-flight: the first request for this key in this pod rebuilds, the others wait for it.
        CompletableFuture<String> mine = new CompletableFuture<>();
        CompletableFuture<String> existing = inflight.putIfAbsent(id, mine);
        if (existing == null) arm(id, mine);
        if (existing != null) {
            singleFlightWaits.increment();
            try {
                return existing.get(3, TimeUnit.SECONDS);
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
                throw new IllegalStateException(e);
            } catch (ExecutionException | TimeoutException e) {
                throw new IllegalStateException("single-flight rebuild failed: " + e, e);
            }
        }
        try {
            String built = rebuild(id, f);
            mine.complete(built);
            return built;
        } catch (RuntimeException e) {
            mine.completeExceptionally(e);
            throw e;
        }
    }

    /**
     * A flight that always leaves the map: when it completes, fails, or after 5 s at the latest.
     * (A flight that never completes would make every later request for that key wait and fail:
     * the classic single-flight bug, and the reason for the timeout.)
     */
    private void arm(int id, CompletableFuture<String> flight) {
        flight.orTimeout(5, TimeUnit.SECONDS).whenComplete((v, e) -> inflight.remove(id, flight));
    }

    private void refreshInBackground(int id, Flags f) {
        if (inflight.containsKey(id)) return;
        // One rebuild across ALL pods: a short Redis lock. In-pod duplicates are stopped by inflight.
        Boolean locked = redis.opsForValue().setIfAbsent("lock:product:" + id, "1", Duration.ofSeconds(5));
        if (!Boolean.TRUE.equals(locked)) return;
        CompletableFuture<String> mine = new CompletableFuture<>();
        if (inflight.putIfAbsent(id, mine) != null) return;
        arm(id, mine);
        try {
            refresher.execute(() -> {
                try {
                    mine.complete(rebuild(id, f));
                } catch (RuntimeException e) {
                    mine.completeExceptionally(e);
                    log.warn("background refresh of product {} failed: {}", id, e.toString());
                }
            });
        } catch (RejectedExecutionException e) {
            mine.completeExceptionally(e);  // queue full: someone else will refresh it on a later request
        }
    }

    /** The expensive part: 4 queries, one of them an aggregate over every review of the product. */
    String rebuild(int id, Flags f) {
        (id == hotProductId ? hotRebuilds : dbRebuilds).increment();
        Map<String, Object> p = repo.product(id);
        if (p == null) return null;
        int categoryId = ((Number) p.get("category_id")).intValue();
        Map<String, Object> page = new LinkedHashMap<>(p);
        page.put("ratings", repo.ratingHistogram(id));
        page.put("reviews", repo.latestReviews(id, 20));
        page.put("related", repo.related(categoryId, id, 8));
        page.put("builtAt", System.currentTimeMillis());
        String data = write(page);

        long ttlMs = f.cacheTtlSec() * 1000L;
        if (f.ttlJitter()) ttlMs = (long) (ttlMs * ThreadLocalRandom.current().nextDouble(0.8, 1.2));
        long expiresAt = System.currentTimeMillis() + ttlMs;
        // With stale-while-revalidate Redis keeps the value 10x longer than its logical TTL,
        // so an expired copy is still there to serve while one request rebuilds it.
        long redisTtlMs = f.staleWhileRevalidate() ? ttlMs * 10 : ttlMs;
        redis.opsForValue().set("product:" + id, expiresAt + "|" + data, Duration.ofMillis(redisTtlMs));
        return data;
    }

    // ------------------------------------------------------------------------------------------
    // Hot keys: the recent-buyers list and the view counter
    // ------------------------------------------------------------------------------------------

    List<String> recentBuyers(int id, Flags f) {
        if (f.recentBounded()) {
            return redis.opsForList().range("recent:" + id, 0, 9);
        }
        // NAIVE: read the whole list and keep 10 in Java. The list grows with every purchase, so this
        // command gets slower and its reply bigger as the sale goes on: a big key that is also hot.
        List<String> all = redis.opsForList().range("recent:" + id, 0, -1);
        return all == null ? List.of() : all.subList(0, Math.min(10, all.size()));
    }

    long countView(int id, Flags f) {
        if (!f.viewsBatched()) {
            Long n = redis.opsForValue().increment("views:" + id);  // NAIVE: one write per view, same key
            return n == null ? 0 : n;
        }
        LongAdder a = pendingViews.computeIfAbsent(id, k -> new LongAdder());
        a.increment();
        return knownViews.getOrDefault(id, 0L) + a.sum();
    }

    /** Batched view counts: one INCRBY per product per second per pod, instead of one INCR per view. */
    @Scheduled(fixedDelay = 1000)
    void flushViews() {
        pendingViews.forEach((id, adder) -> {
            long n = adder.sumThenReset();
            if (n == 0) return;
            try {
                Long total = redis.opsForValue().increment("views:" + id, n);
                if (total != null) knownViews.put(id, total);
            } catch (RuntimeException e) {
                adder.add(n); // try again next second
            }
        });
    }

    private String write(Object o) {
        return json.writeValueAsString(o);
    }
}
