package dev.campaign.worker;

import java.util.List;
import java.util.concurrent.Executors;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.ScheduledFuture;
import java.util.concurrent.TimeUnit;
import java.util.function.BooleanSupplier;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import software.amazon.awssdk.core.exception.SdkException;
import software.amazon.awssdk.services.sqs.SqsClient;
import software.amazon.awssdk.services.sqs.model.Message;
import software.amazon.awssdk.services.sqs.model.MessageSystemAttributeName;
import software.amazon.awssdk.services.sqs.model.QueueAttributeName;
import tools.jackson.databind.json.JsonMapper;

/**
 * QUEUE_MODE=sqs. The same worker lifecycle as the Redis loop in WorkerMain, with SQS doing the
 * bookkeeping that the processing list, heartbeat and QueueReaper do in Redis mode:
 *
 *   receive   -> SQS hides the message from everyone else for the visibility timeout (a lease)
 *   working   -> we extend the lease every timeout/3 while the batch is still running
 *   done      -> DeleteMessage: only now is the batch gone for good (the "ack")
 *   crash     -> no delete, no extension: the message reappears after the timeout for another worker
 *   5th crash -> SQS moves it to campaign-work-dlq (redrive policy), so one poison batch can't
 *                loop forever
 *
 * Naive mode deletes right after receiving, before sending: kill the pod mid-batch and the
 * rest of that batch is lost, exactly like BLPOP in Redis mode.
 *
 * SQS is at-least-once: a slow worker can lose its lease and the batch is then sent twice.
 * BatchProcessor's delivered-set check and the provider's idempotency key make that harmless.
 */
final class SqsWorker {

    private static final Logger log = LoggerFactory.getLogger(SqsWorker.class);
    private static final int WAIT_SECONDS = 10; // long poll; short enough to notice SIGTERM

    private final WorkerConfig cfg;
    private final BatchProcessor processor;
    private final JsonMapper json;
    private final SqsClient sqs;
    private final int visibilityTimeout;
    private final ScheduledExecutorService extender = Executors.newSingleThreadScheduledExecutor(r -> {
        Thread t = new Thread(r, "visibility-extender");
        t.setDaemon(true);
        return t;
    });

    SqsWorker(WorkerConfig cfg, BatchProcessor processor, JsonMapper json) {
        this.cfg = cfg;
        this.processor = processor;
        this.json = json;
        this.sqs = SqsClient.create(); // region, credentials, endpoint: see SnsSqsBatchQueue in the API
        this.visibilityTimeout = queueVisibilityTimeout();
        log.info("consuming {} (visibility timeout {} s, lease extended every {} s)",
                cfg.sqsQueueUrl(), visibilityTimeout, Math.max(1, visibilityTimeout / 3));
    }

    /**
     * Ask the queue for its visibility timeout instead of trusting a second copy of the number.
     * If the worker extended less often than the queue expects, a long batch would be handed to a
     * second worker while the first is still sending. SQS_VISIBILITY_TIMEOUT is only the fallback.
     */
    private int queueVisibilityTimeout() {
        try {
            String v = sqs.getQueueAttributes(b -> b.queueUrl(cfg.sqsQueueUrl())
                    .attributeNames(QueueAttributeName.VISIBILITY_TIMEOUT)).attributes()
                    .get(QueueAttributeName.VISIBILITY_TIMEOUT);
            return Integer.parseInt(v);
        } catch (RuntimeException e) {
            log.warn("could not read the queue's visibility timeout, using SQS_VISIBILITY_TIMEOUT={}: {}",
                    cfg.visibilityTimeoutSeconds(), e.toString());
            return cfg.visibilityTimeoutSeconds();
        }
    }

