package dev.campaign.worker;

import java.util.List;
import java.util.stream.IntStream;

/** Same JSON shape that campaign-api puts on the queue. */
record Batch(String campaignId, int batchNo, int fromIndex, int toIndex, String message) {

    List<String> recipients() {
        return IntStream.range(fromIndex, toIndex).mapToObj(i -> String.format("user-%05d", i)).toList();
    }

    @Override
    public String toString() {
        return campaignId + "#" + batchNo;
    }
}
