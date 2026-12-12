package dev.campaign.worker;

import java.util.concurrent.CountDownLatch;
import java.util.concurrent.Executors;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.TimeUnit;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import redis.clients.jedis.DefaultJedisClientConfig;
import redis.clients.jedis.RedisClient;
import redis.clients.jedis.UnifiedJedis;
import redis.clients.jedis.args.ListDirection;
import redis.clients.jedis.params.SetParams;
import redis.clients.jedis.util.KeyValue;
import tools.jackson.databind.json.JsonMapper;

/**
 * The worker loop. Read this file top to bottom: it is the whole lifecycle of a worker pod.
 *
 *   start -> heartbeat -> [take batch -> send -> ack]* -> SIGTERM -> finish batch -> exit
 */
public final class WorkerMain {

    private static final Logger log = LoggerFactory.getLogger(WorkerMain.class);
    private static final double POLL_TIMEOUT_SECONDS = 2.0;

    private static volatile boolean running = true;

    public static void main(String[] args) throws Exception {
        WorkerConfig cfg = WorkerConfig.fromEnv(System.getenv());
        log.info("worker {} starting in {} mode, queue {}, concurrency {}", cfg.workerId(),
                cfg.reliable() ? "RELIABLE" : "NAIVE", cfg.sqs() ? "SQS" : "REDIS", cfg.sendConcurrency());

        UnifiedJedis redis = RedisClient.builder()
                .hostAndPort(cfg.redisHost(), cfg.redisPort())
                // TLS: the JVM's default trust store already trusts the Amazon CA behind ElastiCache.
                .clientConfig(DefaultJedisClientConfig.builder().ssl(cfg.redisSsl()).build())
                .build();
        JsonMapper json = JsonMapper.builder().build();
        BatchProcessor processor = new BatchProcessor(cfg, redis, new SmsClient(cfg.providerUrl()));
        CountDownLatch stopped = new CountDownLatch(1);

        if (cfg.sqs()) {
            // SQS's visibility timeout replaces the processing list, heartbeat and reaper.
            if (cfg.reliable()) {
                installGracefulShutdown(cfg, stopped);
            }
            long done = 0;
            try {
                done = new SqsWorker(cfg, processor, json).run(() -> running);
            } finally {
                log.info("worker {} stopping after {} batches", cfg.workerId(), done);
                processor.close();
                redis.close();
                stopped.countDown();
            }
            return;
        }

        ScheduledExecutorService heartbeat = null;
        if (cfg.reliable()) {
            // Heartbeat BEFORE taking any batch, so the reaper never sees our processing list
            // without a live heartbeat next to it.
            heartbeat = startHeartbeat(redis, cfg.workerId());
            installGracefulShutdown(cfg, stopped);
        }
        // Naive mode installs nothing: on SIGTERM the JVM exits at once, mid-batch.

        long batches = 0;
        try {
            while (running) {
                String doc;
                String processingKey = RedisKeys.processing(cfg.workerId());
                if (cfg.reliable()) {
                    // Atomically move the batch from the queue into OUR processing list. If we die
                    // now, it is still in Redis, and the reaper will requeue it.
                    doc = redis.blmove(RedisKeys.QUEUE, processingKey,
                            ListDirection.LEFT, ListDirection.RIGHT, POLL_TIMEOUT_SECONDS);
                } else {
                    // Pop it. From this moment the batch exists only in this process's memory.
                    KeyValue<String, String> kv = redis.blpop(POLL_TIMEOUT_SECONDS, RedisKeys.QUEUE);
                    doc = kv == null ? null : kv.getValue();
                }
                if (doc == null) {
                    continue; // queue empty, poll again (and re-check `running`)
                }

                Batch batch = json.readValue(doc, Batch.class);
                long t0 = System.nanoTime();
                BatchProcessor.Outcome o = processor.process(batch);
                if (cfg.reliable()) {
                    redis.lrem(processingKey, 1, doc); // ack: only now is the batch really done
                }
                batches++;
                log.info("batch {} done in {} ms: delivered={} skipped={} failed={} dropped={}",
                        batch, (System.nanoTime() - t0) / 1_000_000,
                        o.delivered(), o.skipped(), o.failed(), o.dropped());
            }
        } finally {
            log.info("worker {} stopping after {} batches", cfg.workerId(), batches);
            processor.close();
            if (heartbeat != null) {
                heartbeat.shutdownNow();
                redis.del(RedisKeys.alive(cfg.workerId()));
            }
            redis.close();
            stopped.countDown();
        }
    }

    private static ScheduledExecutorService startHeartbeat(UnifiedJedis redis, String workerId) {
        redis.set(RedisKeys.alive(workerId), "1", SetParams.setParams().ex(15));
        ScheduledExecutorService ses = Executors.newSingleThreadScheduledExecutor(r -> {
            Thread t = new Thread(r, "heartbeat");
            t.setDaemon(true);
            return t;
        });
        ses.scheduleAtFixedRate(() -> {
            try {
                redis.set(RedisKeys.alive(workerId), "1", SetParams.setParams().ex(15));
            } catch (RuntimeException e) {
                log.warn("heartbeat failed: {}", e.toString());
            }
        }, 5, 5, TimeUnit.SECONDS);
        return ses;
    }

    /**
     * Kubernetes stops a pod by sending SIGTERM, waiting terminationGracePeriodSeconds (30 s by
     * default), then SIGKILL. The JVM runs shutdown hooks on SIGTERM. Ours flips `running` to
     * false and waits for the main loop to finish its current batch and ack it.
     */
    private static void installGracefulShutdown(WorkerConfig cfg, CountDownLatch stopped) {
        Runtime.getRuntime().addShutdownHook(new Thread(() -> {
            log.info("SIGTERM received: finishing current batch (up to {} ms)", cfg.shutdownGraceMs());
            running = false;
            try {
                if (!stopped.await(cfg.shutdownGraceMs(), TimeUnit.MILLISECONDS)) {
                    log.warn("grace period over with a batch unfinished; it will be requeued (reaper or SQS visibility timeout)");
                }
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
            }
        }, "graceful-shutdown"));
    }

    private WorkerMain() {}
}
