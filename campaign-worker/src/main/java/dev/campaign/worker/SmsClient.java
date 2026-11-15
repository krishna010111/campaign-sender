package dev.campaign.worker;

import java.io.IOException;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.time.Duration;
import java.util.Map;
import tools.jackson.databind.json.JsonMapper;

/** Calls the provider once and classifies the answer. Retrying is the caller's job. */
final class SmsClient {

    /** What happened, and whether trying again makes sense. */
    sealed interface Result {
        record Sent() implements Result {}
        record RateLimited(long retryAfterMs) implements Result {}
        record Retryable(String reason) implements Result {}  // 5xx, timeout, connection refused
        record Permanent(String reason) implements Result {}  // other 4xx: retrying won't help
    }

    private final HttpClient http = HttpClient.newBuilder()
            .connectTimeout(Duration.ofSeconds(2))
            .build();
    private final JsonMapper json = JsonMapper.builder().build();
    private final URI sendUri;

    SmsClient(String providerUrl) {
        this.sendUri = URI.create(providerUrl + "/send");
    }

    /** @param idempotencyKey null in naive mode */
    Result send(String campaignId, String recipient, String message, String idempotencyKey)
            throws InterruptedException {
        String body = json.writeValueAsString(
                Map.of("campaignId", campaignId, "recipient", recipient, "message", message));
        HttpRequest.Builder req = HttpRequest.newBuilder(sendUri)
                .timeout(Duration.ofSeconds(5))
                .header("Content-Type", "application/json")
                .POST(HttpRequest.BodyPublishers.ofString(body));
        if (idempotencyKey != null) {
            req.header("Idempotency-Key", idempotencyKey);
        }

        HttpResponse<String> resp;
        try {
            resp = http.send(req.build(), HttpResponse.BodyHandlers.ofString());
        } catch (IOException e) {
            // Timeout or connection error: we don't know if it was sent. Same as a 500-after-send.
            return new Result.Retryable(e.getClass().getSimpleName());
        }

        int code = resp.statusCode();
        if (code >= 200 && code < 300) {
            return new Result.Sent();
        }
        if (code == 429) {
            long seconds = resp.headers().firstValueAsLong("Retry-After").orElse(1);
            return new Result.RateLimited(seconds * 1000);
        }
        if (code >= 500) {
            return new Result.Retryable("HTTP " + code);
        }
        return new Result.Permanent("HTTP " + code + " " + resp.body());
    }
}
