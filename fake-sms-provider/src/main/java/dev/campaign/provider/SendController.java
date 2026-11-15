package dev.campaign.provider;

import java.util.LinkedHashMap;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.ThreadLocalRandom;
import java.util.concurrent.atomic.AtomicLong;
import org.springframework.http.ResponseEntity;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestHeader;
import org.springframework.web.bind.annotation.RestController;

/**
 * Pretends to be an SMS gateway. It is deliberately unreliable in the ways real ones are:
 * it rate-limits, it is slow, it sometimes fails, and sometimes it fails AFTER sending,
 * so the caller cannot tell whether the message went out.
 *
 * It also keeps score, which is how you check your worker: every recipient should get the
 * message exactly once. All state is in memory; restarting the provider resets it.
 */
@RestController
public class SendController {

    public record SendRequest(String campaignId, String recipient, String message) {}

    private final ProviderProperties props;
    private final TokenBucket bucket;

    /** "campaignId:recipient" -> how many times that phone received the message. */
    private final Map<String, AtomicLong> deliveriesPerRecipient = new ConcurrentHashMap<>();
    /** Idempotency keys already handled. A repeat key is acknowledged but not sent again. */
    private final Set<String> seenKeys = ConcurrentHashMap.newKeySet();

    private final AtomicLong requests = new AtomicLong();
    private final AtomicLong sent = new AtomicLong();
    private final AtomicLong duplicateDeliveries = new AtomicLong();
    private final AtomicLong dedupedByKey = new AtomicLong();
    private final AtomicLong rejected429 = new AtomicLong();
    private final AtomicLong failedBeforeSend = new AtomicLong();
    private final AtomicLong failedAfterSend = new AtomicLong();

    public SendController(ProviderProperties props) {
        this.props = props;
        this.bucket = new TokenBucket(props.burst(), props.ratePerSecond());
    }

    @PostMapping("/send")
    public ResponseEntity<Map<String, String>> send(
            @RequestHeader(name = "Idempotency-Key", required = false) String idempotencyKey,
            @RequestBody SendRequest req) throws InterruptedException {
        requests.incrementAndGet();

        // 1. Rate limit. Retry-After tells a well-behaved client how long to wait.
        if (!bucket.tryAcquire()) {
            rejected429.incrementAndGet();
            return ResponseEntity.status(429).header("Retry-After", "1")
                    .body(Map.of("error", "rate limit exceeded"));
        }

        // 2. Network + carrier latency.
        ThreadLocalRandom rnd = ThreadLocalRandom.current();
        Thread.sleep(rnd.nextInt(props.minLatencyMs(), props.maxLatencyMs() + 1));

        // 3. Failure before anything was sent: retrying is harmless.
        double roll = rnd.nextDouble(100);
        if (roll < props.failBeforeSendPct()) {
            failedBeforeSend.incrementAndGet();
            return ResponseEntity.status(500).body(Map.of("error", "upstream carrier error"));
        }

        // 4. Idempotency: if we already handled this key, say OK without sending again.
        if (idempotencyKey != null && !seenKeys.add(idempotencyKey)) {
            dedupedByKey.incrementAndGet();
            return ResponseEntity.ok(Map.of("status", "already-sent"));
        }

        // 5. "Deliver" and keep score.
        sent.incrementAndGet();
        long times = deliveriesPerRecipient
                .computeIfAbsent(req.campaignId() + ":" + req.recipient(), k -> new AtomicLong())
                .incrementAndGet();
        if (times > 1) {
            duplicateDeliveries.incrementAndGet(); // a real person just got the same SMS twice
        }

        // 6. Failure after sending: the phone got it, but the client sees an error.
        if (roll < props.failBeforeSendPct() + props.failAfterSendPct()) {
            failedAfterSend.incrementAndGet();
            return ResponseEntity.status(500).body(Map.of("error", "timeout waiting for carrier ack"));
        }
        return ResponseEntity.ok(Map.of("status", "sent"));
    }

    @GetMapping("/stats")
    public Map<String, Object> stats() {
        Map<String, Object> s = new LinkedHashMap<>();
        s.put("requests", requests.get());
        s.put("sent", sent.get());
        s.put("uniqueRecipients", deliveriesPerRecipient.size());
        s.put("duplicateDeliveries", duplicateDeliveries.get());
        s.put("dedupedByKey", dedupedByKey.get());
        s.put("rejected429", rejected429.get());
        s.put("failedBeforeSend", failedBeforeSend.get());
        s.put("failedAfterSend", failedAfterSend.get());
        return s;
    }

    @PostMapping("/stats/reset")
    public Map<String, Object> reset() {
        deliveriesPerRecipient.clear();
        seenKeys.clear();
        for (AtomicLong c : new AtomicLong[] {requests, sent, duplicateDeliveries, dedupedByKey,
                rejected429, failedBeforeSend, failedAfterSend}) {
            c.set(0);
        }
        return stats();
    }
}
