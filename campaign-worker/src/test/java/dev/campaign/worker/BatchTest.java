package dev.campaign.worker;

import static org.junit.jupiter.api.Assertions.assertEquals;

import java.util.List;
import org.junit.jupiter.api.Test;

class BatchTest {

    @Test
    void recipientsCoverHalfOpenRange() {
        Batch b = new Batch("c-1", 2, 200, 203, "hi");
        assertEquals(List.of("user-00200", "user-00201", "user-00202"), b.recipients());
    }
}
