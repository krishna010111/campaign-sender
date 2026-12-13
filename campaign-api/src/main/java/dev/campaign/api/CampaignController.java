package dev.campaign.api;

import jakarta.validation.Valid;
import jakarta.validation.constraints.Max;
import jakarta.validation.constraints.Min;
import jakarta.validation.constraints.NotBlank;
import jakarta.validation.constraints.Size;
import java.util.Map;
import org.springframework.http.HttpStatus;
import org.springframework.http.ResponseEntity;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RestController;

@RestController
public class CampaignController {

    public record CreateCampaign(
            // 1600 chars = 10 SMS segments. Also keeps 10 batches under SNS PublishBatch's 256 KiB.
            @NotBlank @Size(max = 1600) String message,
            @Min(1) @Max(100_000) int audienceSize,
            @Min(1) @Max(1_000) Integer batchSize) {}

    private final CampaignService service;

    public CampaignController(CampaignService service) {
        this.service = service;
    }

    @PostMapping("/campaigns")
    public ResponseEntity<CampaignService.Status> create(@Valid @RequestBody CreateCampaign req) {
        int batchSize = req.batchSize() == null ? 100 : req.batchSize();
        String id = service.create(req.message(), req.audienceSize(), batchSize);
        return ResponseEntity.status(HttpStatus.ACCEPTED).body(service.status(id));
    }

    @GetMapping("/campaigns/{id}")
    public ResponseEntity<CampaignService.Status> get(@PathVariable String id) {
        CampaignService.Status status = service.status(id);
        return status == null ? ResponseEntity.notFound().build() : ResponseEntity.ok(status);
    }

    /** What KEDA will look at later (waiting), plus what is in flight and who is alive. */
    @GetMapping("/queue")
    public Map<String, Long> queue() {
        return service.queueDepth();
    }
}
