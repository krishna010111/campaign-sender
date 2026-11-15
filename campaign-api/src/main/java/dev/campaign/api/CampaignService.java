package dev.campaign.api;

import java.time.Instant;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.data.redis.core.Cursor;
import org.springframework.data.redis.core.ScanOptions;
import org.springframework.data.redis.core.StringRedisTemplate;
import org.springframework.stereotype.Service;
import tools.jackson.databind.json.JsonMapper;

@Service
public class CampaignService {

    private static final Logger log = LoggerFactory.getLogger(CampaignService.class);

    public record Status(String id, String state, long total, long delivered, long failed,
                         long batches, String createdAt) {}

    private final StringRedisTemplate redis;
    private final JsonMapper json;

    public CampaignService(StringRedisTemplate redis, JsonMapper json) {
        this.redis = redis;
        this.json = json;
    }

    /** Saves the campaign, then splits the audience into batches and appends them to the queue. */
    public String create(String message, int audienceSize, int batchSize) {
        String id = "c-" + UUID.randomUUID().toString().substring(0, 8);
        int batches = (audienceSize + batchSize - 1) / batchSize; // round up

        redis.opsForHash().putAll(RedisKeys.campaign(id), Map.of(
                "message", message,
                "total", String.valueOf(audienceSize),
                "batchSize", String.valueOf(batchSize),
                "batches", String.valueOf(batches),
                "createdAt", Instant.now().toString()));

        List<String> docs = new ArrayList<>(batches);
        for (int b = 0; b < batches; b++) {
            int from = b * batchSize;
            int to = Math.min(from + batchSize, audienceSize);
            docs.add(json.writeValueAsString(new Batch(id, b, from, to, message)));
        }
        // One RPUSH with all batches = one round trip to Redis instead of `batches` round trips.
        redis.opsForList().rightPushAll(RedisKeys.QUEUE, docs);

        log.info("campaign {} created: {} recipients in {} batches of {}", id, audienceSize, batches, batchSize);
        return id;
    }

    public Status status(String id) {
        Map<Object, Object> h = redis.opsForHash().entries(RedisKeys.campaign(id));
        if (h.isEmpty()) {
            return null;
        }
        long total = Long.parseLong((String) h.get("total"));
        long delivered = size(redis.opsForSet().size(RedisKeys.delivered(id)));
        long failed = size(redis.opsForSet().size(RedisKeys.failed(id)));

        String state;
        if (delivered + failed >= total) {
            state = "COMPLETED";
        } else if (delivered + failed == 0) {
            state = "QUEUED";
        } else {
            state = "SENDING";
        }
        return new Status(id, state, total, delivered, failed,
                Long.parseLong((String) h.get("batches")), (String) h.get("createdAt"));
    }

    public Map<String, Long> queueDepth() {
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
