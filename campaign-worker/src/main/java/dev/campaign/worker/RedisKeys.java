package dev.campaign.worker;

/** Same keys as campaign-api's RedisKeys. See README.md, "Redis contract". */
final class RedisKeys {
    private RedisKeys() {}

    static final String QUEUE = "queue:jobs";

    static String processing(String workerId) { return "queue:processing:" + workerId; }

    static String alive(String workerId) { return "worker:alive:" + workerId; }

    static String delivered(String campaignId) { return "campaign:" + campaignId + ":delivered"; }

    static String failed(String campaignId) { return "campaign:" + campaignId + ":failed"; }
}
