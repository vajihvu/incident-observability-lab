# Incident Observability Lab

> **Digital Payment Service** · Production Incident Simulation & Monitoring Platform

A fully local, Docker-based environment that simulates realistic production incidents for a payment/booking service, provides real-time observability (Prometheus + Grafana), and ships automated tooling (Perl log analysis, Python DB benchmarks, shell scripts) for root-cause analysis and postmortem generation.

---

## Architecture

```mermaid
flowchart LR
    subgraph Docker["Docker Compose Network"]
        direction TB
        APP["app\nFastAPI · :8000\nPayment Service"]
        DB["mysql\nMySQL 8.0 · :3306\n100k+ rows"]
        EXP["mysql-exporter\n:9104"]
        PROM["prometheus\n:9090"]
        GRAF["grafana\n:3000"]

        APP -- "SQL queries" --> DB
        DB  -- "metrics" --> EXP
        PROM -- "scrape :8000/metrics" --> APP
        PROM -- "scrape :9104" --> EXP
        GRAF -- "PromQL" --> PROM
    end

    USER["Developer / On-Call\nWindows Host"] -- "HTTP" --> APP
    USER -- "Dashboard" --> GRAF
    USER -- "Alerts" --> PROM

    subgraph Scripts["scripts/  (host)"]
        SH["simulate_incident.sh\nrecover_incident.sh"]
        PS1["run_demo.ps1"]
        PL["parse_logs.pl"]
        PY["db_benchmark.py"]
    end

    Scripts -- "curl / HTTP" --> APP
    Scripts -- "PyMySQL" --> DB
    SH & PS1 --> PL
    SH & PS1 --> PY
```

---

## Quick Start (Windows + Docker Desktop)

### Prerequisites

