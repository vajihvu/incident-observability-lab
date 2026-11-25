# Runbook: Slow SQL Join Latency Incident

**Service**: Digital Payment Service  
**Alert**: `HighAPILatencyP95` · `SlowDatabaseQuery`  
**Severity**: 🔴 Critical  
**Owner**: Backend / DBA On-Call  

---

## Overview

This runbook covers detection, diagnosis, mitigation, and verification for incidents where the `GET /api/v1/transactions/history` endpoint experiences abnormally high latency (P95 > 2 seconds) due to a missing or defeated composite index on the `transactions` table.

---

## Symptom Detection

### Automated Alerts (Prometheus)

| Alert | Expression | Threshold |
|-------|-----------|-----------|
| `HighAPILatencyP95` | `histogram_quantile(0.95, ...)` | > 2s for 1 min |
| `SlowDatabaseQuery` | `histogram_quantile(0.95, db_query_duration_seconds_bucket)` | > 3s for 1 min |

### User-Visible Symptoms

- `/api/v1/transactions/history` responses taking 3–15+ seconds
- Increased 503 timeout errors from upstream API gateway
- Payment history UI loading spinner visible > 3s

---

## Step 1: Confirm the Alert

```bash
# Check current p95 latency
curl -s http://localhost:9090/api/v1/query \
  --data-urlencode 'query=histogram_quantile(0.95, sum(rate(http_request_duration_seconds_bucket[2m])) by (le, endpoint))' \
  | python3 -m json.tool

# Check active fault mode
curl http://localhost:8000/admin/faults

# Check DB query duration metric
curl -s http://localhost:8000/metrics | grep db_query_duration
```

**Expected in healthy state**: p95 < 100ms, DB query < 50ms  
**Incident state**: p95 > 2s, DB query > 3s

---

## Step 2: Grafana Dashboard Check

1. Open **http://localhost:3000** → **Payment Service Health Dashboard**
2. Check panels:
   - **P50/P95/P99 Latency** – should show spike on `/api/v1/transactions/history`
   - **DB Query Duration P95** – `history_slow_unindexed` will be orders of magnitude slower than `history_fast_indexed`
   - **Active Fault Mode** – if `slow_sql_join` shows value=1, fault injection is active

---

## Step 3: EXPLAIN Diagnosis

Connect to MySQL and run the EXPLAIN plan:

```bash
# Docker exec
docker exec -it iol_mysql mysql -u payments_user -ppayments_pass payments_db

# Or direct connection
mysql -h 127.0.0.1 -P 3306 -u payments_user -ppayments_pass payments_db
```

```sql
-- Check existing indexes on transactions table
SHOW INDEX FROM transactions;

-- Run EXPLAIN on the slow query
EXPLAIN
SELECT t.txn_id, t.amount, t.status, t.created_at,
       u.name AS user_name, m.name AS merchant_name
FROM transactions t
JOIN users     u ON u.id = t.user_id
JOIN merchants m ON m.id = t.merchant_id
WHERE t.user_id = 1
ORDER BY t.created_at DESC
LIMIT 50;
```

### Reading the EXPLAIN Output

| Column | Bad (Full Scan) | Good (Index) |
|--------|----------------|--------------|
| `type` | `ALL` | `ref` |
| `key` | `NULL` | `idx_txn_user_created` |
| `rows` | ~100,000 | ~50–200 |
| `Extra` | `Using filesort` | `Using index condition` |

> **Root Cause**: Without a composite index on `(user_id, created_at)`, MySQL performs a full table scan (~100k rows) + filesort on every history query. With a hot-user skew (80% of traffic on top 200 users), this saturates the DB under moderate load.

---

## Step 4: Mitigation

### Option A – Apply the Composite Index (Fix)

```sql
ALTER TABLE transactions
ADD INDEX idx_txn_user_created (user_id, created_at);
```

> On 100k rows this takes ~1–3 seconds. Zero-downtime on MySQL 8.0 (InnoDB online DDL).

Verify:
```sql
SHOW INDEX FROM transactions WHERE Key_name = 'idx_txn_user_created';
-- Expected: 2 rows (user_id at pos 1, created_at at pos 2)
```

### Option B – Clear Fault Injection (Demo environment only)

```bash
curl -X POST http://localhost:8000/admin/faults/none
```

### Option C – Automated via Script

```bash
# Apply index + benchmark improvement
bash scripts/recover_incident.sh --apply-index

# Or PowerShell
.\scripts\run_demo.ps1 -Fault none -ApplyIndex
```

---

## Step 5: Verification

```sql
-- Confirm EXPLAIN now uses the index
EXPLAIN
SELECT t.txn_id, t.amount, t.status, t.created_at,
       u.name, m.name
FROM transactions t
JOIN users u ON u.id = t.user_id
JOIN merchants m ON m.id = t.merchant_id
WHERE t.user_id = 1
ORDER BY t.created_at DESC
LIMIT 50;
-- key should be: idx_txn_user_created
-- type should be: ref
-- rows should be: ~50–200 (not ~100,000)
```

```bash
# Confirm latency returned to baseline
python3 scripts/db_benchmark.py --host localhost --runs 10
# Target: ≥65% mean latency reduction

# Tail app logs for errors
perl scripts/parse_logs.pl --log=logs/app.log --tail=100 --errors-only

# Prometheus metric (wait ~2 min for new scrape)
curl -s http://localhost:9090/api/v1/query \
  --data-urlencode 'query=histogram_quantile(0.95, sum(rate(http_request_duration_seconds_bucket{endpoint="/api/v1/transactions/history"}[2m])) by (le))'
```

**Resolved** when: p95 latency for `/api/v1/transactions/history` returns below 150ms.

---

## Step 6: Escalation

| Condition | Action |
|-----------|--------|
| Index add fails (table lock) | Use `ALTER TABLE ... ALGORITHM=INPLACE, LOCK=NONE` |
| DB query still slow after index | Check query cache, buffer pool, or `ANALYZE TABLE transactions` |
| Latency high on other endpoints | Check for `high_latency` fault or upstream network issue |
| Alert does not resolve in 15 min | Page DBA lead; consider read replica failover |

---

## Related

- [Queue & Log Spike Runbook](runbook-queue-and-log-spike.md)
- [Postmortem: 2026 Payment Latency](postmortem-2026-payment-latency.md)
- [Query Tuning SQL](../sql/query_tuning.sql)
- [DB Benchmark Script](../scripts/db_benchmark.py)
