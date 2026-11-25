# Runbook: Job Queue Backlog & Error Log Spike

**Service**: Digital Payment Service  
**Alerts**: `JobQueueDepthHigh` · `JobQueueDepthCritical` · `ErrorLogRateSpike` · `JobsBeingDropped`  
**Severity**: ⚠️ Warning → 🔴 Critical  
**Owner**: Backend On-Call  

---

## Overview

This runbook covers two related incident patterns that often co-occur:

1. **Queue Backlog** – The bounded in-memory job queue fills up when workers process jobs too slowly, leading to 503 errors for new job submissions.
2. **Error Log Spike** – A burst of ERROR-level log entries (e.g., from DB timeouts, gateway errors, or the `log_error_spike` fault) that inflates error rate metrics and may mask other issues.

---

## Symptom Detection

### Automated Alerts

| Alert | Trigger | Severity |
|-------|---------|----------|
| `JobQueueDepthHigh` | `job_queue_depth > 300` for 30s | warning |
| `JobQueueDepthCritical` | `job_queue_depth > 450` for 15s | critical |
| `ErrorLogRateSpike` | `rate(error_log_entries_total[1m]) > 5` for 30s | warning |
| `JobsBeingDropped` | `rate(job_queue_dropped_total[1m]) > 0` for 15s | critical |

### User-Visible Symptoms

**Queue Backlog**:
- `POST /api/v1/jobs/enqueue` returning `503 Service Unavailable`
- Response body: `{"detail": "Job queue at capacity. Try again later."}`
- Background settlement/reconciliation jobs not completing on schedule

**Error Log Spike**:
- Elevated error rate in Grafana error rate panel
- Application log file growing rapidly
- Downstream services reporting retries / failures

---

## Part A: Job Queue Backlog

### Step A1: Confirm Queue State

```bash
# Queue depth and utilization
curl http://localhost:8000/api/v1/jobs/status

# Example response (unhealthy):
# {"queue_depth": 489, "queue_max": 500, "fault_mode": "queue_backlog", "utilization_pct": 97.8}

# Check Prometheus metric directly
curl -s http://localhost:9090/api/v1/query \
  --data-urlencode 'query=job_queue_depth'

# Check drop rate
curl -s http://localhost:9090/api/v1/query \
  --data-urlencode 'query=rate(job_queue_dropped_total[1m])'
```

### Step A2: Grafana Dashboard

1. Open **http://localhost:3000** → **Payment Service Health Dashboard**
2. Check **Job Queue Depth & Drop Rate** panel:
   - `queue_depth` orange line approaching 500
   - `dropped/s` red line > 0
   - `processed/s` should be < `enqueue rate` (backlog building)

### Step A3: Identify Root Cause

```bash
# Check active fault
curl http://localhost:8000/admin/faults
# fault_mode: queue_backlog means workers are sleeping 2s per job instead of 50ms

# Check error logs for worker-side errors
perl scripts/parse_logs.pl --log=logs/app.log --filter="job_" --top=5

# Look for specific worker log pattern
grep -i "job_processed\|queue_full\|worker" logs/app.log | tail -20
```

**Root Cause Checklist**:
- [ ] `queue_backlog` fault active → clear it
- [ ] Worker crash/exception → check for unhandled exceptions in logs
- [ ] DB overloaded → workers waiting for DB connection → check DB latency metrics
- [ ] Job payload too large → excessive serialization time

### Step A4: Mitigation

```bash
# Option 1: Clear the fault (demo environment)
curl -X POST http://localhost:8000/admin/faults/none

# Option 2: Script recovery
bash scripts/recover_incident.sh

# Option 3: PowerShell recovery
.\scripts\run_demo.ps1 -Fault none
```

**Production mitigations**:
1. Scale workers horizontally (add replicas)
2. Increase `WORKER_SLEEP_NORMAL` threshold → alert on worker performance
3. Implement dead-letter queue for jobs exceeding retry limit
4. Add circuit breaker: reject enqueue when utilization > 80%

### Step A5: Verify Queue Drain

```bash
# Poll queue depth every 5 seconds
watch -n 5 'curl -s http://localhost:8000/api/v1/jobs/status'

# Wait for depth to fall below 50
# In Grafana: queue_depth panel should trend down to 0
```

**Resolved** when: `job_queue_depth < 10` and `rate(job_queue_dropped_total[1m]) == 0` for 2 minutes.

---

## Part B: Error Log Spike

### Step B1: Confirm Error Rate

```bash
# Error rate from Prometheus
curl -s http://localhost:9090/api/v1/query \
  --data-urlencode 'query=sum(rate(error_log_entries_total[1m])) by (error_type)'

# Count total errors in log
grep -c '"level":"error"\|ERROR' logs/app.log
```

### Step B2: Run Perl Log Analysis

The Perl log parser is the primary tool for error signature extraction:

```bash
# Full analysis with top-10 error types
perl scripts/parse_logs.pl \
  --log=logs/app.log \
  --out=logs/error_spike_report.json \
  --top=10

# Quick scan of last 1000 lines
perl scripts/parse_logs.pl --tail=1000 --errors-only

# Filter for specific error signature
perl scripts/parse_logs.pl --filter="db_connection_timeout"
perl scripts/parse_logs.pl --filter="Traceback"
```

**Key output sections**:
- **TOP ERROR TYPES** – ranked by frequency; identify dominant error class
- **SLOWEST ENDPOINTS** – error spikes often correlate with latency issues
- **MOST RECENT ERRORS** – last 5 errors with full message

### Step B3: Error Classification

| Error Type (from parse_logs.pl) | Likely Cause | Action |
|--------------------------------|-------------|--------|
| `db_connection_timeout` | DB connection pool exhausted | Check DB connections, increase pool size |
| `payment_gateway_timeout` | Upstream gateway latency | Check external dependency; activate circuit breaker |
| `serialization_failure` | MySQL deadlock | Check long-running transactions; retry logic |
| `redis_connection_error` | Redis unavailable | Restart Redis; check network |
| `http_5xx` | App-level errors | Check application logs for root cause |
| `queue_full` | Queue backlog | Follow Part A of this runbook |

### Step B4: Mitigation

```bash
# 1. Clear log_error_spike fault (demo environment)
curl -X POST http://localhost:8000/admin/faults/none

# 2. Verify error rate subsiding (Grafana + Prometheus)
# error_log_entries_total rate should return to < 0.1/s

# 3. If errors are real (not injected):
#    - Follow the specific error type runbook
#    - Alert the appropriate downstream team
```

### Step B5: Post-Incident Log Collection

```bash
# Save full log analysis JSON for postmortem
perl scripts/parse_logs.pl \
  --log=logs/app.log \
  --out=logs/postmortem_log_snapshot_$(date +%Y%m%d_%H%M).json \
  --top=20

# Archive the log file
cp logs/app.log logs/archive/app_$(date +%Y%m%d_%H%M).log
```

---

## Escalation

| Condition | Action |
|-----------|--------|
| Queue doesn't drain after 10 min | Restart app container; page backend lead |
| Error rate > 50% for > 2 min | P0 incident; page CTO; consider feature flag disable |
| Stack traces from DB deadlocks | Page DBA; check `SHOW ENGINE INNODB STATUS` |
| Cannot determine error source | Collect `logs/app.log` + `benchmark_report.json`; escalate |

---

## Related

- [Slow SQL Join Runbook](runbook-slow-sql-join.md)
- [Postmortem: 2026 Payment Latency](postmortem-2026-payment-latency.md)
- [Perl Log Analyser](../scripts/parse_logs.pl)
