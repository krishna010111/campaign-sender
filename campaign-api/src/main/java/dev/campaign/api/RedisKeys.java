package dev.campaign.api;

/**
 * Every Redis key the system uses. The worker has the same list in its own RedisKeys class;
 * README.md ("Redis contract") is the single description of both.
 */
public final class RedisKeys {
    private RedisKeys() {}

    /** List of batch JSON documents waiting to be picked up. KEDA scales workers on its length. */
    public static final String QUEUE = "queue:jobs";

    /** One list per live worker holding the batch it is working on right now. */
    public static final String PROCESSING_PREFIX = "queue:processing:";

    /** String with a 15 s TTL that a worker refreshes every 5 s. Missing = worker is dead. */
    public static final String ALIVE_PREFIX = "worker:alive:";

    /** Hash: message, total, batchSize, batches, createdAt. */
    public static String campaign(String id) { return "campaign:" + id; }

    /** Set of recipient IDs that the provider confirmed. */
    public static String delivered(String id) { return "campaign:" + id + ":delivered"; }

    /** Set of recipient IDs that still failed after every retry. */
    public static String failed(String id) { return "campaign:" + id + ":failed"; }
}
