package dev.campaign.api;

/**
 * One unit of work on the queue: "send this message to recipients fromIndex..toIndex-1".
 * Recipients are generated as user-00000, user-00001, ... so a batch stays a few bytes
 * instead of carrying 100 phone numbers.
 */
public record Batch(String campaignId, int batchNo, int fromIndex, int toIndex, String message) {}
