"""
Digital Payment Service – FastAPI Application
=====================================================
Simulates realistic production incidents:
  - slow_sql_join   : intentionally unindexed multi-table JOIN
  - queue_backlog   : bounded job queue fills up under load
  - log_error_spike : burst of ERROR-level log entries
  - high_latency    : artificial sleep on every request
  - none            : normal operation

Environment variables control fault injection at runtime.
"""

import asyncio
import json
import logging
import os
import random
import time
import traceback
import uuid
from collections import deque
from contextlib import asynccontextmanager
from datetime import datetime, timezone
from typing import Optional

import aiomysql
import structlog
from fastapi import FastAPI, HTTPException, BackgroundTasks, Request, Response
from fastapi.responses import JSONResponse
from prometheus_client import (
    Counter,
    Gauge,
    Histogram,
    generate_latest,
    CONTENT_TYPE_LATEST,
    CollectorRegistry,
    REGISTRY,
)
from pydantic import BaseModel, Field

# ─────────────────────────────────────────────
# Structured logging setup
# ─────────────────────────────────────────────
LOG_FILE = os.getenv("LOG_FILE", "/app/logs/app.log")

os.makedirs(os.path.dirname(LOG_FILE), exist_ok=True)

file_handler = logging.FileHandler(LOG_FILE)
file_handler.setLevel(logging.DEBUG)
stream_handler = logging.StreamHandler()
stream_handler.setLevel(logging.INFO)

logging.basicConfig(
    level=logging.DEBUG,
    format="%(asctime)s %(levelname)s %(name)s %(message)s",
    handlers=[file_handler, stream_handler],
)

structlog.configure(
    processors=[
        structlog.stdlib.filter_by_level,
        structlog.stdlib.add_logger_name,
        structlog.stdlib.add_log_level,
        structlog.processors.TimeStamper(fmt="iso"),
        structlog.processors.StackInfoRenderer(),
        structlog.processors.format_exc_info,
        structlog.processors.JSONRenderer(),
    ],
    wrapper_class=structlog.stdlib.BoundLogger,
    context_class=dict,
    logger_factory=structlog.stdlib.LoggerFactory(),
)

logger = structlog.get_logger("payments_service")

# ─────────────────────────────────────────────
# Prometheus metrics
# ─────────────────────────────────────────────
REQUEST_COUNT = Counter(
    "http_requests_total",
    "Total HTTP requests",
    ["method", "endpoint", "status_code"],
)
REQUEST_LATENCY = Histogram(
    "http_request_duration_seconds",
    "HTTP request latency",
    ["method", "endpoint"],
    buckets=[0.01, 0.05, 0.1, 0.25, 0.5, 1.0, 2.5, 5.0, 10.0],
)
DB_QUERY_DURATION = Histogram(
    "db_query_duration_seconds",
    "Database query duration",
    ["query_type"],
    buckets=[0.01, 0.05, 0.1, 0.5, 1.0, 2.5, 5.0, 15.0, 30.0],
)
QUEUE_DEPTH = Gauge("job_queue_depth", "Current job queue depth")
QUEUE_PROCESSED = Counter("job_queue_processed_total", "Jobs processed")
QUEUE_DROPPED = Counter("job_queue_dropped_total", "Jobs dropped (queue full)")
ERROR_LOG_COUNT = Counter("error_log_entries_total", "ERROR-level log entries", ["error_type"])
ACTIVE_FAULTS = Gauge("active_fault_mode", "Currently active fault mode (label)", ["fault_type"])

# ─────────────────────────────────────────────
# Application state
# ─────────────────────────────────────────────
QUEUE_MAX = int(os.getenv("QUEUE_MAX_SIZE", "500"))
job_queue: deque = deque()
db_pool: Optional[aiomysql.Pool] = None
FAULT_MODE = os.getenv("FAULT_MODE", "none")  # mutable via /admin/faults/{fault}

WORKER_SLEEP_NORMAL = float(os.getenv("WORKER_SLEEP_NORMAL", "0.05"))
WORKER_SLEEP_SLOW = float(os.getenv("WORKER_SLEEP_SLOW", "2.0"))


# ─────────────────────────────────────────────
# Pydantic models
# ─────────────────────────────────────────────
class PaymentRequest(BaseModel):
    user_id: int = Field(..., ge=1, description="Paying user ID")
    merchant_id: int = Field(..., ge=1, description="Merchant receiving the payment")
    amount: float = Field(..., gt=0, description="Transaction amount in INR")
    currency: str = Field(default="INR", max_length=3)
    reference_id: Optional[str] = Field(default=None, description="Idempotency key")


