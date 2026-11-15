package dev.campaign.worker;

import static org.junit.jupiter.api.Assertions.assertTrue;

import org.junit.jupiter.api.Test;

class BackoffTest {

    @Test
    void growsExponentiallyUpToCap() {
        for (int attempt = 0; attempt < 30; attempt++) {
            long ceiling = Math.min(Backoff.CAP_MS, Backoff.BASE_MS << Math.min(attempt, 20));
            for (int i = 0; i < 1000; i++) {
                long d = Backoff.delayMs(attempt, 0);
                assertTrue(d >= 0 && d <= ceiling, "attempt " + attempt + " gave " + d);
            }
        }
    }

    @Test
    void neverSoonerThanRetryAfter() {
        for (int i = 0; i < 1000; i++) {
            assertTrue(Backoff.delayMs(0, 1000) >= 1000);
        }
    }
}
