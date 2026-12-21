package dev.shop;

import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Service;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * "My orders" page: the page everyone opens right after a flash sale.
 *
 * nplus1 (naive): 1 query for the orders, then 1 per order for its items, then 1 per item for the
 * product name. 20 orders with 2 items = 61 round trips. And orders.customer_id has NO index at
 * first, so the first query reads the whole orders table (hundreds of thousands of rows).
 *
 * join (fixed): one query, and the runner creates the missing index.
 */
@Service
public class OrderService {

    private final JdbcTemplate jdbc;
    private final FlagsService flags;

    public OrderService(JdbcTemplate jdbc, FlagsService flags) {
        this.jdbc = jdbc;
        this.flags = flags;
    }

    public List<Map<String, Object>> ordersOf(int customerId) {
        return flags.current().ordersNPlusOne() ? nPlusOne(customerId) : joined(customerId);
    }

    private List<Map<String, Object>> nPlusOne(int customerId) {
        List<Map<String, Object>> orders = jdbc.queryForList(
                "SELECT id, status, total_cents, created_at FROM orders WHERE customer_id = ? "
                        + "ORDER BY created_at DESC LIMIT 20", customerId);
        List<Map<String, Object>> out = new ArrayList<>();
        for (Map<String, Object> o : orders) {
            Map<String, Object> order = new LinkedHashMap<>(o);
            List<Map<String, Object>> items = new ArrayList<>();
            for (Map<String, Object> i : jdbc.queryForList(
                    "SELECT product_id, qty, price_cents FROM order_items WHERE order_id = ?", o.get("id"))) {
                Map<String, Object> item = new LinkedHashMap<>(i);
                item.put("name", jdbc.queryForObject("SELECT name FROM products WHERE id = ?", String.class,
                        i.get("product_id")));
                items.add(item);
            }
            order.put("items", items);
            out.add(order);
        }
        return out;
    }

    private List<Map<String, Object>> joined(int customerId) {
        List<Map<String, Object>> rows = jdbc.queryForList(
                "SELECT o.id, o.status, o.total_cents, o.created_at, i.product_id, i.qty, i.price_cents, p.name "
                        + "FROM (SELECT id, status, total_cents, created_at FROM orders WHERE customer_id = ? "
                        + "      ORDER BY created_at DESC LIMIT 20) o "
                        + "JOIN order_items i ON i.order_id = o.id "
                        + "JOIN products p ON p.id = i.product_id "
                        + "ORDER BY o.created_at DESC, o.id", customerId);
        Map<Object, Map<String, Object>> byOrder = new LinkedHashMap<>();
        for (Map<String, Object> r : rows) {
            Map<String, Object> order = byOrder.computeIfAbsent(r.get("id"), k -> {
                Map<String, Object> m = new LinkedHashMap<>();
                m.put("id", r.get("id"));
                m.put("status", r.get("status"));
                m.put("total_cents", r.get("total_cents"));
                m.put("created_at", r.get("created_at"));
                m.put("items", new ArrayList<Map<String, Object>>());
                return m;
            });
            @SuppressWarnings("unchecked")
            List<Map<String, Object>> items = (List<Map<String, Object>>) order.get("items");
            Map<String, Object> item = new LinkedHashMap<>();
            item.put("product_id", r.get("product_id"));
            item.put("qty", r.get("qty"));
            item.put("price_cents", r.get("price_cents"));
            item.put("name", r.get("name"));
            items.add(item);
        }
        return new ArrayList<>(byOrder.values());
    }
}
