package dev.campaign.provider;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.util.concurrent.atomic.AtomicLong;
import org.junit.jupiter.api.Test;

class TokenBucketTest {

    private final AtomicLong now = new AtomicLong(0);
    private final TokenBucket bucket = new TokenBucket(40, 40, now::get);

    @Test
    void burstThenReject() {
        int ok = 0;
        for (int i = 0; i < 100; i++) {
            if (bucket.tryAcquire()) ok++;
        }
        assertEquals(40, ok, "a full bucket allows exactly `burst` requests at once");
        assertFalse(bucket.tryAcquire());
    }

    @Test
    void refillsAtRate() {
        while (bucket.tryAcquire()) { /* drain */ }
        now.addAndGet(250_000_000L); // 0.25 s at 40/s = 10 tokens
        int ok = 0;
        while (bucket.tryAcquire()) ok++;
        assertEquals(10, ok);
    }

    @Test
    void neverExceedsCapacity() {
        now.addAndGet(60_000_000_000L); // idle for a minute
        int ok = 0;
        while (bucket.tryAcquire()) ok++;
        assertTrue(ok <= 40);
    }
}
