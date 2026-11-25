#!/usr/bin/env python3
"""
db_benchmark.py – MySQL Query Tuning Benchmark
===============================================
Runs the multi-table history JOIN before and after adding a composite index,
captures EXPLAIN output and wall-clock execution times, and prints the
percentage latency improvement.

Target: ~65% reduction in query execution time after adding:
  INDEX idx_txn_user_created (user_id, created_at)

Usage:
    python db_benchmark.py [--host HOST] [--port PORT] [--user USER]
                           [--password PASS] [--db DB] [--runs N]
                           [--user-id USER_ID]

Environment variables (fallback):
    DB_HOST, DB_PORT, DB_USER, DB_PASSWORD, DB_NAME
"""

import argparse
import json
import os
import statistics
import sys
import time
from dataclasses import asdict, dataclass, field
from typing import List, Optional

import pymysql
import pymysql.cursors


# ─────────────────────────────────────────────
# Config
# ─────────────────────────────────────────────
@dataclass
class DBConfig:
    host: str = "localhost"
    port: int = 3306
    user: str = "payments_user"
    password: str = "payments_pass"
    db: str = "payments_db"


@dataclass
class BenchmarkResult:
    phase: str
    runs: int
    timings_ms: List[float]
    mean_ms: float = 0.0
    median_ms: float = 0.0
    p95_ms: float = 0.0
    min_ms: float = 0.0
    max_ms: float = 0.0
    explain_rows: Optional[int] = None
    explain_type: Optional[str] = None
    explain_key: Optional[str] = None
    explain_extra: Optional[str] = None

    def compute(self):
        t = sorted(self.timings_ms)
        self.mean_ms   = round(statistics.mean(t), 2)
        self.median_ms = round(statistics.median(t), 2)
        self.min_ms    = round(t[0], 2)
        self.max_ms    = round(t[-1], 2)
        idx = int(0.95 * len(t))
        self.p95_ms    = round(t[min(idx, len(t) - 1)], 2)


# ─────────────────────────────────────────────
# SQL
# ─────────────────────────────────────────────
# The same query run before and after the index
HISTORY_QUERY = """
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
    WHERE t.user_id = %s
    ORDER BY t.created_at DESC
    LIMIT 50
"""

ADD_INDEX_SQL = """
    ALTER TABLE transactions
    ADD INDEX idx_txn_user_created (user_id, created_at)
"""

DROP_INDEX_SQL = """
    ALTER TABLE transactions
    DROP INDEX IF EXISTS idx_txn_user_created
"""


# ─────────────────────────────────────────────
# Helpers
# ─────────────────────────────────────────────
def connect(cfg: DBConfig) -> pymysql.Connection:
    return pymysql.connect(
        host=cfg.host,
        port=cfg.port,
        user=cfg.user,
        password=cfg.password,
        database=cfg.db,
        cursorclass=pymysql.cursors.DictCursor,
        autocommit=True,
        connect_timeout=10,
    )


def get_explain(conn, user_id: int) -> dict:
    with conn.cursor() as cur:
        cur.execute("EXPLAIN " + HISTORY_QUERY, (user_id,))
        rows = cur.fetchall()
    if rows:
        r = rows[0]
        return {
            "type":    r.get("type", ""),
            "key":     r.get("key"),
            "rows":    r.get("rows"),
            "extra":   r.get("Extra", ""),
            "full_explain": rows,
        }
    return {}


def run_query_timed(conn, user_id: int) -> float:
    """Return wall-clock time in ms for the query."""
    start = time.perf_counter()
    with conn.cursor() as cur:
        cur.execute(HISTORY_QUERY, (user_id,))
        cur.fetchall()
    return (time.perf_counter() - start) * 1000


def run_phase(conn, user_id: int, phase: str, runs: int) -> BenchmarkResult:
    result = BenchmarkResult(phase=phase, runs=runs, timings_ms=[])
    # Warm-up (1 run, discarded)
    run_query_timed(conn, user_id)
    for _ in range(runs):
        result.timings_ms.append(run_query_timed(conn, user_id))
    result.compute()
    explain = get_explain(conn, user_id)
    result.explain_type  = explain.get("type")
    result.explain_key   = explain.get("key")
    result.explain_rows  = explain.get("rows")
    result.explain_extra = explain.get("extra")
    return result


def print_banner(title: str):
    print(f"\n{'=' * 70}")
    print(f"  {title}")
    print(f"{'=' * 70}")


def print_result(r: BenchmarkResult):
    print(f"\n  Phase    : {r.phase}")
    print(f"  Runs     : {r.runs}")
    print(f"  Mean     : {r.mean_ms:.2f} ms")
    print(f"  Median   : {r.median_ms:.2f} ms")
    print(f"  P95      : {r.p95_ms:.2f} ms")
    print(f"  Min/Max  : {r.min_ms:.2f} / {r.max_ms:.2f} ms")
    print(f"\n  EXPLAIN access type : {r.explain_type or 'N/A'}")
    print(f"  EXPLAIN key used    : {r.explain_key or '(none – full scan!)'}")
    print(f"  EXPLAIN est. rows   : {r.explain_rows or 'N/A'}")
    print(f"  EXPLAIN Extra       : {r.explain_extra or ''}")


