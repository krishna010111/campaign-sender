package dev.campaign.worker;

import java.util.concurrent.ThreadLocalRandom;

/**
 * Exponential backoff with "full jitter": wait a random time between 0 and
 * min(cap, base * 2^attempt). The randomness matters: if 3 workers all get a 429 at the same
 * instant and all wait exactly 400 ms, they all retry at the same instant and get 429 again.
 */
final class Backoff {
    static final long BASE_MS = 200;
    static final long CAP_MS = 5_000;

    private Backoff() {}

    /**
     * @param attempt      0 for the first retry, 1 for the second, ...
     * @param retryAfterMs what the server asked for (Retry-After header), or 0 if it said nothing
     */
    static long delayMs(int attempt, long retryAfterMs) {
        long ceiling = Math.min(CAP_MS, BASE_MS << Math.min(attempt, 20));
        long jittered = ThreadLocalRandom.current().nextLong(ceiling + 1);
        // Never retry sooner than the server asked; still add jitter on top so we don't stampede.
        return retryAfterMs > 0 ? retryAfterMs + jittered / 2 : jittered;
    }
}
