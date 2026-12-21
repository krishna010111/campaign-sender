package dev.shop;

import java.util.LinkedHashMap;
import java.util.Map;

/**
 * Runtime switches. Each bottleneck in the lab has a "naive" and a "fixed" value, and the runner
 * flips them while the app keeps running (no redeploy, so nothing else changes between the two halves
 * of an experiment).
 *
 * Flags live in one Redis hash (shop:flags) that every pod reads every 2 seconds, so pods started
 * by the autoscaler in the middle of a test pick up the same settings.
 *
 * The defaults below are the FIXED (healthy) values.
 */
public record Flags(Map<String, String> values) {

    public static final Map<String, String> DEFAULTS;

    static {
        Map<String, String> d = new LinkedHashMap<>();
        // --- scenario 1: hot key -------------------------------------------------------------
        d.put("localCache", "true");        // per-pod Caffeine cache in front of Redis
        d.put("localCacheMs", "1000");      // how long a pod serves its own copy
        d.put("recentMode", "bounded");     // bounded: LRANGE 0 9 + LTRIM; all: LRANGE 0 -1 (big, growing key)
        d.put("viewsMode", "batched");      // batched: count in memory, INCRBY once a second; perRequest: INCR every view
        // --- scenario 2: cache stampede ------------------------------------------------------
        d.put("cacheTtlSec", "30");         // logical TTL of a product page in Redis
        d.put("ttlJitter", "true");         // +-20% so keys don't all expire together
        d.put("singleFlight", "true");      // one rebuild per key per pod, others wait for it
        d.put("staleWhileRevalidate", "true"); // serve the old copy while one request rebuilds
        // --- scenario 3: connection pool -----------------------------------------------------
        d.put("dbPoolSize", "8");           // Hikari max connections PER POD
        d.put("dbConnTimeoutMs", "1000");   // how long a request waits for a connection
        // --- scenario 4: lock contention -----------------------------------------------------
        d.put("inventoryMode", "atomic");   // atomic: conditional UPDATE; lock: SELECT ... FOR UPDATE + payment in the tx
        d.put("paymentLatencyMs", "40");    // how slow the simulated payment provider is right now
        // --- scenario 5: missing index / N+1 -------------------------------------------------
        d.put("ordersQuery", "join");       // join: one query; nplus1: one query per order and per item
        // --- scenario 7: retry storm ---------------------------------------------------------
        d.put("maxInFlight", "0");          // >0: shed load with a fast 503 above this many concurrent requests
        d.put("paymentTimeoutMs", "1000");  // >0: give up on the payment provider after this long (0 = wait forever)
        d.put("paymentMaxConcurrent", "50"); // >0: bulkhead, at most this many payment calls at once per pod
        DEFAULTS = Map.copyOf(d);
    }

    public static Flags defaults() {
        return new Flags(new LinkedHashMap<>(DEFAULTS));
    }

    public static Flags merge(Map<String, String> overrides) {
        Map<String, String> m = new LinkedHashMap<>();
        DEFAULTS.keySet().stream().sorted().forEach(k -> m.put(k, DEFAULTS.get(k)));
        overrides.forEach((k, v) -> { if (DEFAULTS.containsKey(k)) m.put(k, v); });
        return new Flags(m);
    }

    private String s(String k) { return values.getOrDefault(k, DEFAULTS.get(k)); }
    private boolean b(String k) { return Boolean.parseBoolean(s(k)); }
    private int i(String k) {
        try { return Integer.parseInt(s(k).trim()); }
        catch (NumberFormatException e) { return Integer.parseInt(DEFAULTS.get(k)); }
    }

    public boolean localCache() { return b("localCache"); }
    public int localCacheMs() { return Math.max(50, i("localCacheMs")); }
    public boolean recentBounded() { return !"all".equals(s("recentMode")); }
    public boolean viewsBatched() { return !"perRequest".equals(s("viewsMode")); }
    public int cacheTtlSec() { return Math.max(1, i("cacheTtlSec")); }
    public boolean ttlJitter() { return b("ttlJitter"); }
    public boolean singleFlight() { return b("singleFlight"); }
    public boolean staleWhileRevalidate() { return b("staleWhileRevalidate"); }
    public int dbPoolSize() { return Math.max(1, i("dbPoolSize")); }
    public int dbConnTimeoutMs() { return Math.max(250, i("dbConnTimeoutMs")); } // Hikari minimum is 250 ms
    public boolean inventoryLock() { return "lock".equals(s("inventoryMode")); }
    public int paymentLatencyMs() { return Math.max(0, i("paymentLatencyMs")); }
    public boolean ordersNPlusOne() { return "nplus1".equals(s("ordersQuery")); }
    public int maxInFlight() { return Math.max(0, i("maxInFlight")); }
    public int paymentTimeoutMs() { return Math.max(0, i("paymentTimeoutMs")); }
    public int paymentMaxConcurrent() { return Math.max(0, i("paymentMaxConcurrent")); }
}