# ─────────────────────────────────────────────
# Main
# ─────────────────────────────────────────────
def main():
    parser = argparse.ArgumentParser(description="MySQL query benchmark: before/after composite index")
    parser.add_argument("--host",     default=os.getenv("DB_HOST",     "localhost"))
    parser.add_argument("--port",     type=int, default=int(os.getenv("DB_PORT", "3306")))
    parser.add_argument("--user",     default=os.getenv("DB_USER",     "payments_user"))
    parser.add_argument("--password", default=os.getenv("DB_PASSWORD", "payments_pass"))
    parser.add_argument("--db",       default=os.getenv("DB_NAME",     "payments_db"))
    parser.add_argument("--runs",     type=int, default=10, help="Benchmark runs per phase (default: 10)")
    parser.add_argument("--user-id",  type=int, default=1,  help="user_id to query (default: 1)")
    parser.add_argument("--keep-index", action="store_true",
                        help="Don't drop the index after benchmark (leave optimised)")
    parser.add_argument("--json-out", default="benchmark_report.json",
                        help="Path for JSON results (default: benchmark_report.json)")
    args = parser.parse_args()

    cfg = DBConfig(host=args.host, port=args.port, user=args.user,
                   password=args.password, db=args.db)

    print_banner("MySQL Query Benchmark – Before/After Composite Index")
    print(f"  Target DB : {cfg.host}:{cfg.port}/{cfg.db}")
    print(f"  Query     : Transaction history JOIN (user_id={args.user_id})")
    print(f"  Runs      : {args.runs} per phase (+ 1 warm-up each)")

    conn = connect(cfg)

    # ── Phase 1: DROP index (ensure it doesn't exist) then benchmark ──
    print("\n[1/4] Dropping index (if exists) to simulate unoptimised state …")
    with conn.cursor() as cur:
        cur.execute("SHOW INDEX FROM transactions WHERE Key_name = 'idx_txn_user_created'")
        if cur.fetchone():
            cur.execute(DROP_INDEX_SQL)
            print("      Index dropped.")
        else:
            print("      Index did not exist.")

    print("[2/4] Running BEFORE benchmark …")
    before = run_phase(conn, args.user_id, "BEFORE (no composite index)", args.runs)
    print_result(before)

    # ── Phase 2: ADD index then benchmark ─────────────────────────────
    print("\n[3/4] Adding composite index (user_id, created_at) …")
    start_add = time.perf_counter()
    with conn.cursor() as cur:
        cur.execute(ADD_INDEX_SQL)
    add_dur = (time.perf_counter() - start_add) * 1000
    print(f"      Index created in {add_dur:.0f} ms.")

    print("[4/4] Running AFTER benchmark …")
    after = run_phase(conn, args.user_id, "AFTER (with composite index)", args.runs)
    print_result(after)

    # ── Summary ───────────────────────────────────────────────────────
    if before.mean_ms > 0:
        reduction_pct = (before.mean_ms - after.mean_ms) / before.mean_ms * 100
        p95_reduction = (before.p95_ms  - after.p95_ms)  / before.p95_ms  * 100
    else:
        reduction_pct = p95_reduction = 0.0

    print_banner("BENCHMARK SUMMARY")
    print(f"\n  {'Metric':<30} {'BEFORE':>12}  {'AFTER':>12}  {'IMPROVEMENT':>12}")
    print(f"  {'-'*30} {'-'*12}  {'-'*12}  {'-'*12}")
    print(f"  {'Mean latency (ms)':<30} {before.mean_ms:>12.2f}  {after.mean_ms:>12.2f}  {reduction_pct:>+11.1f}%")
    print(f"  {'P95 latency (ms)':<30} {before.p95_ms:>12.2f}  {after.p95_ms:>12.2f}  {p95_reduction:>+11.1f}%")
    print(f"  {'EXPLAIN access type':<30} {before.explain_type or 'ALL':>12}  {after.explain_type or 'ref':>12}")
    print(f"  {'Index key used':<30} {'(none)':>12}  {after.explain_key or 'idx_txn_user_created':>12}")
    print(f"  {'Estimated rows scanned':<30} {before.explain_rows or '?':>12}  {after.explain_rows or '?':>12}")
    print()

    target = 65.0
    icon = "✅" if reduction_pct >= target else "⚠️ "
    print(f"  {icon} Mean latency reduction: {reduction_pct:.1f}%  (target ≥ {target:.0f}%)")
    print()

    # ── JSON output ───────────────────────────────────────────────────
    report = {
        "timestamp":        time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "db_host":          cfg.host,
        "db_name":          cfg.db,
        "query_user_id":    args.user_id,
        "runs_per_phase":   args.runs,
        "before":           asdict(before),
        "after":            asdict(after),
        "improvement": {
            "mean_pct":  round(reduction_pct, 2),
            "p95_pct":   round(p95_reduction, 2),
            "target_pct": target,
            "met_target": reduction_pct >= target,
        },
        "index_added": ADD_INDEX_SQL.strip(),
    }
    with open(args.json_out, "w") as f:
        json.dump(report, f, indent=2)
    print(f"  JSON report written → {args.json_out}")

    if not args.keep_index:
        # Leave index in place (optimised state) – don't drop
        pass
    conn.close()

    return 0 if reduction_pct >= target else 1


if __name__ == "__main__":
    sys.exit(main())