    /** Runs until `running` turns false. Returns the number of batches finished. */
    long run(BooleanSupplier running) throws InterruptedException {
        long batches = 0;
        try {
            while (running.getAsBoolean()) {
                List<Message> messages;
                try {
                    messages = sqs.receiveMessage(b -> b
                            .queueUrl(cfg.sqsQueueUrl())
                            .maxNumberOfMessages(1)   // one batch at a time: the lease covers exactly what we hold
                            .waitTimeSeconds(WAIT_SECONDS)
                            .messageSystemAttributeNames(MessageSystemAttributeName.APPROXIMATE_RECEIVE_COUNT))
                            .messages();
                } catch (SdkException e) {
                    // Network blip, throttling, expired keys. Nothing is held yet, so nothing is lost:
                    // wait and poll again instead of crashing the pod. (Expired keys keep failing here;
                    // the log says so every 5 s.)
                    log.warn("receive failed, retrying in 5 s: {}", e.toString());
                    Thread.sleep(5000);
                    continue;
                }
                for (Message m : messages) {
                    if (!running.getAsBoolean() && cfg.reliable()) {
                        // SIGTERM arrived during the long poll. Don't start a batch we may not finish
                        // before SIGKILL: hand it straight back (visible again now, not in 60 s).
                        release(m);
                        continue;
                    }
                    if (handle(m)) {
                        batches++;
                    }
                }
            }
        } finally {
            extender.shutdownNow();
            sqs.close();
        }
        return batches;
    }

    private boolean handle(Message m) throws InterruptedException {
        String receives = m.attributes().getOrDefault(MessageSystemAttributeName.APPROXIMATE_RECEIVE_COUNT, "?");
        if (!cfg.reliable()) {
            delete(m); // naive: gone from SQS before a single SMS is sent
        }
        ScheduledFuture<?> lease = cfg.reliable() ? extendWhileWorking(m) : null;
        try {
            Batch batch = json.readValue(m.body(), Batch.class);
            long t0 = System.nanoTime();
            BatchProcessor.Outcome o = processor.process(batch);
            if (lease != null) {
                lease.cancel(false);
            }
            if (cfg.reliable()) {
                delete(m); // the ack
            }
            log.info("batch {} done in {} ms (receive #{}): delivered={} skipped={} failed={} dropped={}",
                    batch, (System.nanoTime() - t0) / 1_000_000, receives,
                    o.delivered(), o.skipped(), o.failed(), o.dropped());
            return true;
        } catch (RuntimeException e) {
            // Bad JSON, Redis down, a bug. Don't delete: SQS hands the message out again after the
            // visibility timeout, and to the dead-letter queue after the 5th receive.
            if (lease != null) {
                lease.cancel(false);
            }
            log.error("message {} failed on receive #{}; SQS will redeliver it (dead-letter queue after the 5th): {}",
                    m.messageId(), receives, e.toString());
            return false;
        }
    }

    private ScheduledFuture<?> extendWhileWorking(Message m) {
        int timeout = visibilityTimeout;
        long every = Math.max(1, timeout / 3);
        return extender.scheduleAtFixedRate(() -> {
            try {
                sqs.changeMessageVisibility(b -> b.queueUrl(cfg.sqsQueueUrl())
                        .receiptHandle(m.receiptHandle()).visibilityTimeout(timeout));
            } catch (RuntimeException e) {
                log.warn("could not extend the lease on {}: {}", m.messageId(), e.toString());
            }
        }, every, every, TimeUnit.SECONDS);
    }

    private void release(Message m) {
        try {
            sqs.changeMessageVisibility(b -> b.queueUrl(cfg.sqsQueueUrl())
                    .receiptHandle(m.receiptHandle()).visibilityTimeout(0));
            log.info("shutting down: released message {} back to the queue", m.messageId());
        } catch (RuntimeException e) {
            log.warn("could not release {}; it comes back after the visibility timeout: {}", m.messageId(), e.toString());
        }
    }

    private void delete(Message m) {
        sqs.deleteMessage(b -> b.queueUrl(cfg.sqsQueueUrl()).receiptHandle(m.receiptHandle()));
    }
}