class JobRequest(BaseModel):
    job_type: str = Field(..., description="Type of background job")
    payload: dict = Field(default_factory=dict)


# ─────────────────────────────────────────────
# DB helpers
# ─────────────────────────────────────────────
async def get_db_pool() -> aiomysql.Pool:
    global db_pool
    if db_pool is None:
        for attempt in range(10):
            try:
                db_pool = await aiomysql.create_pool(
                    host=os.getenv("DB_HOST", "localhost"),
                    port=int(os.getenv("DB_PORT", "3306")),
                    user=os.getenv("DB_USER", "payments_user"),
                    password=os.getenv("DB_PASSWORD", "payments_pass"),
                    db=os.getenv("DB_NAME", "payments_db"),
                    minsize=2,
                    maxsize=10,
                    autocommit=True,
                    connect_timeout=10,
                )
                logger.info("db_pool_created", attempt=attempt)
                break
            except Exception as exc:
                logger.warning("db_connect_retry", attempt=attempt, error=str(exc))
                await asyncio.sleep(5)
    return db_pool


# ─────────────────────────────────────────────
# Background worker
# ─────────────────────────────────────────────
worker_running = False


async def job_worker():
    global worker_running
    worker_running = True
    logger.info("job_worker_started")
    while worker_running:
        QUEUE_DEPTH.set(len(job_queue))
        if job_queue:
            job = job_queue.popleft()
            sleep_time = (
                WORKER_SLEEP_SLOW if FAULT_MODE == "queue_backlog" else WORKER_SLEEP_NORMAL
            )
            await asyncio.sleep(sleep_time)
            QUEUE_PROCESSED.inc()
            logger.debug("job_processed", job_id=job.get("job_id"), job_type=job.get("job_type"))
        else:
            await asyncio.sleep(0.1)


# ─────────────────────────────────────────────
# Log-error-spike background task
# ─────────────────────────────────────────────
async def emit_error_spike():
    """Fires a burst of simulated error log lines."""
    errors = [
        ("db_connection_timeout", "pymysql.err.OperationalError: (2003, 'Can't connect to MySQL')"),
        ("payment_gateway_timeout", "requests.exceptions.Timeout: HTTPSConnectionPool read timed out"),
        ("serialization_failure", "sqlalchemy.exc.OperationalError: (1213, 'Deadlock found')"),
        ("redis_connection_error", "redis.exceptions.ConnectionError: Error 111 connecting to redis"),
    ]
    for _ in range(50):
        err_type, err_msg = random.choice(errors)
        ERROR_LOG_COUNT.labels(error_type=err_type).inc()
        logger.error(
            "simulated_error_spike",
            error_type=err_type,
            message=err_msg,
            stack_trace=f"Traceback (most recent call last):\n  File 'payments.py', line {random.randint(100, 500)}, in process_payment\n    {err_msg}",
        )
        await asyncio.sleep(0.02)


# ─────────────────────────────────────────────
# App lifespan
# ─────────────────────────────────────────────
@asynccontextmanager
async def lifespan(app: FastAPI):
    logger.info("service_starting", fault_mode=FAULT_MODE)
    await get_db_pool()
    worker_task = asyncio.create_task(job_worker())
    yield
    global worker_running
    worker_running = False
    worker_task.cancel()
    if db_pool:
        db_pool.close()
        await db_pool.wait_closed()
    logger.info("service_stopped")


app = FastAPI(
    title="Digital Payment Service",
    description="Production incident simulation & observability lab",
    version="1.0.0",
    lifespan=lifespan,
)


# ─────────────────────────────────────────────
# Middleware – request logging & metrics
# ─────────────────────────────────────────────
@app.middleware("http")
async def logging_middleware(request: Request, call_next):
    global FAULT_MODE
    start = time.perf_counter()
    request_id = str(uuid.uuid4())[:8]

    # Artificial high-latency fault
    if FAULT_MODE == "high_latency":
        await asyncio.sleep(random.uniform(2.0, 5.0))

    response = await call_next(request)

    duration = time.perf_counter() - start
    endpoint = request.url.path
    method = request.method
    status = response.status_code

    REQUEST_COUNT.labels(method=method, endpoint=endpoint, status_code=status).inc()
    REQUEST_LATENCY.labels(method=method, endpoint=endpoint).observe(duration)

    log_fn = logger.warning if status >= 500 else logger.info
    log_fn(
        "http_request",
        request_id=request_id,
        method=method,
        path=endpoint,
        status_code=status,
        duration_seconds=round(duration, 4),
        fault_mode=FAULT_MODE,
    )

    if status >= 500:
        ERROR_LOG_COUNT.labels(error_type="http_5xx").inc()

    return response


