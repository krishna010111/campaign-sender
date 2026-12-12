package dev.campaign.api;

import java.util.ArrayList;
import java.util.List;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.data.redis.connection.RedisListCommands.Direction;
import org.springframework.data.redis.core.Cursor;
import org.springframework.data.redis.core.ScanOptions;
import org.springframework.data.redis.core.StringRedisTemplate;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.stereotype.Component;

/**
 * Puts batches back on the queue when the worker holding them died.
 *
 * A reliable worker moves a batch from queue:jobs into its own queue:processing:{workerId}
 * list and keeps worker:alive:{workerId} fresh. If that heartbeat key has expired, the worker
 * is gone (killed pod, deleted node, OOM) and whatever is in its processing list was never
 * finished. We move it back to the FRONT of the queue so it is picked up next.
 *
 * This is a lease: a worker "owns" a batch only while it keeps renewing its heartbeat.
 * A worker that is merely slow (long GC pause) can lose its lease and the batch may then be
 * processed twice. That is why the worker also needs idempotency, not just this reaper.
 *
 * Redis mode only. With QUEUE_MODE=sqs, SQS does this job itself: a received message is hidden
 * for the visibility timeout and comes back if the worker never deletes it.
 */
@Component
@ConditionalOnProperty(name = "queue.mode", havingValue = "redis", matchIfMissing = true)
public class QueueReaper {

    private static final Logger log = LoggerFactory.getLogger(QueueReaper.class);

    private final StringRedisTemplate redis;

    public QueueReaper(StringRedisTemplate redis) {
        this.redis = redis;
    }

    @Scheduled(fixedDelayString = "${reaper.interval-ms:10000}")
    public void reap() {
        List<String> processingKeys = new ArrayList<>();
        try (Cursor<String> keys = redis.scan(ScanOptions.scanOptions()
                .match(RedisKeys.PROCESSING_PREFIX + "*").count(100).build())) {
            keys.forEachRemaining(processingKeys::add);
        }

        for (String key : processingKeys) {
            String workerId = key.substring(RedisKeys.PROCESSING_PREFIX.length());
            if (Boolean.TRUE.equals(redis.hasKey(RedisKeys.ALIVE_PREFIX + workerId))) {
                continue; // worker is alive, its batch is in good hands
            }
            int moved = 0;
            // LMOVE is atomic: each batch is either still in the dead worker's list or back on the
            // queue, never in both and never in neither. Safe even if two API replicas run this.
            while (redis.opsForList().move(key, Direction.RIGHT, RedisKeys.QUEUE, Direction.LEFT) != null) {
                moved++;
            }
            if (moved > 0) {
                log.warn("worker {} is dead: requeued {} unfinished batch(es)", workerId, moved);
            }
        }
    }
}
