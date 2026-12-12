package dev.campaign.worker;

import java.util.Map;
import java.util.UUID;

/**
 * All settings come from environment variables, which is how Kubernetes will pass them in.
 *
 * WORKER_MODE=naive    the first version you would write: pop, send once, forget.
 * WORKER_MODE=reliable (default) processing list + heartbeat, retries with backoff,
 *                      idempotency keys, graceful shutdown.
 *
 * QUEUE_MODE=redis     (default) batches come from the Redis list queue:jobs.
 * QUEUE_MODE=sqs       batches come from SQS_QUEUE_URL (SNS fan-out, infra/40-queue). Redis still
 *                      holds the delivered/failed sets.
 */
record WorkerConfig(
        String workerId,
        boolean reliable,
        String redisHost,
        int redisPort,
        boolean redisSsl,
        String providerUrl,
        boolean sqs,
        String sqsQueueUrl,
        int visibilityTimeoutSeconds,
        int sendConcurrency,
        int maxAttempts,
        long shutdownGraceMs) {

    static WorkerConfig fromEnv(Map<String, String> env) {
        String mode = env.getOrDefault("WORKER_MODE", "reliable");
        if (!mode.equals("naive") && !mode.equals("reliable")) {
            throw new IllegalArgumentException("WORKER_MODE must be naive or reliable, got " + mode);
        }
        // In Kubernetes HOSTNAME is the pod name. The random suffix keeps IDs unique even if a
        // pod restarts with the same name, so a restarted worker never "owns" a dead one's batch.
        String queueMode = env.getOrDefault("QUEUE_MODE", "redis");
        if (!queueMode.equals("redis") && !queueMode.equals("sqs")) {
            throw new IllegalArgumentException("QUEUE_MODE must be redis or sqs, got " + queueMode);
        }
        String sqsUrl = env.getOrDefault("SQS_QUEUE_URL", "");
        if (queueMode.equals("sqs") && sqsUrl.isBlank()) {
            throw new IllegalArgumentException("QUEUE_MODE=sqs needs SQS_QUEUE_URL");
        }
        String host = env.getOrDefault("HOSTNAME", "local");
        String id = env.getOrDefault("WORKER_ID", host + "-" + UUID.randomUUID().toString().substring(0, 6));
        return new WorkerConfig(
                id,
                mode.equals("reliable"),
                env.getOrDefault("REDIS_HOST", "localhost"),
                Integer.parseInt(env.getOrDefault("REDIS_PORT", "6379")),
                Boolean.parseBoolean(env.getOrDefault("REDIS_SSL", "false")), // true for ElastiCache TLS
                env.getOrDefault("PROVIDER_URL", "http://localhost:8081"),
                queueMode.equals("sqs"),
                sqsUrl,
                // Fallback only: the worker reads the real value from the queue at start-up.
                Integer.parseInt(env.getOrDefault("SQS_VISIBILITY_TIMEOUT", "60")),
                Integer.parseInt(env.getOrDefault("SEND_CONCURRENCY", "3")),
                Integer.parseInt(env.getOrDefault("MAX_ATTEMPTS", "6")),
                Long.parseLong(env.getOrDefault("SHUTDOWN_GRACE_MS", "25000")));
    }
}
