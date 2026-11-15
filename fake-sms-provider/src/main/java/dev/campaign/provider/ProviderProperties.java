package dev.campaign.provider;

import org.springframework.boot.context.properties.ConfigurationProperties;

/**
 * How badly the fake provider behaves. Every value can be overridden with an environment
 * variable, e.g. PROVIDER_RATE_PER_SECOND=80.
 *
 * @param ratePerSecond     messages per second it accepts before answering 429
 * @param burst             how many messages it accepts at once after being idle
 * @param minLatencyMs      fastest response
 * @param maxLatencyMs      slowest response
 * @param failBeforeSendPct % of requests that fail with 500 and were NOT delivered (safe to retry)
 * @param failAfterSendPct  % of requests that fail with 500 but WERE delivered (retrying sends twice)
 */
@ConfigurationProperties(prefix = "provider")
public record ProviderProperties(
        int ratePerSecond,
        int burst,
        int minLatencyMs,
        int maxLatencyMs,
        double failBeforeSendPct,
        double failAfterSendPct) {}