# ─────────────────────────────────────────────
# Health & metrics endpoints
# ─────────────────────────────────────────────
@app.get("/health")
async def health():
    return {"status": "ok", "fault_mode": FAULT_MODE, "queue_depth": len(job_queue)}


@app.get("/metrics")
async def metrics():
    data = generate_latest(REGISTRY)
    return Response(content=data, media_type=CONTENT_TYPE_LATEST)


# ─────────────────────────────────────────────
# Admin fault injection
# ─────────────────────────────────────────────
VALID_FAULTS = {"none", "slow_sql_join", "queue_backlog", "log_error_spike", "high_latency"}


@app.post("/admin/faults/{fault_type}")
async def set_fault(fault_type: str, background_tasks: BackgroundTasks):
    global FAULT_MODE
    if fault_type not in VALID_FAULTS:
        raise HTTPException(status_code=400, detail=f"Unknown fault. Valid: {VALID_FAULTS}")

    # Clear previous fault gauges
    for f in VALID_FAULTS:
        ACTIVE_FAULTS.labels(fault_type=f).set(0)

    FAULT_MODE = fault_type
    ACTIVE_FAULTS.labels(fault_type=fault_type).set(1)

    logger.warning("fault_injected", fault_type=fault_type)

    if fault_type == "log_error_spike":
        background_tasks.add_task(emit_error_spike)

    return {"fault_mode": FAULT_MODE, "message": f"Fault '{fault_type}' activated"}


@app.get("/admin/faults")
async def get_fault():
    return {"fault_mode": FAULT_MODE, "valid_faults": list(VALID_FAULTS)}


# ─────────────────────────────────────────────
# Payment endpoints
# ─────────────────────────────────────────────
@app.post("/api/v1/payments/initiate", status_code=201)
async def initiate_payment(payment: PaymentRequest):
    """Initiates a payment transaction and inserts into the DB."""
    pool = await get_db_pool()
    txn_id = str(uuid.uuid4())
    ref_id = payment.reference_id or txn_id

    start = time.perf_counter()
    try:
        async with pool.acquire() as conn:
            async with conn.cursor() as cur:
                # Verify user exists
                await cur.execute("SELECT id FROM users WHERE id = %s", (payment.user_id,))
                if not await cur.fetchone():
                    raise HTTPException(status_code=404, detail="User not found")

                # Verify merchant exists
                await cur.execute("SELECT id FROM merchants WHERE id = %s", (payment.merchant_id,))
                if not await cur.fetchone():
                    raise HTTPException(status_code=404, detail="Merchant not found")

                status_val = "COMPLETED" if random.random() > 0.05 else "FAILED"
                await cur.execute(
                    """
                    INSERT INTO transactions
                      (txn_id, user_id, merchant_id, amount, currency, status, reference_id, created_at)
                    VALUES (%s, %s, %s, %s, %s, %s, %s, NOW())
                    """,
                    (
                        txn_id, payment.user_id, payment.merchant_id,
                        payment.amount, payment.currency, status_val, ref_id,
                    ),
                )

                # Audit log
                await cur.execute(
                    """
                    INSERT INTO audit_logs (entity_type, entity_id, action, actor_id, details, created_at)
                    VALUES ('transaction', %s, 'PAYMENT_INITIATED', %s, %s, NOW())
                    """,
                    (txn_id, payment.user_id, json.dumps({"amount": payment.amount, "currency": payment.currency})),
                )

        db_dur = time.perf_counter() - start
        DB_QUERY_DURATION.labels(query_type="payment_insert").observe(db_dur)
        logger.info(
            "payment_initiated", txn_id=txn_id, user_id=payment.user_id,
            merchant_id=payment.merchant_id, amount=payment.amount, status=status_val,
        )
        return {"txn_id": txn_id, "status": status_val, "reference_id": ref_id}

    except HTTPException:
        raise
    except Exception as exc:
        ERROR_LOG_COUNT.labels(error_type="payment_insert_error").inc()
        logger.error("payment_error", error=str(exc), traceback=traceback.format_exc())
        raise HTTPException(status_code=500, detail="Payment processing failed")


