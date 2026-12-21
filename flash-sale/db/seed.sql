-- Seed data: 1,000 products in 20 categories, 50k customers, 420k reviews, 400k past orders.
-- Product 1 is the flash-sale product: 150k reviews (so its page is expensive to build: the
-- rating histogram aggregates all of them) and lots of stock.
-- Takes ~30-60 s on a t3.medium.  psql -v ON_ERROR_STOP=1 -f seed.sql

DO $$ BEGIN PERFORM setseed(0.42); END $$;  -- same data every lab

INSERT INTO categories (id, name)
SELECT g, 'Category ' || g FROM generate_series(1, 20) g;

INSERT INTO products (id, category_id, name, description, price_cents, stock, attributes)
SELECT g,
       1 + (g % 20),
       CASE WHEN g = 1 THEN 'FLASH SALE: Noise-cancelling headphones' ELSE 'Product ' || g END,
       repeat('A sturdy, well reviewed item. ', 8),
       499 + (random() * 50000)::int,
       CASE WHEN g = 1 THEN 500000 ELSE 10000 END,
       jsonb_build_object('color', (ARRAY['black','white','blue','red'])[1 + g % 4],
                          'weight_g', 100 + g % 900,
                          'tags', jsonb_build_array('tag' || (g % 7), 'tag' || (g % 11)))
FROM generate_series(1, 1000) g;

INSERT INTO customers (id, name, email)
SELECT g, 'Customer ' || g, 'customer' || g || '@example.com' FROM generate_series(1, 50000) g;

-- 150k reviews for the flash product, 270k spread over the others.
INSERT INTO reviews (product_id, customer_id, rating, title, body, created_at)
SELECT CASE WHEN g <= 150000 THEN 1 ELSE 2 + (random() * 998)::int END,
       1 + (random() * 49999)::int,
       1 + (random() * 4)::int,
       'Review title ' || g,
       repeat(md5(g::text), 4),
       now() - (random() * interval '700 days')
FROM generate_series(1, 420000) g;

INSERT INTO orders (customer_id, status, total_cents, created_at)
SELECT 1 + (random() * 49999)::int, 'paid', 1000 + (random() * 20000)::int,
       now() - (random() * interval '700 days')
FROM generate_series(1, 400000) g;

-- 1 or 2 items per order.
INSERT INTO order_items (order_id, product_id, qty, price_cents)
SELECT o.id, 2 + (random() * 998)::int, 1, 999 FROM orders o;
INSERT INTO order_items (order_id, product_id, qty, price_cents)
SELECT o.id, 2 + (random() * 998)::int, 1, 1999 FROM orders o WHERE o.id % 2 = 0;

VACUUM ANALYZE categories, products, customers, reviews, orders, order_items;
