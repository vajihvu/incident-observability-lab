-- ============================================================
-- Digital Payment Service – Database Initialisation
-- MySQL 8.0 | ~100,000+ rows of realistic synthetic data
-- ============================================================

SET NAMES utf8mb4;
SET time_zone = '+00:00';
SET foreign_key_checks = 0;
SET sql_mode = 'NO_ENGINE_SUBSTITUTION';

CREATE DATABASE IF NOT EXISTS payments_db CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
USE payments_db;

-- ─────────────────────────────────────────────
-- TABLE: users
-- ─────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS users (
  id           INT UNSIGNED NOT NULL AUTO_INCREMENT,
  name         VARCHAR(100) NOT NULL,
  email        VARCHAR(150) NOT NULL,
  phone        VARCHAR(15)  NOT NULL,
  city         VARCHAR(60)  NOT NULL,
  kyc_status   ENUM('PENDING','VERIFIED','REJECTED') NOT NULL DEFAULT 'PENDING',
  wallet_limit DECIMAL(12,2) NOT NULL DEFAULT 10000.00,
  created_at   DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
  PRIMARY KEY (id),
  UNIQUE KEY uq_email (email),
  KEY idx_city (city),
  KEY idx_kyc_status (kyc_status)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- ─────────────────────────────────────────────
-- TABLE: merchants
-- ─────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS merchants (
  id              INT UNSIGNED NOT NULL AUTO_INCREMENT,
  name            VARCHAR(120) NOT NULL,
  category        VARCHAR(60)  NOT NULL,
  city            VARCHAR(60)  NOT NULL,
  settlement_cycle ENUM('T+1','T+2','T+3') NOT NULL DEFAULT 'T+1',
  mdr_rate         DECIMAL(5,4) NOT NULL DEFAULT 0.0180,
  active           TINYINT(1) NOT NULL DEFAULT 1,
  created_at       DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
  PRIMARY KEY (id),
  KEY idx_category (category),
  KEY idx_city_active (city, active)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- ─────────────────────────────────────────────
-- TABLE: transactions
-- (intentionally starts WITHOUT composite index – added later in benchmark)
-- ─────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS transactions (
  id           BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
  txn_id       VARCHAR(36)    NOT NULL,
  user_id      INT UNSIGNED   NOT NULL,
  merchant_id  INT UNSIGNED   NOT NULL,
  amount       DECIMAL(12,2)  NOT NULL,
  currency     VARCHAR(3)     NOT NULL DEFAULT 'INR',
  status       ENUM('PENDING','COMPLETED','FAILED','REFUNDED') NOT NULL DEFAULT 'PENDING',
  reference_id VARCHAR(64)    NOT NULL,
  created_at   DATETIME       NOT NULL DEFAULT CURRENT_TIMESTAMP,
  updated_at   DATETIME       NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
  PRIMARY KEY (id),
  UNIQUE KEY uq_txn_id (txn_id),
  -- NOTE: NO (user_id, created_at) composite index yet – benchmark adds it
  KEY idx_merchant_id (merchant_id),
  KEY idx_status (status)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- ─────────────────────────────────────────────
-- TABLE: settlements
-- ─────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS settlements (
  id               BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
  transaction_id   BIGINT UNSIGNED NOT NULL,
  merchant_id      INT UNSIGNED NOT NULL,
  settled_amount   DECIMAL(12,2) NOT NULL,
  mdr_deducted     DECIMAL(12,2) NOT NULL DEFAULT 0.00,
  settlement_date  DATE NOT NULL,
  status           ENUM('PENDING','SETTLED','FAILED') NOT NULL DEFAULT 'PENDING',
  batch_id         VARCHAR(36),
  created_at       DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
  PRIMARY KEY (id),
  KEY idx_transaction_id (transaction_id),
  KEY idx_merchant_settlement (merchant_id, settlement_date),
  KEY idx_status_date (status, settlement_date)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- ─────────────────────────────────────────────
-- TABLE: audit_logs
-- ─────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS audit_logs (
  id           BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
  entity_type  VARCHAR(50)  NOT NULL,
  entity_id    VARCHAR(64)  NOT NULL,
  action       VARCHAR(80)  NOT NULL,
  actor_id     INT UNSIGNED,
  details      JSON,
  ip_address   VARCHAR(45),
  created_at   DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
  PRIMARY KEY (id),
  KEY idx_entity (entity_type, entity_id),
  KEY idx_actor (actor_id),
  KEY idx_created_at (created_at)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- ─────────────────────────────────────────────
-- STORED PROCEDURE: seed_data
-- Generates ~100,000+ rows efficiently
-- ─────────────────────────────────────────────
DELIMITER $$

DROP PROCEDURE IF EXISTS seed_data$$

CREATE PROCEDURE seed_data()
BEGIN
  DECLARE i INT DEFAULT 1;
  DECLARE j INT DEFAULT 1;
  DECLARE txn_count INT DEFAULT 0;
  DECLARE uid INT;
  DECLARE mid INT;
  DECLARE txn_uuid VARCHAR(36);
  DECLARE amt DECIMAL(12,2);
  DECLARE stat ENUM('PENDING','COMPLETED','FAILED','REFUNDED');
  DECLARE sdate DATE;

  -- Cities pool
  DECLARE cities_arr VARCHAR(500) DEFAULT 'Mumbai,Delhi,Bangalore,Hyderabad,Chennai,Pune,Kolkata,Ahmedabad,Jaipur,Surat';
  -- Merchant categories
  DECLARE cats_arr VARCHAR(300) DEFAULT 'Food,Groceries,Electronics,Apparel,Travel,Healthcare,Education,Utilities,Entertainment,Gaming';
  -- Name prefixes/suffixes for variety
  DECLARE name_prefixes VARCHAR(500) DEFAULT 'Aarav,Vivaan,Aditya,Vihaan,Arjun,Sai,Reyansh,Ayaan,Krishna,Ishaan,Ananya,Diya,Saanvi,Aadhya,Priya,Meera,Riya,Tanvi,Kavya,Sneha';

  -- ── 1. Insert 2,000 users ─────────────────
  SET i = 1;
  WHILE i <= 2000 DO
    SET uid = i;
    INSERT IGNORE INTO users (id, name, email, phone, city, kyc_status, wallet_limit, created_at)
    VALUES (
      uid,
      CONCAT(ELT(1 + (i MOD 20), 'Aarav','Vivaan','Aditya','Vihaan','Arjun','Sai','Reyansh','Ayaan','Krishna','Ishaan','Ananya','Diya','Saanvi','Aadhya','Priya','Meera','Riya','Tanvi','Kavya','Sneha'), '_', i),
      CONCAT('user', i, '@payments-lab.com'),
      CONCAT('9', LPAD(FLOOR(100000000 + RAND() * 899999999), 9, '0')),
      ELT(1 + (i MOD 10), 'Mumbai','Delhi','Bangalore','Hyderabad','Chennai','Pune','Kolkata','Ahmedabad','Jaipur','Surat'),
      ELT(1 + (i MOD 3), 'VERIFIED','VERIFIED','PENDING'),
      ROUND(5000 + RAND() * 95000, 2),
      DATE_SUB(NOW(), INTERVAL FLOOR(RAND() * 730) DAY)
    );
    SET i = i + 1;
  END WHILE;

  -- ── 2. Insert 500 merchants ───────────────
  SET j = 1;
  WHILE j <= 500 DO
    INSERT IGNORE INTO merchants (id, name, category, city, settlement_cycle, mdr_rate, active, created_at)
    VALUES (
      j,
      CONCAT(ELT(1 + (j MOD 10), 'Food','Groceries','Electronics','Apparel','Travel','Healthcare','Education','Utilities','Entertainment','Gaming'), '_Merchant_', j),
      ELT(1 + (j MOD 10), 'Food','Groceries','Electronics','Apparel','Travel','Healthcare','Education','Utilities','Entertainment','Gaming'),
      ELT(1 + (j MOD 10), 'Mumbai','Delhi','Bangalore','Hyderabad','Chennai','Pune','Kolkata','Ahmedabad','Jaipur','Surat'),
      ELT(1 + (j MOD 3), 'T+1','T+1','T+2'),
      ROUND(0.0100 + RAND() * 0.0200, 4),
      IF(j MOD 20 = 0, 0, 1),
      DATE_SUB(NOW(), INTERVAL FLOOR(RAND() * 1095) DAY)
    );
    SET j = j + 1;
  END WHILE;

  -- ── 3. Insert 100,000 transactions ────────
  -- Skewed: 80% of transactions from top 200 users (hot users)
  SET i = 1;
  WHILE i <= 100000 DO
    -- Hot user skew: 80% from users 1-200
    IF (i MOD 5) != 0 THEN
      SET uid = FLOOR(1 + RAND() * 200);
    ELSE
      SET uid = FLOOR(1 + RAND() * 2000);
    END IF;

    -- Hot merchant skew: 70% to top 50 merchants
    IF (i MOD 3) != 0 THEN
      SET mid = FLOOR(1 + RAND() * 50);
    ELSE
      SET mid = FLOOR(1 + RAND() * 500);
    END IF;

    SET txn_uuid = UUID();

    -- Amount distribution: mostly small, occasional large (realistic long-tail)
    IF (i MOD 100) = 0 THEN
      SET amt = ROUND(10000 + RAND() * 90000, 2);  -- large
    ELSEIF (i MOD 20) = 0 THEN
      SET amt = ROUND(1000 + RAND() * 9000, 2);    -- medium
    ELSE
      SET amt = ROUND(10 + RAND() * 990, 2);        -- small
    END IF;

    -- Status distribution: ~92% COMPLETED, ~5% FAILED, ~2% PENDING, ~1% REFUNDED
    SET stat = ELT(
      1 + FLOOR(RAND() * 100) MOD 100,
      IF(FLOOR(RAND() * 100) < 92, 'COMPLETED',
         IF(FLOOR(RAND() * 100) < 71, 'FAILED',
            IF(FLOOR(RAND() * 100) < 66, 'PENDING', 'REFUNDED')))
    );
    -- Simpler deterministic approach
    SET stat = CASE
      WHEN (i MOD 100) < 92 THEN 'COMPLETED'
      WHEN (i MOD 100) < 97 THEN 'FAILED'
      WHEN (i MOD 100) < 99 THEN 'PENDING'
      ELSE 'REFUNDED'
    END;

    INSERT INTO transactions (txn_id, user_id, merchant_id, amount, currency, status, reference_id, created_at, updated_at)
    VALUES (
      txn_uuid,
      uid,
      mid,
      amt,
      'INR',
      stat,
      CONCAT('REF', LPAD(i, 10, '0')),
      DATE_SUB(NOW(), INTERVAL FLOOR(RAND() * 365) DAY + INTERVAL FLOOR(RAND() * 86400) SECOND),
      DATE_SUB(NOW(), INTERVAL FLOOR(RAND() * 300) DAY)
    );

    -- Insert settlement for COMPLETED transactions
    IF stat = 'COMPLETED' THEN
      SET sdate = DATE(DATE_SUB(NOW(), INTERVAL FLOOR(RAND() * 300) DAY));
      INSERT INTO settlements (transaction_id, merchant_id, settled_amount, mdr_deducted, settlement_date, status, batch_id)
      SELECT
        LAST_INSERT_ID(),
        mid,
        ROUND(amt * 0.982, 2),
        ROUND(amt * 0.018, 2),
        sdate,
        'SETTLED',
        UUID()
      ;
    END IF;

    SET i = i + 1;
  END WHILE;

  -- ── 4. Insert ~50,000 audit_logs ──────────
  SET i = 1;
  WHILE i <= 50000 DO
    INSERT INTO audit_logs (entity_type, entity_id, action, actor_id, details, ip_address, created_at)
    SELECT
      ELT(1 + (i MOD 3), 'transaction','user','merchant'),
      CAST(FLOOR(1 + RAND() * 100000) AS CHAR),
      ELT(1 + (i MOD 6), 'PAYMENT_INITIATED','PAYMENT_COMPLETED','PAYMENT_FAILED','USER_REGISTERED','KYC_VERIFIED','SETTLEMENT_PROCESSED'),
      FLOOR(1 + RAND() * 2000),
      JSON_OBJECT('source', ELT(1 + (i MOD 4), 'app','web','api','sdk'), 'amount', ROUND(RAND() * 10000, 2)),
      CONCAT(FLOOR(RAND()*255),'.',FLOOR(RAND()*255),'.',FLOOR(RAND()*255),'.',FLOOR(RAND()*255)),
      DATE_SUB(NOW(), INTERVAL FLOOR(RAND() * 365) DAY)
    ;
    SET i = i + 1;
  END WHILE;

END$$

DELIMITER ;

-- Execute the seed procedure
CALL seed_data();
DROP PROCEDURE IF EXISTS seed_data;

-- ─────────────────────────────────────────────
-- Verify row counts
-- ─────────────────────────────────────────────
SELECT 'users'        AS tbl, COUNT(*) AS rows FROM users
UNION ALL
SELECT 'merchants'    AS tbl, COUNT(*) AS rows FROM merchants
UNION ALL
SELECT 'transactions' AS tbl, COUNT(*) AS rows FROM transactions
UNION ALL
SELECT 'settlements'  AS tbl, COUNT(*) AS rows FROM settlements
UNION ALL
SELECT 'audit_logs'   AS tbl, COUNT(*) AS rows FROM audit_logs;

SET foreign_key_checks = 1;
