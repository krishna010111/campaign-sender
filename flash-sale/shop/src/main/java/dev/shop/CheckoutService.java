package dev.shop;

import io.micrometer.core.instrument.MeterRegistry;
import io.micrometer.core.instrument.Timer;
import org.springframework.data.redis.core.StringRedisTemplate;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Service;
import org.springframework.transaction.support.TransactionTemplate;

import java.util.List;
import java.util.Map;
import java.util.concurrent.atomic.AtomicInteger;

/**
 * Checkout: take stock, create the order. The flash-sale product is ONE row in products, so every
 * buyer updates the same row.
 *
 * lock (naive):  BEGIN; SELECT ... FOR UPDATE; call the payment provider; UPDATE; INSERT; COMMIT
 *                The row lock is held for the whole payment call (~40 ms), so buyers of the hot
 *                product go through one at a time: at most ~25 checkouts/s, however many pods you add.
 *
 * atomic (fixed): call the payment provider first (no lock held), then
 *                UPDATE products SET stock = stock - ? WHERE id = ? AND stock >= ? RETURNING ...
 *                in a short transaction. The lock lives for ~1-2 ms instead of ~40.
 */
@Service
public class CheckoutService {

    public record Result(String status, Long orderId) {}

    /** The payment provider didn't answer in time, or too many calls to it are already waiting. */
    public static class PaymentUnavailable extends RuntimeException {
        public final String reason;
        // No stack trace: fast-fail paths run thousands of times per second during an incident,
        // and filling in a stack trace is the expensive part of throwing.
        PaymentUnavailable(String reason) { super(reason, null, false, false); this.reason = reason; }
    }

    private final AtomicInteger paymentsInFlight = new AtomicInteger();

    private final JdbcTemplate jdbc;
    private final TransactionTemplate tx;
    private final StringRedisTemplate redis;
    private final FlagsService flags;
    private final Timer payment;

    public CheckoutService(JdbcTemplate jdbc, TransactionTemplate tx, StringRedisTemplate redis,
                           FlagsService flags, MeterRegistry meters) {
        this.jdbc = jdbc;
        this.tx = tx;
        this.redis = redis;
        this.flags = flags;
        this.payment = Timer.builder("shop_payment_seconds").register(meters);
    }

    public Result checkout(int productId, int customerId, int qty) {
        Flags f = flags.current();
        Result r = f.inventoryLock() ? withRowLock(productId, customerId, qty, f) : atomic(productId, customerId, qty, f);
        if ("ok".equals(r.status())) {
            String entry = "c" + customerId + " bought " + qty + " at " + System.currentTimeMillis();
            redis.opsForList().leftPush("recent:" + productId, entry);
            if (f.recentBounded()) redis.opsForList().trim("recent:" + productId, 0, 99);
        }
        return r;
    }

    private Result withRowLock(int productId, int customerId, int qty, Flags f) {
        return tx.execute(status -> {
            List<Map<String, Object>> rows = jdbc.queryForList(
                    "SELECT stock, price_cents FROM products WHERE id = ? FOR UPDATE", productId);
            if (rows.isEmpty()) return new Result("not_found", null);
            int stock = ((Number) rows.get(0).get("stock")).intValue();
            int price = ((Number) rows.get(0).get("price_cents")).intValue();
            if (stock < qty) return new Result("sold_out", null);
            pay(f);  // <-- the mistake: a slow external call while holding the row lock
            jdbc.update("UPDATE products SET stock = stock - ? WHERE id = ?", qty, productId);
            return new Result("ok", insertOrder(customerId, productId, qty, price));
        });
    }

    private Result atomic(int productId, int customerId, int qty, Flags f) {
        pay(f);  // authorize first, holding no database resources (a real shop would void it if sold out)
        return tx.execute(status -> {
            List<Integer> price = jdbc.queryForList(
                    "UPDATE products SET stock = stock - ? WHERE id = ? AND stock >= ? RETURNING price_cents",
                    Integer.class, qty, productId, qty);
            if (price.isEmpty()) return new Result("sold_out", null);
            return new Result("ok", insertOrder(customerId, productId, qty, price.get(0)));
        });
    }

    private long insertOrder(int customerId, int productId, int qty, int price) {
        Long orderId = jdbc.queryForObject(
                "INSERT INTO orders (customer_id, status, total_cents) VALUES (?, 'paid', ?) RETURNING id",
                Long.class, customerId, price * qty);
        jdbc.update("INSERT INTO order_items (order_id, product_id, qty, price_cents) VALUES (?, ?, ?, ?)",
                orderId, productId, qty, price);
        return orderId;
    }

    /**
     * Stand-in for a payment provider's API call. paymentLatencyMs is how slow the provider is right
     * now (the runner raises it to simulate a brownout).
     *
     * Two protections (scenario 7's fix), both off in the naive setting:
     *  - timeout: stop waiting after paymentTimeoutMs, so a slow provider can't hold our threads forever
     *  - bulkhead: at most paymentMaxConcurrent calls at once; the rest fail fast instead of piling up,
     *    which keeps threads free for the product pages that don't need the provider at all
     */
    private void pay(Flags f) {
        int max = f.paymentMaxConcurrent();
        int now = paymentsInFlight.incrementAndGet();
        try {
            if (max > 0 && now > max) throw new PaymentUnavailable("payment_bulkhead");
            int latency = f.paymentLatencyMs();
            int timeout = f.paymentTimeoutMs();
            boolean timesOut = timeout > 0 && latency > timeout;
            long start = System.nanoTime();
            try {
                Thread.sleep(timesOut ? timeout : latency);
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
            }
            payment.record(System.nanoTime() - start, java.util.concurrent.TimeUnit.NANOSECONDS);
            if (timesOut) throw new PaymentUnavailable("payment_timeout");
        } finally {
            paymentsInFlight.decrementAndGet();
        }
    }
}
