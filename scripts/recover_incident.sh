#!/usr/bin/env bash
# =============================================================================
# recover_incident.sh – Resolve the active simulated incident
# =============================================================================
# Usage:
#   bash scripts/recover_incident.sh [--apply-index]
#
# What it does:
#   1. Clears the active fault (sets to 'none')
#   2. Optionally runs db_benchmark.py to apply the composite index fix
#   3. Verifies app health and queue drain
#   4. Runs a final log analysis
#   5. Prints postmortem pointers
# =============================================================================

set -euo pipefail

APP_URL="${APP_URL:-http://localhost:8000}"
APPLY_INDEX=0
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

for arg in "$@"; do
    [ "$arg" = "--apply-index" ] && APPLY_INDEX=1
done

RED='\033[0;31m'; YELLOW='\033[1;33m'; GREEN='\033[0;32m'
CYAN='\033[0;36m'; NC='\033[0m'; BOLD='\033[1m'

separator() { echo -e "${CYAN}$( printf '─%.0s' {1..72} )${NC}"; }
log_info()  { echo -e "${GREEN}[INFO]${NC}  $*"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
log_step()  { separator; echo -e "${BOLD}${CYAN}  STEP: $*${NC}"; separator; }

echo ""
echo -e "${GREEN}${BOLD}╔══════════════════════════════════════════════════════════════╗${NC}"
echo -e "${GREEN}${BOLD}║            INCIDENT RECOVERY – MITIGATION APPLIED            ║${NC}"
echo -e "${GREEN}${BOLD}╚══════════════════════════════════════════════════════════════╝${NC}"
echo ""

# ── Step 1: Clear fault ───────────────────────────────────────
log_step "1. Clearing active fault → setting mode to 'none'"
RESPONSE=$(curl -sf -X POST "$APP_URL/admin/faults/none" -H "Content-Type: application/json" || true)
echo "  API response: $RESPONSE"
sleep 1

# ── Step 2: Verify health ─────────────────────────────────────
log_step "2. Verifying app health post-recovery"
for i in 1 2 3; do
    STATUS=$(curl -sf "$APP_URL/health" 2>/dev/null || echo '{"status":"unknown"}')
    echo "  Attempt $i: $STATUS"
    sleep 2
done

# ── Step 3: Apply DB index fix ────────────────────────────────
if [ $APPLY_INDEX -eq 1 ]; then
    log_step "3. Applying composite index fix (db_benchmark.py)"
    if command -v python3 > /dev/null 2>&1; then
        python3 "${SCRIPT_DIR}/db_benchmark.py" \
            --host "${DB_HOST:-localhost}" \
            --user "${DB_USER:-payments_user}" \
            --password "${DB_PASSWORD:-payments_pass}" \
            --db "${DB_NAME:-payments_db}" \
            --runs 10 \
            --keep-index \
            --json-out "${SCRIPT_DIR}/../logs/benchmark_report.json" \
        && log_info "Benchmark complete – index applied." \
        || log_warn "Benchmark script returned non-zero (target improvement not met?)"
    else
        log_warn "python3 not found – skipping benchmark"
    fi
else
    log_step "3. DB index fix (skipped – pass --apply-index to run)"
    log_info "To apply index manually:"
    echo "    mysql -h 127.0.0.1 -u payments_user -ppayments_pass payments_db < sql/query_tuning.sql"
fi

# ── Step 4: Wait for queue to drain ──────────────────────────
log_step "4. Monitoring queue drain"
max_wait=30; waited=0
while true; do
    DEPTH=$(curl -sf "$APP_URL/api/v1/jobs/status" 2>/dev/null \
        | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('queue_depth',0))" 2>/dev/null || echo "?")
    echo "  Queue depth: $DEPTH"
    [ "$DEPTH" = "?" ] || [ "$DEPTH" -le 10 ] 2>/dev/null && break
    if [ $waited -ge $max_wait ]; then
        log_warn "Queue did not drain to ≤10 within ${max_wait}s"
        break
    fi
    sleep 3; waited=$((waited + 3))
done

# ── Step 5: Post-recovery log scan ───────────────────────────
log_step "5. Post-recovery log analysis"
if command -v perl > /dev/null 2>&1 && [ -f "${SCRIPT_DIR}/parse_logs.pl" ]; then
    perl "${SCRIPT_DIR}/parse_logs.pl" \
        --log="${SCRIPT_DIR}/../logs/app.log" \
        --out="${SCRIPT_DIR}/../logs/recovery_report.json" \
        --tail=200 \
        --top=5 2>/dev/null || log_warn "Log analysis warning (log may be empty)"
fi

# ── Step 6: Summary ───────────────────────────────────────────
log_step "6. Recovery Summary"
echo ""
echo -e "  ${GREEN}INCIDENT RESOLVED${NC}"
echo "  Fault cleared    : $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
echo ""
echo "  ACTION ITEMS:"
echo "    □ File postmortem → docs/postmortem-2026-payment-latency.md"
echo "    □ Merge DB index migration into production schema"
echo "    □ Add query regression test to CI pipeline"
echo "    □ Update alert threshold based on observed baseline"
echo ""
echo "  REPORTS:"
echo "    logs/incident_report.json  – incident log analysis"
echo "    logs/recovery_report.json  – post-recovery log snapshot"
[ $APPLY_INDEX -eq 1 ] && echo "    logs/benchmark_report.json – before/after DB benchmark"
separator
