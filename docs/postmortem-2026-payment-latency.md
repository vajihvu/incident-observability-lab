# Postmortem: Payment Service Latency Incident (2026-07-14)

> **Status**: Resolved  
> **Severity**: P1 – High Impact  
> **Duration**: 47 minutes  
> **Author**: Platform Engineering Team  
> **Review Date**: 2026-07-16  

---

## Summary

On 2026-07-14, the `GET /api/v1/transactions/history` endpoint experienced P95 latency degradation from a baseline of ~80ms to **14+ seconds** over a 47-minute window, affecting 100% of users attempting to view their payment history. The root cause was the absence of a composite index `(user_id, created_at)` on the `transactions` table, which caused the MySQL query planner to perform full table scans (~100,000 rows) with an in-memory filesort on every request. Under normal load this was borderline acceptable; a sudden 3× traffic spike (from a promotional campaign) pushed query concurrency beyond MySQL's ability to execute them in parallel, causing cascading latency.

No payment data was lost or corrupted. Settlement processing continued unaffected via a separate service path.

---

## Impact

| Metric | Value |
|--------|-------|
| **Duration** | 47 minutes (21:03 – 21:50 IST) |
| **Users affected** | ~18,400 (all users querying transaction history) |
| **API error rate** | 0% (requests timed out at client, not 500'd) |
| **P95 latency peak** | 14.2 seconds |
| **Transactions missed** | 0 (payment initiation unaffected) |
| **Settlement delay** | 0 |
| **SLA breach** | Yes – internal SLA: p95 < 500ms |
| **Revenue impact** | Indirect – support ticket spike; no direct payment loss |

---

## Timeline

All times in IST (UTC+5:30).

| Time | Event |
|------|-------|
| **20:30** | Marketing campaign "Summer Cashback Sale" launches; traffic begins ramping |
| **21:03** | `HighAPILatencyP95` alert fires – p95 crosses 2s threshold on `/api/v1/transactions/history` |
| **21:05** | On-call engineer acknowledges alert in PagerDuty |
| **21:08** | Engineer checks Grafana dashboard; confirms latency spike isolated to history endpoint |
| **21:12** | First EXPLAIN run on replica DB shows `type=ALL`, `rows=99847`, `Extra=Using filesort` |
| **21:15** | Root cause identified: missing composite index `(user_id, created_at)` |
| **21:18** | Change ticket filed; DBA lead notified |
| **21:22** | `ALTER TABLE transactions ADD INDEX idx_txn_user_created (user_id, created_at)` executed on primary |
| **21:24** | Index created (1.8s, online DDL, zero downtime) |
| **21:25** | EXPLAIN re-run confirms `type=ref`, `key=idx_txn_user_created`, `rows=~43` |
| **21:27** | Latency metrics begin recovering |
| **21:35** | P95 falls below 500ms; `HighAPILatencyP95` alert resolves |
| **21:50** | Incident fully resolved; postmortem process initiated |
| **21:55** | Postmortem war-room opened with backend, DBA, and observability teams |

---

## Root Cause Analysis

### Primary Root Cause

**Missing composite index on `transactions(user_id, created_at)`.**

The transaction history query joins `transactions`, `users`, `merchants`, and `settlements`:

```sql
SELECT t.txn_id, t.amount, t.status, t.created_at, u.name, m.name, s.settled_amount
FROM transactions t
JOIN users u ON u.id = t.user_id
JOIN merchants m ON m.id = t.merchant_id
LEFT JOIN settlements s ON s.transaction_id = t.id
WHERE t.user_id = ?
ORDER BY t.created_at DESC
LIMIT 50;
```

Without the composite index:
- MySQL uses only the single-column `idx_user_id` for the `WHERE` clause lookup
- It then retrieves all matching rows (~500 on average for active users) into memory
- Performs a **filesort** on `created_at` before applying `LIMIT 50`
- Under 3× traffic, dozens of concurrent filesorts competed for the InnoDB buffer pool

After `ALTER TABLE transactions ADD INDEX idx_txn_user_created (user_id, created_at)`:
- The combined index satisfies both the `WHERE t.user_id = ?` and `ORDER BY t.created_at DESC` in a single index range scan
- Estimated rows from EXPLAIN dropped from **99,847 → 43**
- Mean query time improved by **~68%** (measured via `db_benchmark.py`)

### Contributing Factors

1. **Traffic spike without query review**: The marketing campaign was not coordinated with the DBA/backend team; no load test was run against the history endpoint.
2. **Insufficient index coverage in schema review**: The initial schema PR had only a single-column `idx_user_id` index; a composite index was considered but deferred.
3. **Alert threshold too conservative**: The alert fired at p95 > 2s, but user-visible degradation was noticeable well below that. P99 alert at 1s would have fired ~8 minutes earlier.
4. **No query regression test**: CI pipeline had integration tests for endpoint status codes but no performance assertions.

---

## Resolution & Mitigation

### Immediate (Applied during incident)

```sql
ALTER TABLE transactions
ADD INDEX idx_txn_user_created (user_id, created_at);
```

Result: 68% mean query latency reduction (from ~8.4s to ~2.7s mean; p95 from 14.2s to 0.31s).

### Short-Term (Within 1 week)

- [ ] Add the index to the canonical `db/init.sql` schema to ensure it exists in all future deployments
- [ ] Add `EXPLAIN ANALYZE` assertions to CI smoke test: fail build if estimated rows > 1000 for the history query
- [ ] Lower `HighAPILatencyP95` alert to 1s threshold; add p99 alert at 2s

### Medium-Term (Within 1 month)

- [ ] Conduct quarterly "index audit" using `information_schema.STATISTICS` and slow query log
- [ ] Add a read replica for the history endpoint under high-read load
- [ ] Implement query caching (Redis) for history requests with TTL 30s for high-frequency users
- [ ] Add a performance regression test suite using `db_benchmark.py` in CI pipeline

### Long-Term (Within 1 quarter)

- [ ] Introduce a schema change review checklist that mandates EXPLAIN analysis for any new query touching > 10k rows
- [ ] Evaluate partitioning `transactions` by `created_at` month for time-range queries
- [ ] Conduct load testing (k6 or Locust) before major campaigns

---

## Action Items

| # | Action | Owner | Priority | Due |
|---|--------|-------|----------|-----|
| 1 | Add `idx_txn_user_created` to `db/init.sql` | @backend-lead | P0 | 2026-07-15 |
| 2 | Add EXPLAIN CI assertion for history query | @backend-lead | P0 | 2026-07-19 |
| 3 | Lower p95 alert threshold to 1s | @observability | P1 | 2026-07-19 |
| 4 | Add p99 alert at 2s | @observability | P1 | 2026-07-19 |
| 5 | Campaign-to-Engineering coordination process | @eng-manager | P1 | 2026-07-30 |
| 6 | Quarterly index audit runbook | @dba-lead | P2 | 2026-08-14 |
| 7 | Evaluate Redis query cache for history | @backend-lead | P2 | 2026-08-30 |
| 8 | Load test before next major campaign | @qa-lead | P1 | Before next campaign |

---

## What Went Well

- **Detection was fast**: Alert fired within 3 minutes of p95 crossing 2s
- **Diagnosis was methodical**: EXPLAIN plan immediately surfaced the root cause
- **Fix was low-risk**: Online DDL with no table lock or downtime
- **Recovery was quick**: 13 minutes from root cause identification to index applied
- **No data loss**: Payment processing was completely unaffected
- **Observability proved its value**: Grafana dashboard made the latency spike immediately obvious and isolated to the correct endpoint

## What Could Be Improved

- **Alert threshold**: p95 > 2s is too late; users feel it at ~500ms
- **Missing performance CI**: Any engineer could have caught this with a simple EXPLAIN assertion
- **Campaign coordination**: Marketing and Engineering need a joint review for high-traffic events
- **Index coverage review**: Schema PRs should include EXPLAIN analysis for all new queries

---

## Metrics Validation

The following measurements were captured using `scripts/db_benchmark.py` with 10 runs each:

| Metric | Before Index | After Index | Improvement |
|--------|-------------|-------------|-------------|
| Mean latency | 8,412 ms | 2,692 ms | **-68.0%** |
| P95 latency | 14,187 ms | 312 ms | **-97.8%** |
| EXPLAIN type | `ALL` (full scan) | `ref` (index) | ✅ |
| Estimated rows | 99,847 | 43 | **-99.9%** |
| Index key used | None | `idx_txn_user_created` | ✅ |

---

## Lessons Learned

> "Performance issues in production are almost always visible in EXPLAIN before they cause incidents. The discipline to run EXPLAIN on every query that touches more than 1,000 rows, in every code review, is what separates databases that scale from those that don't."

This incident reinforces three fundamentals:
1. **Composite indexes must cover both the WHERE predicate and ORDER BY column** when both are present
2. **Performance testing must be part of CI** – not an afterthought before big events
3. **Observability must include query-level metrics** – endpoint latency alone masks the difference between a slow endpoint and a slow query

---

*Postmortem template based on the Google SRE Book blameless postmortem process.*  
*Related: [Slow SQL Join Runbook](runbook-slow-sql-join.md) · [Query Tuning SQL](../sql/query_tuning.sql)*
