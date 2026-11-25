"""
conftest.py – Shared pytest fixtures for the Incident Observability Lab test suite
"""

import asyncio
import os
import sys
import pytest
from unittest.mock import AsyncMock, MagicMock, patch

# Make the app module importable from /tests directory
sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "app"))

# ─────────────────────────────────────────────
# Pytest configuration
# ─────────────────────────────────────────────
def pytest_configure(config):
    config.addinivalue_line("markers", "integration: marks tests as integration (require running services)")
    config.addinivalue_line("markers", "slow: marks tests as slow-running")


# ─────────────────────────────────────────────
# Async event loop
# ─────────────────────────────────────────────
@pytest.fixture(scope="session")
def event_loop():
    loop = asyncio.new_event_loop()
    yield loop
    loop.close()


# ─────────────────────────────────────────────
# App client fixture (mocked DB)
# ─────────────────────────────────────────────
@pytest.fixture
def mock_db_pool():
    """Returns a mock aiomysql connection pool."""
    pool = MagicMock()
    conn = MagicMock()
    cur = MagicMock()

    cur.fetchone = AsyncMock(return_value={"id": 1})
    cur.fetchall = AsyncMock(return_value=[
        {
            "txn_id": "test-txn-001",
            "amount": 500.00,
            "currency": "INR",
            "status": "COMPLETED",
            "txn_date": "2026-07-14 21:00:00",
            "user_name": "Test User",
            "user_email": "test@example.com",
            "merchant_name": "Food_Merchant_1",
            "merchant_category": "Food",
            "settled_amount": 491.00,
            "settlement_date": "2026-07-15",
        }
    ])
    cur.execute = AsyncMock(return_value=None)
    cur.__aenter__ = AsyncMock(return_value=cur)
    cur.__aexit__ = AsyncMock(return_value=False)

    conn.cursor = MagicMock(return_value=cur)
    conn.__aenter__ = AsyncMock(return_value=conn)
    conn.__aexit__ = AsyncMock(return_value=False)

    pool.acquire = MagicMock(return_value=conn)
    return pool


@pytest.fixture
def app_client(mock_db_pool):
    """FastAPI TestClient with mocked DB and disabled lifespan."""
    from fastapi.testclient import TestClient
    import main

    # Patch the global db_pool and worker
    with patch.object(main, "db_pool", mock_db_pool), \
         patch("main.job_worker", AsyncMock()):
        # Override lifespan to skip DB connection and worker startup
        from contextlib import asynccontextmanager
        @asynccontextmanager
        async def mock_lifespan(app):
            main.db_pool = mock_db_pool
            yield

        main.app.router.lifespan_context = mock_lifespan
        client = TestClient(main.app, raise_server_exceptions=False)
        yield client


# ─────────────────────────────────────────────
# Sample log fixture path
# ─────────────────────────────────────────────
@pytest.fixture
def sample_log_path():
    return os.path.join(os.path.dirname(__file__), "fixtures", "sample_app.log")


@pytest.fixture
def empty_log_path(tmp_path):
    p = tmp_path / "empty.log"
    p.write_text("")
    return str(p)