@app.get("/api/v1/transactions/history")
async def transaction_history(user_id: int, limit: int = 20):
    """
    Multi-table JOIN across transactions, merchants, users.
    When FAULT_MODE == 'slow_sql_join', uses an unindexed JOIN on a computed column
    to simulate a full table scan and trigger the latency alert.
    """
    pool = await get_db_pool()
    start = time.perf_counter()

    if FAULT_MODE == "slow_sql_join":
        # Intentionally bad query: function call on indexed column defeats index usage
        query = """
            SELECT
                t.txn_id,
                t.amount,
                t.currency,
                t.status,
                DATE_FORMAT(t.created_at, '%%Y-%%m-%%d %%H:%%i:%%s') AS txn_date,
                u.name   AS user_name,
                u.email  AS user_email,
                m.name   AS merchant_name,
                m.category AS merchant_category,
                s.settled_amount,
                s.settlement_date
            FROM transactions t
            JOIN users u    ON CAST(u.id AS CHAR) = CAST(t.user_id AS CHAR)
            JOIN merchants m ON m.id = t.merchant_id
            LEFT JOIN settlements s ON s.transaction_id = t.id
            WHERE t.user_id = %s
            ORDER BY t.created_at DESC
            LIMIT %s
        """
        query_label = "history_slow_unindexed"
    else:
        # Normal fast query using proper indexes
        query = """
            SELECT
                t.txn_id,
                t.amount,
                t.currency,
                t.status,
                t.created_at AS txn_date,
                u.name   AS user_name,
                u.email  AS user_email,
                m.name   AS merchant_name,
                m.category AS merchant_category,
                s.settled_amount,
                s.settlement_date
            FROM transactions t
            JOIN users u    ON u.id = t.user_id
            JOIN merchants m ON m.id = t.merchant_id
            LEFT JOIN settlements s ON s.transaction_id = t.id
            WHERE t.user_id = %s
            ORDER BY t.created_at DESC
            LIMIT %s
        """
        query_label = "history_fast_indexed"

    try:
        async with pool.acquire() as conn:
            async with conn.cursor(aiomysql.DictCursor) as cur:
                await cur.execute(query, (user_id, limit))
                rows = await cur.fetchall()

        db_dur = time.perf_counter() - start
        DB_QUERY_DURATION.labels(query_type=query_label).observe(db_dur)
        logger.info(
            "transaction_history",
            user_id=user_id, rows=len(rows), duration_seconds=round(db_dur, 4),
            query_mode=query_label,
        )
        return {"user_id": user_id, "count": len(rows), "transactions": rows}

    except Exception as exc:
        ERROR_LOG_COUNT.labels(error_type="history_query_error").inc()
        logger.error("history_error", user_id=user_id, error=str(exc), traceback=traceback.format_exc())
        raise HTTPException(status_code=500, detail="Failed to fetch transaction history")


# ─────────────────────────────────────────────
# Job queue endpoints
# ─────────────────────────────────────────────
@app.post("/api/v1/jobs/enqueue", status_code=202)
async def enqueue_job(job: JobRequest):
    """Pushes a background job onto the bounded queue."""
    if len(job_queue) >= QUEUE_MAX:
        QUEUE_DROPPED.inc()
        ERROR_LOG_COUNT.labels(error_type="queue_full").inc()
        logger.error(
            "queue_full",
            queue_depth=len(job_queue),
            max=QUEUE_MAX,
            fault_mode=FAULT_MODE,
        )
        raise HTTPException(status_code=503, detail="Job queue at capacity. Try again later.")

    job_id = str(uuid.uuid4())[:8]
    job_queue.append({"job_id": job_id, "job_type": job.job_type, "payload": job.payload, "queued_at": time.time()})
    QUEUE_DEPTH.set(len(job_queue))

    logger.info("job_enqueued", job_id=job_id, job_type=job.job_type, queue_depth=len(job_queue))
    return {"job_id": job_id, "queue_depth": len(job_queue)}


@app.get("/api/v1/jobs/status")
async def queue_status():
    return {
        "queue_depth": len(job_queue),
        "queue_max": QUEUE_MAX,
        "fault_mode": FAULT_MODE,
        "utilization_pct": round(len(job_queue) / QUEUE_MAX * 100, 1),
    }
