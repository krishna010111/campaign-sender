package dev.shop;

import io.micrometer.core.instrument.Counter;
import io.micrometer.core.instrument.MeterRegistry;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.dao.CannotAcquireLockException;
import org.springframework.dao.DataAccessResourceFailureException;
import org.springframework.dao.QueryTimeoutException;
import org.springframework.data.redis.RedisConnectionFailureException;
import org.springframework.data.redis.RedisSystemException;
import org.springframework.http.ResponseEntity;
import org.springframework.jdbc.CannotGetJdbcConnectionException;
import org.springframework.web.bind.annotation.ExceptionHandler;
import org.springframework.web.bind.annotation.RestControllerAdvice;

import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.atomic.AtomicLong;

/**
 * Turns failures into a status code plus an X-Error header naming the cause, so the load generator
 * can count errors by reason (db_pool, db_conn, redis, ...) and you can see WHICH bottleneck hit.
 */
@RestControllerAdvice
public class ErrorAdvice {

    private static final Logger log = LoggerFactory.getLogger(ErrorAdvice.class);
    private final MeterRegistry meters;
    private final Map<String, Counter> counters = new ConcurrentHashMap<>();
    private final Map<String, AtomicLong> lastLogged = new ConcurrentHashMap<>();
    private final Map<String, AtomicLong> suppressed = new ConcurrentHashMap<>();

    public ErrorAdvice(MeterRegistry meters) { this.meters = meters; }

    @ExceptionHandler(Exception.class)
    public ResponseEntity<Map<String, String>> handle(Exception e) {
        String reason = classify(e);
        counters.computeIfAbsent(reason, r -> Counter.builder("shop_errors_total").tag("reason", r).register(meters))
                .increment();
        int status = reason.equals("internal") ? 500 : 503;
        // At most one log line per reason per second (with a count of the ones skipped). During an
        // incident thousands of identical lines per second cost real CPU, on the pods that are
        // already overloaded, and nobody reads them.
        long now = System.currentTimeMillis();
        AtomicLong last = lastLogged.computeIfAbsent(reason, r -> new AtomicLong());
        AtomicLong skipped = suppressed.computeIfAbsent(reason, r -> new AtomicLong());
        long prev = last.get();
        if (now - prev >= 1000 && last.compareAndSet(prev, now)) {
            log.warn("request failed: reason={} (+{} similar in the last second) {}", reason, skipped.getAndSet(0), rootMessage(e));
        } else {
            skipped.incrementAndGet();
        }
        return ResponseEntity.status(status).header("X-Error", reason).body(Map.of("error", reason));
    }

    static String classify(Throwable e) {
        if (e instanceof CheckoutService.PaymentUnavailable p) return p.reason;
        String all = chain(e);
        if (all.contains("Connection is not available, request timed out")) return "db_pool";      // Hikari pool empty
        if (all.contains("too many clients") || all.contains("remaining connection slots")) return "db_conn_limit";
        if (e instanceof CannotGetJdbcConnectionException) return "db_conn";
        if (e instanceof CannotAcquireLockException || all.contains("lock timeout")) return "db_lock";
        if (e instanceof QueryTimeoutException || all.contains("canceling statement due to statement timeout")) return "db_timeout";
        if (e instanceof RedisConnectionFailureException || e instanceof RedisSystemException
                || all.contains("RedisCommandTimeoutException")) return "redis";
        if (e instanceof DataAccessResourceFailureException) return "db_conn";
        if (all.contains("single-flight")) return "singleflight_timeout";
        return "internal";
    }

    private static String chain(Throwable e) {
        StringBuilder sb = new StringBuilder();
        for (Throwable t = e; t != null && sb.length() < 4000; t = t.getCause()) {
            sb.append(t.getClass().getName()).append(": ").append(t.getMessage()).append(" | ");
        }
        return sb.toString();
    }

    private static String rootMessage(Throwable e) {
        Throwable t = e;
        while (t.getCause() != null && t.getCause() != t) t = t.getCause();
        String m = t.getClass().getSimpleName() + ": " + t.getMessage();
        return m.length() > 300 ? m.substring(0, 300) : m;
    }
}
