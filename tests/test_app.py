"""
test_app.py – FastAPI endpoint tests
=====================================
Tests for health, metrics, fault injection, payment initiation,
transaction history, and job queue endpoints.
All DB interactions are mocked.
"""

import json
import os
import sys
import pytest
from unittest.mock import AsyncMock, MagicMock, patch, call

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "app"))


# ─────────────────────────────────────────────
# Health endpoint
# ─────────────────────────────────────────────
class TestHealthEndpoint:
    def test_health_returns_ok(self, app_client):
        resp = app_client.get("/health")
        assert resp.status_code == 200
        data = resp.json()
        assert data["status"] == "ok"
        assert "fault_mode" in data
        assert "queue_depth" in data

    def test_health_includes_fault_mode(self, app_client):
        resp = app_client.get("/health")
        assert "fault_mode" in resp.json()


# ─────────────────────────────────────────────
# Metrics endpoint
# ─────────────────────────────────────────────
class TestMetricsEndpoint:
    def test_metrics_returns_200(self, app_client):
        resp = app_client.get("/metrics")
        assert resp.status_code == 200

    def test_metrics_content_type_is_prometheus(self, app_client):
        resp = app_client.get("/metrics")
        assert "text/plain" in resp.headers.get("content-type", "")

    def test_metrics_contains_expected_keys(self, app_client):
        resp = app_client.get("/metrics")
        body = resp.text
        assert "http_requests_total" in body
        assert "http_request_duration_seconds" in body
        assert "job_queue_depth" in body


# ─────────────────────────────────────────────
# Fault injection
# ─────────────────────────────────────────────
class TestFaultInjection:
    def test_set_valid_fault(self, app_client):
        for fault in ["none", "slow_sql_join", "queue_backlog", "high_latency", "log_error_spike"]:
            resp = app_client.post(f"/admin/faults/{fault}")
            assert resp.status_code == 200, f"Expected 200 for fault={fault}, got {resp.status_code}"
            data = resp.json()
            assert data["fault_mode"] == fault

    def test_set_invalid_fault_returns_400(self, app_client):
        resp = app_client.post("/admin/faults/nonexistent_fault")
        assert resp.status_code == 400
        assert "Unknown fault" in resp.json()["detail"]

    def test_get_fault_status(self, app_client):
        # Set a known fault first
        app_client.post("/admin/faults/none")
        resp = app_client.get("/admin/faults")
        assert resp.status_code == 200
        data = resp.json()
        assert "fault_mode" in data
        assert "valid_faults" in data
        assert isinstance(data["valid_faults"], list)
        assert len(data["valid_faults"]) == 5

    def test_fault_toggles_correctly(self, app_client):
        """Set slow_sql_join → verify → set none → verify."""
        app_client.post("/admin/faults/slow_sql_join")
        r1 = app_client.get("/admin/faults")
        assert r1.json()["fault_mode"] == "slow_sql_join"

        app_client.post("/admin/faults/none")
        r2 = app_client.get("/admin/faults")
        assert r2.json()["fault_mode"] == "none"


# ─────────────────────────────────────────────
# Payment initiation
# ─────────────────────────────────────────────
class TestPaymentInitiation:
    def test_valid_payment_returns_201(self, app_client):
        resp = app_client.post("/api/v1/payments/initiate", json={
            "user_id": 1,
            "merchant_id": 1,
            "amount": 500.0,
        })
        assert resp.status_code == 201
        data = resp.json()
        assert "txn_id" in data
        assert "status" in data
        assert data["status"] in {"COMPLETED", "FAILED"}

    def test_payment_missing_required_fields(self, app_client):
        resp = app_client.post("/api/v1/payments/initiate", json={"user_id": 1})
        assert resp.status_code == 422  # Pydantic validation error

    def test_payment_invalid_user_id(self, app_client):
        resp = app_client.post("/api/v1/payments/initiate", json={
            "user_id": -1,
            "merchant_id": 1,
            "amount": 100.0,
        })
        assert resp.status_code == 422

    def test_payment_zero_amount(self, app_client):
        resp = app_client.post("/api/v1/payments/initiate", json={
            "user_id": 1,
            "merchant_id": 1,
            "amount": 0.0,
        })
        assert resp.status_code == 422

    def test_payment_response_has_reference_id(self, app_client):
        resp = app_client.post("/api/v1/payments/initiate", json={
            "user_id": 1,
            "merchant_id": 1,
            "amount": 999.99,
            "reference_id": "ref-test-001",
        })
        assert resp.status_code == 201
        data = resp.json()
        assert data["reference_id"] == "ref-test-001"


# ─────────────────────────────────────────────
# Transaction history
# ─────────────────────────────────────────────
class TestTransactionHistory:
    def test_history_returns_200(self, app_client):
        resp = app_client.get("/api/v1/transactions/history?user_id=1")
        assert resp.status_code == 200
        data = resp.json()
        assert "user_id" in data
        assert "transactions" in data
        assert isinstance(data["transactions"], list)

    def test_history_missing_user_id(self, app_client):
        resp = app_client.get("/api/v1/transactions/history")
        assert resp.status_code == 422

    def test_history_default_limit(self, app_client):
        resp = app_client.get("/api/v1/transactions/history?user_id=1")
        assert resp.status_code == 200

    def test_history_custom_limit(self, app_client):
        resp = app_client.get("/api/v1/transactions/history?user_id=1&limit=5")
        assert resp.status_code == 200


# ─────────────────────────────────────────────
# Job queue
# ─────────────────────────────────────────────
class TestJobQueue:
    def test_enqueue_valid_job(self, app_client):
        # Clear fault first
        app_client.post("/admin/faults/none")
        resp = app_client.post("/api/v1/jobs/enqueue", json={
            "job_type": "settlement_process",
            "payload": {"user_id": 1},
        })
        assert resp.status_code == 202
        data = resp.json()
        assert "job_id" in data
        assert "queue_depth" in data

    def test_enqueue_missing_job_type(self, app_client):
        resp = app_client.post("/api/v1/jobs/enqueue", json={"payload": {}})
        assert resp.status_code == 422

    def test_queue_status_endpoint(self, app_client):
        resp = app_client.get("/api/v1/jobs/status")
        assert resp.status_code == 200
        data = resp.json()
        assert "queue_depth" in data
        assert "queue_max" in data
        assert "utilization_pct" in data
        assert data["queue_max"] > 0

    def test_queue_depth_increases_on_enqueue(self, app_client):
        import main
        initial_depth = len(main.job_queue)
        app_client.post("/api/v1/jobs/enqueue", json={
            "job_type": "test_job",
            "payload": {},
        })
        assert len(main.job_queue) >= initial_depth
