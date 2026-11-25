#!/usr/bin/env bash
# =============================================================================
# simulate_incident.sh – Trigger a production incident simulation
# =============================================================================
# Usage:
#   bash scripts/simulate_incident.sh [fault_type] [duration_seconds]
#
#   fault_type: slow_sql_join | queue_backlog | log_error_spike | high_latency
#   Default  : slow_sql_join
#   Duration : seconds to run load before analysis (default: 60)
#
# What it does:
#   1. Activates the fault via the app's /admin/faults API
#   2. Sends concurrent traffic to trigger symptoms
#   3. Runs parse_logs.pl to capture log signatures
#   4. Displays Prometheus alert status
#   5. Prints recovery instructions
# =============================================================================

set -euo pipefail

# ── Configurable ──────────────────────────────────────────────
APP_URL="${APP_URL:-http://localhost:8000}"
FAULT="${1:-slow_sql_join}"
DURATION="${2:-60}"
CONCURRENCY=10
LOG_FILE="../logs/app.log"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

VALID_FAULTS=("slow_sql_join" "queue_backlog" "log_error_spike" "high_latency" "none")

# ── Colours ───────────────────────────────────────────────────
RED='\033[0;31m'; YELLOW='\033[1;33m'; GREEN='\033[0;32m'
CYAN='\033[0;36m'; NC='\033[0m'; BOLD='\033[1m'

separator() { echo -e "${CYAN}$( printf '─%.0s' {1..72} )${NC}"; }

log_info()  { echo -e "${GREEN}[INFO]${NC}  $*"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
log_error() { echo -e "${RED}[ERROR]${NC} $*"; }
log_step()  { separator; echo -e "${BOLD}${CYAN}  STEP: $*${NC}"; separator; }

# ── Validate fault ────────────────────────────────────────────
valid=0
for f in "${VALID_FAULTS[@]}"; do [ "$f" = "$FAULT" ] && valid=1; done
if [ $valid -eq 0 ]; then
    log_error "Unknown fault: '$FAULT'"
    echo "  Valid faults: ${VALID_FAULTS[*]}"
    exit 1
fi

echo ""
echo -e "${RED}${BOLD}╔══════════════════════════════════════════════════════════════╗${NC}"
echo -e "${RED}${BOLD}║      PRODUCTION INCIDENT SIMULATION – FAULT INJECTION        ║${NC}"
echo -e "${RED}${BOLD}╚══════════════════════════════════════════════════════════════╝${NC}"
echo ""
log_info "Fault type  : ${RED}${BOLD}${FAULT}${NC}"
log_info "App URL     : $APP_URL"
log_info "Duration    : ${DURATION}s"
log_info "Concurrency : ${CONCURRENCY} requests"
echo ""

# ── Wait for app readiness ────────────────────────────────────
log_step "1. Verifying app is healthy"
max_wait=30
waited=0
until curl -sf "$APP_URL/health" > /dev/null 2>&1; do
    if [ $waited -ge $max_wait ]; then
        log_error "App not reachable at $APP_URL after ${max_wait}s"
        log_warn  "Make sure: docker compose up -d"
        exit 1
    fi
    echo -n "."
    sleep 2; waited=$((waited + 2))
done
echo ""
log_info "App is healthy ✓"
CURRENT_FAULT=$(curl -sf "$APP_URL/admin/faults" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('fault_mode','?'))" 2>/dev/null || echo "unknown")
log_info "Current fault mode: $CURRENT_FAULT"

# ── Activate fault ────────────────────────────────────────────
log_step "2. Injecting fault: ${FAULT}"
RESPONSE=$(curl -sf -X POST "$APP_URL/admin/faults/${FAULT}" -H "Content-Type: application/json" || true)
echo "  API response: $RESPONSE"
sleep 1

# ── Generate traffic ──────────────────────────────────────────
log_step "3. Generating traffic load for ${DURATION}s"
log_info "Sending requests to: payments/initiate, transactions/history, jobs/enqueue"

end_time=$((SECONDS + DURATION))
req_count=0
err_count=0

while [ $SECONDS -lt $end_time ]; do
    for i in $(seq 1 $CONCURRENCY); do
        (
            UID_VAL=$((RANDOM % 200 + 1))
            MID_VAL=$((RANDOM % 50 + 1))
            AMT=$((RANDOM % 9900 + 100))

            # Payment initiation
            curl -sf -X POST "$APP_URL/api/v1/payments/initiate" \
                -H "Content-Type: application/json" \
                -d "{\"user_id\":${UID_VAL},\"merchant_id\":${MID_VAL},\"amount\":${AMT}}" \
                > /dev/null 2>&1 || true

            # Transaction history
            curl -sf "$APP_URL/api/v1/transactions/history?user_id=${UID_VAL}&limit=20" \
                > /dev/null 2>&1 || true

            # Job enqueue
            curl -sf -X POST "$APP_URL/api/v1/jobs/enqueue" \
                -H "Content-Type: application/json" \
                -d "{\"job_type\":\"settlement_process\",\"payload\":{\"user_id\":${UID_VAL}}}" \
                > /dev/null 2>&1 || true
        ) &
    done
    wait
    req_count=$((req_count + CONCURRENCY * 3))
    printf "\r  Requests sent: %-6d | Time remaining: %ds   " $req_count $((end_time - SECONDS))
    sleep 0.5
done
echo ""
log_info "Traffic generation complete. Total requests: ~$req_count"

# ── Queue status ──────────────────────────────────────────────
log_step "4. Checking queue status"
QUEUE_STATUS=$(curl -sf "$APP_URL/api/v1/jobs/status" 2>/dev/null || echo '{}')
echo "  $QUEUE_STATUS"

# ── Log analysis ──────────────────────────────────────────────
log_step "5. Running log analysis (parse_logs.pl)"
if command -v perl > /dev/null 2>&1 && [ -f "${SCRIPT_DIR}/parse_logs.pl" ]; then
    perl "${SCRIPT_DIR}/parse_logs.pl" \
        --log="${SCRIPT_DIR}/${LOG_FILE}" \
        --out="${SCRIPT_DIR}/../logs/incident_report.json" \
        --top=5 2>/dev/null || {
        log_warn "parse_logs.pl encountered an error (log may be empty)"
    }
else
    log_warn "perl not found or parse_logs.pl missing – skipping log analysis"
fi

# ── Summary ───────────────────────────────────────────────────
log_step "6. Incident Summary"
echo ""
echo -e "  ${RED}INCIDENT ACTIVE${NC}"
echo "  Fault          : $FAULT"
echo "  Started        : $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
echo ""
echo "  DASHBOARDS:"
echo "    Grafana   → http://localhost:3000  (admin / admin123)"
echo "    Prometheus → http://localhost:9090/alerts"
echo "    App Metrics → http://localhost:8000/metrics"
echo ""
echo "  TO RECOVER:"
echo "    bash scripts/recover_incident.sh"
echo ""
echo "  LOG REPORT:"
echo "    cat logs/incident_report.json | python3 -m json.tool"
separator
