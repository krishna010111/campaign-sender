package dev.shop;

import org.springframework.beans.factory.annotation.Value;
import org.springframework.http.HttpStatus;
import org.springframework.http.MediaType;
import org.springframework.http.ResponseEntity;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.PutMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestHeader;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;

import java.util.List;
import java.util.Map;

@RestController
public class ShopController {

    public record CheckoutRequest(int productId, int customerId, Integer qty) {}

    private final ProductService products;
    private final CheckoutService checkout;
    private final OrderService orders;
    private final FlagsService flags;
    private final String adminToken;

    public ShopController(ProductService products, CheckoutService checkout, OrderService orders,
                          FlagsService flags, @Value("${shop.admin-token}") String adminToken) {
        this.products = products;
        this.checkout = checkout;
        this.orders = orders;
        this.flags = flags;
        this.adminToken = adminToken;
    }

    @GetMapping(value = "/api/products/{id}", produces = MediaType.APPLICATION_JSON_VALUE)
    public ResponseEntity<String> product(@PathVariable int id) {
        String page = products.productPage(id);
        return page == null ? ResponseEntity.notFound().build() : ResponseEntity.ok(page);
    }

    @GetMapping(value = "/api/products", produces = MediaType.APPLICATION_JSON_VALUE)
    public String listing(@RequestParam(defaultValue = "1") int category, @RequestParam(defaultValue = "0") int page) {
        return products.listing(category, page);
    }

    @PostMapping("/api/checkout")
    public ResponseEntity<CheckoutService.Result> checkout(@RequestBody CheckoutRequest req) {
        int qty = req.qty() == null ? 1 : Math.max(1, req.qty());
        CheckoutService.Result r = checkout.checkout(req.productId(), req.customerId(), qty);
        HttpStatus status = switch (r.status()) {
            case "ok" -> HttpStatus.OK;
            case "sold_out" -> HttpStatus.CONFLICT;
            default -> HttpStatus.NOT_FOUND;
        };
        return ResponseEntity.status(status).body(r);
    }

    @GetMapping("/api/orders")
    public List<Map<String, Object>> orders(@RequestParam int customerId) {
        return orders.ordersOf(customerId);
    }

    @GetMapping("/admin/flags")
    public Map<String, String> getFlags() {
        return flags.current().values();
    }

    @PutMapping("/admin/flags")
    public ResponseEntity<Map<String, String>> putFlags(@RequestHeader(value = "X-Admin-Token", required = false) String token,
                                                        @RequestBody Map<String, String> changes) {
        if (!adminToken.equals(token)) return ResponseEntity.status(HttpStatus.FORBIDDEN).build();
        flags.put(changes);
        return ResponseEntity.ok(flags.current().values());
    }
}
