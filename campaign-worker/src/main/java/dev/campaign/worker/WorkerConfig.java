package dev.campaign.worker;

import java.util.Map;
import java.util.UUID;

/**
 * All settings come from environment variables, which is how Kubernetes will pass them in.
 *
 * WORKER_MODE=naive    the first version you would write: pop, send once, forget.
 * WORKER_MODE=reliable (default) processing list + heartbeat, retries with backoff,
 *                      idempotency keys, graceful shutdown.
 */
record WorkerConfig(
        String workerId,
        boolean reliable,
        String redisHost,
        int redisPort,
        boolean redisSsl,
        String providerUrl,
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
        String host = env.getOrDefault("HOSTNAME", "local");
        String id = env.getOrDefault("WORKER_ID", host + "-" + UUID.randomUUID().toString().substring(0, 6));
        return new WorkerConfig(
                id,
                mode.equals("reliable"),
                env.getOrDefault("REDIS_HOST", "localhost"),
                Integer.parseInt(env.getOrDefault("REDIS_PORT", "6379")),
                Boolean.parseBoolean(env.getOrDefault("REDIS_SSL", "false")), // true for ElastiCache TLS
                env.getOrDefault("PROVIDER_URL", "http://localhost:8081"),
                Integer.parseInt(env.getOrDefault("SEND_CONCURRENCY", "3")),
                Integer.parseInt(env.getOrDefault("MAX_ATTEMPTS", "6")),
                Long.parseLong(env.getOrDefault("SHUTDOWN_GRACE_MS", "25000")));
    }
}
