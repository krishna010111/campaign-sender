package dev.campaign.api;

import java.util.List;
import java.util.Map;

/**
 * Where campaign batches go to wait for a worker. Picked by QUEUE_MODE:
 *
 *   redis (default)  RedisBatchQueue: a Redis list, a processing list per worker, QueueReaper.
 *   sqs              SnsSqsBatchQueue: publish to an SNS topic that fans out to SQS queues.
 *
 * Campaign state (the campaign hash, delivered/failed sets) stays in Redis in both modes.
 */
public interface BatchQueue {

    /** Hands every batch of one campaign to the queue. Throws if any batch could not be queued. */
    void enqueue(String campaignId, List<String> batchDocs);

    /** Queue counters for GET /queue. Always has "waiting"; the rest depends on the mode. */
    Map<String, Long> depth();
}
