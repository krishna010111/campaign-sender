package dev.campaign.api;

import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.data.redis.core.Cursor;
import org.springframework.data.redis.core.ScanOptions;
import org.springframework.data.redis.core.StringRedisTemplate;
import org.springframework.stereotype.Component;

/** QUEUE_MODE=redis (default): the queue is the Redis list queue:jobs. See QueueReaper. */
@Component
@ConditionalOnProperty(name = "queue.mode", havingValue = "redis", matchIfMissing = true)
public class RedisBatchQueue implements BatchQueue {

    private final StringRedisTemplate redis;

    public RedisBatchQueue(StringRedisTemplate redis) {
        this.redis = redis;
    }

    @Override
    public void enqueue(String campaignId, List<String> batchDocs) {
        // One RPUSH with all batches = one round trip to Redis instead of one per batch.
        redis.opsForList().rightPushAll(RedisKeys.QUEUE, batchDocs);
    }

    @Override
    public Map<String, Long> depth() {
        long waiting = size(redis.opsForList().size(RedisKeys.QUEUE));
        long processing = 0;
        try (Cursor<String> keys = redis.scan(ScanOptions.scanOptions()
                .match(RedisKeys.PROCESSING_PREFIX + "*").count(100).build())) {
            while (keys.hasNext()) {
                processing += size(redis.opsForList().size(keys.next()));
            }
        }
        long alive = 0;
        try (Cursor<String> keys = redis.scan(ScanOptions.scanOptions()
                .match(RedisKeys.ALIVE_PREFIX + "*").count(100).build())) {
            while (keys.hasNext()) {
                keys.next();
                alive++;
            }
        }
        Map<String, Long> out = new LinkedHashMap<>();
        out.put("waiting", waiting);
        out.put("processing", processing);
        out.put("workersAlive", alive);
        return out;
    }

    private static long size(Long n) {
        return n == null ? 0 : n;
    }
}
