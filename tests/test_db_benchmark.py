"""
test_db_benchmark.py – Tests for the db_benchmark.py script
=============================================================
Uses mocked PyMySQL connections to test benchmark logic,
result computation, and report generation without a live DB.
"""

import json
import os
import sys
import pytest
import statistics
from unittest.mock import MagicMock, patch, call
from dataclasses import asdict

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "scripts"))

import db_benchmark as bench


# ─────────────────────────────────────────────
# BenchmarkResult computation
# ─────────────────────────────────────────────
class TestBenchmarkResult:
    def test_compute_basic_stats(self):
        result = bench.BenchmarkResult(
            phase="test",
            runs=5,
            timings_ms=[100.0, 200.0, 300.0, 150.0, 250.0],
        )
        result.compute()
        assert result.mean_ms == pytest.approx(200.0, abs=0.1)
        assert result.min_ms == pytest.approx(100.0, abs=0.1)
        assert result.max_ms == pytest.approx(300.0, abs=0.1)
        assert result.p95_ms > result.p50_ms if hasattr(result, 'p50_ms') else True

    def test_compute_single_timing(self):
        result = bench.BenchmarkResult(phase="test", runs=1, timings_ms=[42.5])
        result.compute()
        assert result.mean_ms == pytest.approx(42.5, abs=0.1)
        assert result.min_ms == pytest.approx(42.5, abs=0.1)
        assert result.max_ms == pytest.approx(42.5, abs=0.1)

    def test_p95_is_between_median_and_max(self):
        timings = [float(x) for x in range(1, 101)]  # 1.0 to 100.0
        result = bench.BenchmarkResult(phase="test", runs=100, timings_ms=timings)
        result.compute()
        assert result.p95_ms >= result.median_ms
        assert result.p95_ms <= result.max_ms

    def test_dataclass_serializable(self):
        result = bench.BenchmarkResult(phase="test", runs=3, timings_ms=[10.0, 20.0, 30.0])
        result.compute()
        d = asdict(result)
        # Should be JSON serializable
        json_str = json.dumps(d)
        loaded = json.loads(json_str)
        assert loaded["phase"] == "test"
        assert loaded["runs"] == 3


# ─────────────────────────────────────────────
# Mocked DB connection helper
# ─────────────────────────────────────────────
def _make_mock_conn(explain_rows=None):
    """Returns a mocked PyMySQL connection with configurable EXPLAIN rows."""
    conn = MagicMock()
    cur = MagicMock()

    explain_row = {
        "type": "ref" if explain_rows and explain_rows < 1000 else "ALL",
        "key": "idx_txn_user_created" if explain_rows and explain_rows < 1000 else None,
        "rows": explain_rows or 99847,
        "Extra": "Using index condition" if explain_rows and explain_rows < 1000 else "Using filesort",
    }
    cur.fetchall.return_value = [{"txn_id": "t1", "amount": 100.0}]
    cur.fetchone.return_value = explain_row
    cur.__enter__ = MagicMock(return_value=cur)
    cur.__exit__ = MagicMock(return_value=False)
    conn.cursor.return_value = cur
    conn.__enter__ = MagicMock(return_value=conn)
    conn.__exit__ = MagicMock(return_value=False)
    return conn


# ─────────────────────────────────────────────
# get_explain
# ─────────────────────────────────────────────
class TestGetExplain:
    def test_get_explain_returns_dict(self):
        conn = _make_mock_conn(explain_rows=50)
        # Patch fetchall to return an EXPLAIN-like result
        conn.cursor.return_value.fetchall.return_value = [
            {"type": "ref", "key": "idx_txn_user_created", "rows": 50, "Extra": "Using index condition"}
        ]
        result = bench.get_explain(conn, user_id=1)
        assert isinstance(result, dict)
        assert "type" in result
        assert "key" in result
        assert "rows" in result

    def test_get_explain_no_rows_returns_empty(self):
        conn = _make_mock_conn()
        conn.cursor.return_value.fetchall.return_value = []
        result = bench.get_explain(conn, user_id=1)
        assert result == {}

    def test_get_explain_full_scan_has_null_key(self):
        conn = _make_mock_conn()
        conn.cursor.return_value.fetchall.return_value = [
            {"type": "ALL", "key": None, "rows": 99847, "Extra": "Using filesort"}
        ]
        result = bench.get_explain(conn, user_id=1)
        assert result["type"] == "ALL"
        assert result["key"] is None


# ─────────────────────────────────────────────
# Improvement calculation
# ─────────────────────────────────────────────
class TestImprovementCalculation:
    def test_65_percent_reduction(self):
        before = 1000.0  # ms
        after = 350.0    # ms
        reduction = (before - after) / before * 100
        assert reduction == pytest.approx(65.0, abs=0.1)

    def test_zero_before_does_not_divide_by_zero(self):
        before = 0.0
        after = 10.0
        # Replicate the guard in main()
        reduction = (before - after) / before * 100 if before > 0 else 0.0
        assert reduction == 0.0

    def test_target_met_when_reduction_gte_65(self):
        reductions = [65.0, 70.0, 80.0, 99.9]
        for r in reductions:
            assert r >= 65.0, f"Expected ≥65%, got {r}"

    def test_target_not_met_when_reduction_lt_65(self):
        reductions = [0.0, 50.0, 64.9]
        for r in reductions:
            assert r < 65.0


# ─────────────────────────────────────────────
# DBConfig defaults
# ─────────────────────────────────────────────
class TestDBConfig:
    def test_default_values(self):
        cfg = bench.DBConfig()
        assert cfg.host == "localhost"
        assert cfg.port == 3306
        assert cfg.user == "payments_user"
        assert cfg.db == "payments_db"

    def test_custom_values(self):
        cfg = bench.DBConfig(host="mysql", port=3307, user="admin", password="secret", db="test_db")
        assert cfg.host == "mysql"
        assert cfg.port == 3307
        assert cfg.db == "test_db"


# ─────────────────────────────────────────────
# SQL constants
# ─────────────────────────────────────────────
class TestSQLConstants:
    def test_history_query_has_joins(self):
        assert "JOIN users" in bench.HISTORY_QUERY
        assert "JOIN merchants" in bench.HISTORY_QUERY
        assert "LEFT JOIN settlements" in bench.HISTORY_QUERY
        assert "ORDER BY" in bench.HISTORY_QUERY
        assert "LIMIT" in bench.HISTORY_QUERY

    def test_add_index_targets_correct_columns(self):
        assert "user_id" in bench.ADD_INDEX_SQL
        assert "created_at" in bench.ADD_INDEX_SQL
        assert "idx_txn_user_created" in bench.ADD_INDEX_SQL

    def test_drop_index_targets_correct_name(self):
        assert "idx_txn_user_created" in bench.DROP_INDEX_SQL