| Tool | Required | Install |
|------|----------|---------|
| Docker Desktop | ✅ | [docker.com/desktop](https://www.docker.com/products/docker-desktop/) |
| Docker Compose v2 | ✅ | Bundled with Docker Desktop |
| Python 3.10+ | ✅ | [python.org](https://www.python.org/) |
| Perl (Strawberry) | Optional | [strawberryperl.com](https://strawberryperl.com/) |
| curl | ✅ | Built-in Windows 10+ |

### 1. Clone / navigate to the project

```powershell
cd "incident-observability-lab"
```

### 2. Start all services

```powershell
docker compose up --build -d
```

> MySQL seeding takes ~2–3 minutes (100k+ rows). Check progress:
> ```powershell
> docker compose logs mysql --follow
> ```

### 3. Verify services

```powershell
# App health
curl http://localhost:8000/health

# Grafana (admin / admin123)
start http://localhost:3000

# Prometheus alerts
start http://localhost:9090/alerts
```

### 4. Run the full demo (PowerShell)

```powershell
# Simulate slow SQL join incident
.\scripts\run_demo.ps1 -Fault slow_sql_join -Duration 60 -ApplyIndex

# Simulate queue backlog
.\scripts\run_demo.ps1 -Fault queue_backlog -Duration 90

# Simulate error log spike
.\scripts\run_demo.ps1 -Fault log_error_spike -Duration 30
```

---

## Fault Injection

Faults can be toggled via the REST API or the demo scripts:

| Fault Type | Description | Triggered Alert |
|-----------|-------------|----------------|
| `none` | Normal operation | — |
| `slow_sql_join` | Defeats index with CAST on JOIN condition | `HighAPILatencyP95`, `SlowDatabaseQuery` |
| `queue_backlog` | Worker sleeps 2s instead of 50ms | `JobQueueDepthHigh`, `JobQueueDepthCritical` |
| `log_error_spike` | Bursts 50 ERROR-level log entries | `ErrorLogRateSpike` |
| `high_latency` | Adds 2–5s artificial sleep per request | `HighAPILatencyP95` |

### Trigger / recover via curl

```bash
# Inject
curl -X POST http://localhost:8000/admin/faults/slow_sql_join

# Check active fault
curl http://localhost:8000/admin/faults

# Recover
curl -X POST http://localhost:8000/admin/faults/none
```

---

## Service Endpoints

| Method | Path | Description |
|--------|------|-------------|
| `GET` | `/health` | Service health + current fault mode |
| `GET` | `/metrics` | Prometheus metrics |
| `POST` | `/api/v1/payments/initiate` | Initiate a payment transaction |
| `GET` | `/api/v1/transactions/history` | Multi-table JOIN history query |
| `POST` | `/api/v1/jobs/enqueue` | Enqueue a background job |
| `GET` | `/api/v1/jobs/status` | Queue depth + utilization |
| `POST` | `/admin/faults/{fault_type}` | Toggle fault injection |
| `GET` | `/admin/faults` | Current fault status |

---

## Scripts Reference

### `scripts/parse_logs.pl` – Perl Log Analyser

```bash
# Full analysis
perl scripts/parse_logs.pl --log=logs/app.log --out=logs/report.json --top=10

# Quick error scan (last 500 lines)
perl scripts/parse_logs.pl --tail=500 --errors-only

# Filter for specific event
perl scripts/parse_logs.pl --filter="payment_error"
```

### `scripts/db_benchmark.py` – Query Tuning Benchmark

```bash
# Run before/after benchmark (expects MySQL running locally on 3306)
python scripts/db_benchmark.py --host localhost --runs 10 --keep-index

# Target: ≥65% mean latency reduction after adding composite index
```

### `scripts/simulate_incident.sh` – Bash Incident Trigger

```bash
bash scripts/simulate_incident.sh slow_sql_join 60
bash scripts/simulate_incident.sh queue_backlog 90
bash scripts/simulate_incident.sh log_error_spike 30
```

### `scripts/recover_incident.sh` – Bash Recovery

```bash
bash scripts/recover_incident.sh
bash scripts/recover_incident.sh --apply-index   # also runs DB benchmark
```

---

## Monitoring

### Grafana Dashboard

Open **http://localhost:3000** (admin / admin123) → **PaymentsService** folder → **Payment Service Health Dashboard**.

Panels:
- Request rate & 5xx error rate (by endpoint)
- P50 / P95 / P99 API latency
- DB query duration (before vs. after index)
- Job queue depth + drop rate
- Error log rate by type
- Active fault mode indicator

### Prometheus Alerts

Open **http://localhost:9090/alerts** to see:

| Alert | Severity | Trigger |
|-------|----------|---------|
| `HighAPILatencyP95` | critical | p95 > 2s for 1 min |
| `HighHTTP5xxErrorRate` | critical | error rate > 5% |
| `JobQueueDepthHigh` | warning | depth > 300 |
| `JobQueueDepthCritical` | critical | depth > 450 |
| `ErrorLogRateSpike` | warning | > 5 errors/sec |
| `SlowDatabaseQuery` | critical | DB p95 > 3s |
| `JobsBeingDropped` | critical | any drops |

---

## Tests

```powershell
# Install test dependencies
pip install pytest httpx pytest-asyncio

# Run all tests
pytest tests/ -v

# Run specific test module
pytest tests/test_app.py -v
pytest tests/test_db_benchmark.py -v
pytest tests/test_log_parser.py -v
```

---

## Project Structure

```
incident-observability-lab/
├── docker-compose.yml
├── README.md
├── app/
│   ├── Dockerfile
│   ├── main.py                   # FastAPI service
│   └── requirements.txt
├── db/
│   └── init.sql                  # Schema + 100k+ row seed
├── sql/
│   └── query_tuning.sql          # EXPLAIN analysis queries
├── scripts/
│   ├── parse_logs.pl             # Perl log analyser
│   ├── db_benchmark.py           # Query tuning benchmark
│   ├── simulate_incident.sh      # Bash fault injector
│   ├── recover_incident.sh       # Bash recovery
│   └── run_demo.ps1              # PowerShell demo runner
├── monitoring/
│   ├── prometheus/
│   │   ├── prometheus.yml
│   │   └── alert_rules.yml
│   └── grafana/
│       ├── provisioning/
│       │   ├── datasources/prometheus.yml
│       │   └── dashboards/dashboards.yml
│       └── dashboards/
│           └── service_health.json
├── logs/                         # Runtime logs (git-ignored)
├── docs/
│   ├── runbook-slow-sql-join.md
│   ├── runbook-queue-and-log-spike.md
│   └── postmortem-2026-payment-latency.md
└── tests/
    ├── conftest.py
    ├── fixtures/sample_app.log
    ├── test_app.py
    ├── test_db_benchmark.py
    └── test_log_parser.py
```

---

## Documentation

| Document | Description |
|----------|-------------|
| [Slow SQL Join Runbook](docs/runbook-slow-sql-join.md) | On-call playbook: symptom → EXPLAIN → index fix |
| [Queue & Log Spike Runbook](docs/runbook-queue-and-log-spike.md) | On-call playbook: backlog & error bursts |
| [Postmortem: 2026 Payment Latency](docs/postmortem-2026-payment-latency.md) | Blameless postmortem template |

---

## Teardown

```powershell
# Stop and remove containers (keep volumes)
docker compose down

# Full teardown including volumes (deletes MySQL data)
docker compose down -v
```
