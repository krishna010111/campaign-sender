package dev.campaign.api;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.stereotype.Component;
import software.amazon.awssdk.services.sns.SnsClient;
import software.amazon.awssdk.services.sns.model.MessageAttributeValue;
import software.amazon.awssdk.services.sns.model.PublishBatchRequestEntry;
import software.amazon.awssdk.services.sns.model.PublishBatchResponse;
import software.amazon.awssdk.services.sqs.SqsClient;
import software.amazon.awssdk.services.sqs.model.QueueAttributeName;

/**
 * QUEUE_MODE=sqs: publish each batch to the SNS topic; SNS copies it to every subscribed queue
 * (campaign-work for the workers, campaign-audit as a record). See infra/40-queue.
 *
 * Credentials come from the SDK's default chain, in this order of what we use:
 *   AWS_ROLE_ARN + AWS_WEB_IDENTITY_TOKEN_FILE   IRSA: injected by EKS into pods whose service
 *                                                account has the role annotation (needs sts)
 *   AWS_ACCESS_KEY_ID + AWS_SECRET_ACCESS_KEY    the lab keys from the Secret (naive way)
 * Region from AWS_REGION. AWS_ENDPOINT_URL points both clients at a local emulator in tests.
 */
@Component
@ConditionalOnProperty(name = "queue.mode", havingValue = "sqs")
public class SnsSqsBatchQueue implements BatchQueue, AutoCloseable {

    private static final Logger log = LoggerFactory.getLogger(SnsSqsBatchQueue.class);
    private static final int SNS_BATCH_LIMIT = 10; // PublishBatch takes at most 10 messages

    private final SnsClient sns;
    private final SqsClient sqs;
    private final String topicArn;
    private final String workQueueUrl;
    private final String dlqUrl;
    private final String auditQueueUrl;

    public SnsSqsBatchQueue(@Value("${queue.sqs.topic-arn}") String topicArn,
                            @Value("${queue.sqs.work-queue-url}") String workQueueUrl,
                            @Value("${queue.sqs.dlq-url:}") String dlqUrl,
                            @Value("${queue.sqs.audit-queue-url:}") String auditQueueUrl) {
        if (topicArn.isBlank() || workQueueUrl.isBlank()) {
            throw new IllegalStateException("QUEUE_MODE=sqs needs SNS_TOPIC_ARN and SQS_QUEUE_URL");
        }
        this.sns = SnsClient.create();
        this.sqs = SqsClient.create();
        this.topicArn = topicArn;
        this.workQueueUrl = workQueueUrl;
        this.dlqUrl = dlqUrl;
        this.auditQueueUrl = auditQueueUrl;
        log.info("queue mode sqs: publishing to {}", topicArn);
    }

    @Override
    public void enqueue(String campaignId, List<String> batchDocs) {
        MessageAttributeValue campaign = MessageAttributeValue.builder()
                .dataType("String").stringValue(campaignId).build();
        for (int from = 0; from < batchDocs.size(); from += SNS_BATCH_LIMIT) {
            List<PublishBatchRequestEntry> entries = new ArrayList<>();
            for (int i = from; i < Math.min(from + SNS_BATCH_LIMIT, batchDocs.size()); i++) {
                entries.add(PublishBatchRequestEntry.builder()
                        .id("b" + i)                       // unique within this call only
                        .message(batchDocs.get(i))
                        // Travels with the message; a subscription filter policy could route on it.
                        .messageAttributes(Map.of("campaignId", campaign))
                        .build());
            }
            publishWithOneRetry(entries);
        }
    }

    /**
     * PublishBatch can succeed for some entries and fail for others (throttling, for example):
     * the call itself returns 200. Retry the failed ones once, then give up loudly. Batches that
     * did go out stay out; the worker skips recipients already delivered, so a client retrying
     * the whole campaign would create a new campaign rather than duplicate SMS for this one.
     */
    private void publishWithOneRetry(List<PublishBatchRequestEntry> entries) {
        PublishBatchResponse r = sns.publishBatch(b -> b.topicArn(topicArn).publishBatchRequestEntries(entries));
        if (r.failed().isEmpty()) {
            return;
        }
        List<String> failedIds = r.failed().stream().map(f -> f.id()).toList();
        log.warn("SNS rejected {} of {} batches, retrying once: {}", failedIds.size(), entries.size(), r.failed());
        List<PublishBatchRequestEntry> again = entries.stream().filter(e -> failedIds.contains(e.id())).toList();
        PublishBatchResponse r2 = sns.publishBatch(b -> b.topicArn(topicArn).publishBatchRequestEntries(again));
        if (!r2.failed().isEmpty()) {
            throw new IllegalStateException("SNS rejected " + r2.failed().size() + " batches: " + r2.failed());
        }
    }

    @Override
    public Map<String, Long> depth() {
        Map<QueueAttributeName, String> work = attributes(workQueueUrl);
        Map<String, Long> out = new LinkedHashMap<>();
        // Visible = waiting for a worker. NotVisible = received by a worker, not yet deleted.
        out.put("waiting", num(work, QueueAttributeName.APPROXIMATE_NUMBER_OF_MESSAGES));
        out.put("processing", num(work, QueueAttributeName.APPROXIMATE_NUMBER_OF_MESSAGES_NOT_VISIBLE));
        if (!dlqUrl.isBlank()) {
            out.put("deadLetter", num(attributes(dlqUrl), QueueAttributeName.APPROXIMATE_NUMBER_OF_MESSAGES));
        }
        if (!auditQueueUrl.isBlank()) {
            out.put("audit", num(attributes(auditQueueUrl), QueueAttributeName.APPROXIMATE_NUMBER_OF_MESSAGES));
        }
        return out;
    }

    private Map<QueueAttributeName, String> attributes(String url) {
        return sqs.getQueueAttributes(b -> b.queueUrl(url).attributeNames(
                QueueAttributeName.APPROXIMATE_NUMBER_OF_MESSAGES,
                QueueAttributeName.APPROXIMATE_NUMBER_OF_MESSAGES_NOT_VISIBLE)).attributes();
    }

    private static long num(Map<QueueAttributeName, String> attrs, QueueAttributeName name) {
        String v = attrs.get(name);
        return v == null ? 0 : Long.parseLong(v);
    }

    @Override
    public void close() {
        sns.close();
        sqs.close();
    }
}
