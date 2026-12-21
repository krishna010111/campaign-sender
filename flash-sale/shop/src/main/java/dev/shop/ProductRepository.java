package dev.shop;

import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Repository;

import java.util.List;
import java.util.Map;

/** Plain SQL, so every query the lab talks about is visible here and in pg_stat_statements. */
@Repository
public class ProductRepository {

    private final JdbcTemplate jdbc;

    public ProductRepository(JdbcTemplate jdbc) { this.jdbc = jdbc; }

    public Map<String, Object> product(int id) {
        List<Map<String, Object>> rows = jdbc.queryForList(
                "SELECT id, category_id, name, description, price_cents, stock, attributes::text AS attributes "
                        + "FROM products WHERE id = ?", id);
        return rows.isEmpty() ? null : rows.get(0);
    }

    /** Rating histogram. For the flash-sale product (tens of thousands of reviews) this is the expensive part. */
    public List<Map<String, Object>> ratingHistogram(int productId) {
        return jdbc.queryForList(
                "SELECT rating, count(*) AS n FROM reviews WHERE product_id = ? GROUP BY rating ORDER BY rating",
                productId);
    }

    public List<Map<String, Object>> latestReviews(int productId, int limit) {
        return jdbc.queryForList(
                "SELECT id, customer_id, rating, title, body, created_at FROM reviews "
                        + "WHERE product_id = ? ORDER BY created_at DESC LIMIT ?", productId, limit);
    }

    public List<Map<String, Object>> related(int categoryId, int productId, int limit) {
        return jdbc.queryForList(
                "SELECT id, name, price_cents FROM products WHERE category_id = ? AND id <> ? "
                        + "ORDER BY price_cents LIMIT ?", categoryId, productId, limit);
    }

    public List<Map<String, Object>> listing(int categoryId, int page) {
        return jdbc.queryForList(
                "SELECT id, name, price_cents, stock FROM products WHERE category_id = ? "
                        + "ORDER BY id LIMIT 20 OFFSET ?", categoryId, Math.max(0, page) * 20);
    }
}
