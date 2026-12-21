-- Shop schema. Run as the database owner:  psql -v ON_ERROR_STOP=1 -f schema.sql
-- Deliberately missing: an index on orders(customer_id). Scenario 5 adds it.

CREATE EXTENSION IF NOT EXISTS pg_stat_statements;

DROP TABLE IF EXISTS order_items, orders, reviews, products, categories, customers CASCADE;

CREATE TABLE categories (
    id   int PRIMARY KEY,
    name text NOT NULL
);

CREATE TABLE products (
    id          int PRIMARY KEY,
    category_id int NOT NULL REFERENCES categories (id),
    name        text NOT NULL,
    description text NOT NULL,
    price_cents int NOT NULL,
    stock       int NOT NULL CHECK (stock >= 0),
    attributes  jsonb NOT NULL DEFAULT '{}',
    updated_at  timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX products_category_idx ON products (category_id, price_cents);

CREATE TABLE customers (
    id    int PRIMARY KEY,
    name  text NOT NULL,
    email text NOT NULL
);

CREATE TABLE reviews (
    id          bigserial PRIMARY KEY,
    product_id  int NOT NULL,
    customer_id int NOT NULL,
    rating      smallint NOT NULL,
    title       text NOT NULL,
    body        text NOT NULL,
    created_at  timestamptz NOT NULL
);
CREATE INDEX reviews_product_idx ON reviews (product_id, created_at DESC);

CREATE TABLE orders (
    id          bigserial PRIMARY KEY,
    customer_id int NOT NULL,          -- no index: scenario 5
    status      text NOT NULL,
    total_cents int NOT NULL,
    created_at  timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE order_items (
    id          bigserial PRIMARY KEY,
    order_id    bigint NOT NULL,
    product_id  int NOT NULL,
    qty         int NOT NULL,
    price_cents int NOT NULL
);
CREATE INDEX order_items_order_idx ON order_items (order_id);
