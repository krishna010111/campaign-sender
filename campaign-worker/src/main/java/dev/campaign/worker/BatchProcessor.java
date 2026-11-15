package dev.campaign.worker;

import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.atomic.AtomicInteger;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import redis.clients.jedis.UnifiedJedis;

/**
 * Sends one batch: one SMS per recipient, `sendConcurrency` at a time.
 *
 * Naive:    send once with no idempotency key. If it fails, log it and move on: the recipient
 *           is neither delivered nor failed, so the campaign never completes.
 * Reliable: skip recipients already delivered (a requeued batch is partly done), send with an
 *           idempotency key, retry 429/5xx with backoff, and record the final outcome in Redis.
 */
final class BatchProcessor implements AutoCloseable {

    private static final Logger log = LoggerFactory.getLogger(BatchProcessor.class);

    record Outcome(int delivered, int skipped, int failed, int dropped) {}

    private enum One { DELIVERED, SKIPPED, FAILED, DROPPED }

    private final WorkerConfig cfg;
    private final UnifiedJedis redis;
    private final SmsClient sms;
    private final ExecutorService pool;

    BatchProcessor(WorkerConfig cfg, UnifiedJedis redis, SmsClient sms) {
        this.cfg = cfg;
        this.redis = redis;
        this.sms = sms;
        this.pool = Executors.newFixedThreadPool(cfg.sendConcurrency());
    }

    Outcome process(Batch batch) throws InterruptedException {
        List<Future<One>> futures = new ArrayList<>();
        for (String recipient : batch.recipients()) {
            futures.add(pool.submit(() -> cfg.reliable()
                    ? sendReliably(batch, recipient)
                    : sendNaively(batch, recipient)));
        }
        AtomicInteger delivered = new AtomicInteger(), skipped = new AtomicInteger(),
                failed = new AtomicInteger(), dropped = new AtomicInteger();
        for (Future<One> f : futures) {
            try {
                switch (f.get()) {
                    case DELIVERED -> delivered.incrementAndGet();
                    case SKIPPED -> skipped.incrementAndGet();
                    case FAILED -> failed.incrementAndGet();
                    case DROPPED -> dropped.incrementAndGet();
                }
            } catch (java.util.concurrent.ExecutionException e) {
                // A bug or a Redis outage. Reliable mode: the batch stays in our processing list
                // (we never ack it), the reaper hands it to someone else once we're gone.
                throw new IllegalStateException("send task crashed for " + batch, e.getCause());
            }
        }
        return new Outcome(delivered.get(), skipped.get(), failed.get(), dropped.get());
    }

    private One sendNaively(Batch batch, String recipient) throws InterruptedException {
        SmsClient.Result r = sms.send(batch.campaignId(), recipient, batch.message(), null);
        if (r instanceof SmsClient.Result.Sent) {
            redis.sadd(RedisKeys.delivered(batch.campaignId()), recipient);
            return One.DELIVERED;
        }
        log.debug("{} {} dropped: {}", batch, recipient, r);
        return One.DROPPED; // nobody will ever retry this recipient
    }

    private One sendReliably(Batch batch, String recipient) throws InterruptedException {
        String deliveredKey = RedisKeys.delivered(batch.campaignId());
        if (redis.sismember(deliveredKey, recipient)) {
            return One.SKIPPED; // sent before this batch was requeued
        }
        // Same key on every attempt and on every worker, so the provider can tell a retry from a
        // new message. Without it, "500 after send" + retry = the person gets the SMS twice.
        String idempotencyKey = batch.campaignId() + ":" + recipient;

        for (int attempt = 0; attempt < cfg.maxAttempts(); attempt++) {
            SmsClient.Result r = sms.send(batch.campaignId(), recipient, batch.message(), idempotencyKey);
            switch (r) {
                case SmsClient.Result.Sent s -> {
                    redis.sadd(deliveredKey, recipient);
                    return One.DELIVERED;
                }
                case SmsClient.Result.Permanent p -> {
                    log.warn("{} {} permanent failure: {}", batch, recipient, p.reason());
                    redis.sadd(RedisKeys.failed(batch.campaignId()), recipient);
                    return One.FAILED;
                }
                case SmsClient.Result.RateLimited rl -> Thread.sleep(Backoff.delayMs(attempt, rl.retryAfterMs()));
                case SmsClient.Result.Retryable rt -> Thread.sleep(Backoff.delayMs(attempt, 0));
            }
        }
        log.warn("{} {} gave up after {} attempts", batch, recipient, cfg.maxAttempts());
        redis.sadd(RedisKeys.failed(batch.campaignId()), recipient);
        return One.FAILED;
    }

    @Override
    public void close() {
        pool.shutdownNow();
    }
}
