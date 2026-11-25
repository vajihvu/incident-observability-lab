-- =============================================================================
-- query_tuning.sql – EXPLAIN Analysis & Index Tuning for Transaction History
-- =============================================================================
-- Run these statements in order to reproduce the before/after EXPLAIN analysis.
-- Compatible with MySQL 8.0.
-- =============================================================================

USE payments_db;

-- ─────────────────────────────────────────────────────────────────────────────
-- SECTION 1: Baseline – Full Table Scan (no composite index)
-- ─────────────────────────────────────────────────────────────────────────────

-- 1a. Confirm the index does NOT exist yet
SELECT INDEX_NAME, COLUMN_NAME, SEQ_IN_INDEX
FROM information_schema.STATISTICS
WHERE TABLE_SCHEMA = 'payments_db'
  AND TABLE_NAME   = 'transactions'
ORDER BY INDEX_NAME, SEQ_IN_INDEX;

-- 1b. EXPLAIN the slow query (expect: type=ref or ALL on user_id; no order-by index)
EXPLAIN
SELECT
    t.txn_id,
    t.amount,
    t.currency,
    t.status,
    t.created_at,
    u.name        AS user_name,
    u.email       AS user_email,
    m.name        AS merchant_name,
    m.category    AS merchant_category,
    s.settled_amount,
    s.settlement_date
FROM transactions t
JOIN users     u  ON u.id = t.user_id
JOIN merchants m  ON m.id = t.merchant_id
LEFT JOIN settlements s ON s.transaction_id = t.id
WHERE t.user_id = 1
ORDER BY t.created_at DESC
LIMIT 50;

-- 1c. Extended EXPLAIN with FORMAT=JSON (richer cost estimates)
EXPLAIN FORMAT=JSON
SELECT
    t.txn_id, t.amount, t.status, t.created_at,
    u.name AS user_name, m.name AS merchant_name
FROM transactions t
JOIN users     u  ON u.id = t.user_id
JOIN merchants m  ON m.id = t.merchant_id
WHERE t.user_id = 1
ORDER BY t.created_at DESC
LIMIT 50;

-- 1d. EXPLAIN ANALYZE (MySQL 8.0.18+ – actual execution stats)
EXPLAIN ANALYZE
SELECT
    t.txn_id, t.amount, t.status, t.created_at,
    u.name AS user_name, m.name AS merchant_name
FROM transactions t
JOIN users     u  ON u.id = t.user_id
JOIN merchants m  ON m.id = t.merchant_id
WHERE t.user_id = 1
ORDER BY t.created_at DESC
LIMIT 50;

-- ─────────────────────────────────────────────────────────────────────────────
-- SECTION 2: Add Composite Index
-- ─────────────────────────────────────────────────────────────────────────────
-- (user_id, created_at): supports the WHERE + ORDER BY in one index scan
-- ─────────────────────────────────────────────────────────────────────────────

ALTER TABLE transactions
ADD INDEX idx_txn_user_created (user_id, created_at);

-- Verify index was created
SHOW INDEX FROM transactions;

-- ─────────────────────────────────────────────────────────────────────────────
-- SECTION 3: Post-Index EXPLAIN (expect: type=ref, key=idx_txn_user_created)
-- ─────────────────────────────────────────────────────────────────────────────

EXPLAIN
SELECT
    t.txn_id,
    t.amount,
    t.currency,
    t.status,
    t.created_at,
    u.name        AS user_name,
    u.email       AS user_email,
    m.name        AS merchant_name,
    m.category    AS merchant_category,
    s.settled_amount,
    s.settlement_date
FROM transactions t
JOIN users     u  ON u.id = t.user_id
JOIN merchants m  ON m.id = t.merchant_id
LEFT JOIN settlements s ON s.transaction_id = t.id
WHERE t.user_id = 1
ORDER BY t.created_at DESC
LIMIT 50;

EXPLAIN FORMAT=JSON
SELECT
    t.txn_id, t.amount, t.status, t.created_at,
    u.name AS user_name, m.name AS merchant_name
FROM transactions t
JOIN users     u  ON u.id = t.user_id
JOIN merchants m  ON m.id = t.merchant_id
WHERE t.user_id = 1
ORDER BY t.created_at DESC
LIMIT 50;

EXPLAIN ANALYZE
SELECT
    t.txn_id, t.amount, t.status, t.created_at,
    u.name AS user_name, m.name AS merchant_name
FROM transactions t
JOIN users     u  ON u.id = t.user_id
JOIN merchants m  ON m.id = t.merchant_id
WHERE t.user_id = 1
ORDER BY t.created_at DESC
LIMIT 50;

-- ─────────────────────────────────────────────────────────────────────────────
-- SECTION 4: Additional tuning queries
-- ─────────────────────────────────────────────────────────────────────────────

-- 4a. Settlements index on (transaction_id) for the LEFT JOIN
EXPLAIN
SELECT s.settled_amount, s.settlement_date
FROM settlements s
WHERE s.transaction_id IN (SELECT id FROM transactions WHERE user_id = 1 LIMIT 50);

-- 4b. Settlement analytics query (merchant + date range)
EXPLAIN
SELECT
    m.name,
    SUM(s.settled_amount) AS total_settled,
    COUNT(*) AS settlement_count
FROM settlements s
JOIN merchants m ON m.id = s.merchant_id
WHERE s.settlement_date BETWEEN CURDATE() - INTERVAL 30 DAY AND CURDATE()
  AND s.status = 'SETTLED'
GROUP BY m.id, m.name
ORDER BY total_settled DESC
LIMIT 20;

-- 4c. Hot-user analysis (skewed distribution)
SELECT
    t.user_id,
    COUNT(*) AS txn_count,
    SUM(t.amount) AS total_amount,
    MIN(t.created_at) AS first_txn,
    MAX(t.created_at) AS last_txn
FROM transactions t
WHERE t.status = 'COMPLETED'
GROUP BY t.user_id
ORDER BY txn_count DESC
LIMIT 20;

-- 4d. Table statistics summary
SELECT
    table_name,
    table_rows,
    ROUND(data_length / 1024 / 1024, 2)  AS data_mb,
    ROUND(index_length / 1024 / 1024, 2) AS index_mb
FROM information_schema.TABLES
WHERE table_schema = 'payments_db'
ORDER BY table_rows DESC;
