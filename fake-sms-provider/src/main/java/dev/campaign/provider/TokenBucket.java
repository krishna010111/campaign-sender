package dev.campaign.provider;

import java.util.function.LongSupplier;

/**
 * The classic rate limiter. The bucket holds up to `capacity` tokens and refills at
 * `ratePerSecond`. Each request takes one token; no token means 429 Too Many Requests.
 * Real SMS and email providers (Twilio, SES, ...) enforce limits like this per account.
 */
public class TokenBucket {

    private final double capacity;
    private final double tokensPerNano;
    private final LongSupplier clock;
    private double tokens;
    private long lastRefill;

    public TokenBucket(int capacity, int ratePerSecond) {
        this(capacity, ratePerSecond, System::nanoTime);
    }

    TokenBucket(int capacity, int ratePerSecond, LongSupplier clock) {
        this.capacity = capacity;
        this.tokensPerNano = ratePerSecond / 1_000_000_000.0;
        this.clock = clock;
        this.tokens = capacity;
        this.lastRefill = clock.getAsLong();
    }

    public synchronized boolean tryAcquire() {
        long now = clock.getAsLong();
        tokens = Math.min(capacity, tokens + (now - lastRefill) * tokensPerNano);
        lastRefill = now;
        if (tokens >= 1) {
            tokens -= 1;
            return true;
        }
        return false;
    }
}
