# =============================================================================
# run_demo.ps1 – Windows PowerShell Demo Runner
# =============================================================================
# Full end-to-end demo for the Digital Payment Service Observability Lab
#
# USAGE:
#   .\scripts\run_demo.ps1 [-Fault slow_sql_join] [-Duration 60] [-ApplyIndex]
#
# PREREQUISITES:
#   - Docker Desktop running
#   - docker compose v2
#   - Python 3.x on PATH (for db_benchmark.py)
#   - curl.exe (Windows 10+ built-in) or install via winget
# =============================================================================

param(
    [ValidateSet("slow_sql_join","queue_backlog","log_error_spike","high_latency","none")]
    [string]$Fault = "slow_sql_join",
    [int]$Duration = 60,
    [int]$Concurrency = 8,
    [switch]$ApplyIndex,
    [switch]$SkipBuild,
    [string]$AppUrl = "http://localhost:8000"
)

$ErrorActionPreference = "Stop"

# ── Helper functions ──────────────────────────────────────────
function Write-Banner($msg, $color = "Cyan") {
    $line = "-" * 70
    Write-Host "`n$line" -ForegroundColor $color
    Write-Host "  $msg" -ForegroundColor $color
    Write-Host "$line" -ForegroundColor $color
}

function Write-Step($n, $msg) {
    Write-Host "`n[Step $n] " -ForegroundColor Yellow -NoNewline
    Write-Host $msg -ForegroundColor White
}

function Invoke-AppAPI($method, $path, $body = $null) {
    $uri = "$AppUrl$path"
    try {
        if ($body) {
            $resp = Invoke-RestMethod -Method $method -Uri $uri `
                -ContentType "application/json" -Body ($body | ConvertTo-Json) -TimeoutSec 10
        } else {
            $resp = Invoke-RestMethod -Method $method -Uri $uri -TimeoutSec 10
        }
        return $resp
    } catch {
        Write-Host "  [WARN] API call failed: $uri – $($_.Exception.Message)" -ForegroundColor Yellow
        return $null
    }
}

# ─────────────────────────────────────────────────────────────
Write-Host @"

╔══════════════════════════════════════════════════════════════╗
║   Digital Payment Service – Incident Demo Runner             ║
║   Fault: $Fault
╚══════════════════════════════════════════════════════════════╝
"@ -ForegroundColor Red

# ── Step 1: Start Docker Compose ─────────────────────────────
Write-Step 1 "Starting Docker Compose services"
Push-Location (Split-Path $PSScriptRoot -Parent)

if (-not $SkipBuild) {
    Write-Host "  Running: docker compose up --build -d" -ForegroundColor Gray
    docker compose up --build -d
    if ($LASTEXITCODE -ne 0) { throw "docker compose up failed" }
} else {
    Write-Host "  Running: docker compose up -d (skipping build)" -ForegroundColor Gray
    docker compose up -d
}

# ── Step 2: Wait for app health ───────────────────────────────
Write-Step 2 "Waiting for app to become healthy"
$maxWait = 120; $waited = 0
do {
    Start-Sleep -Seconds 3; $waited += 3
    try {
        $health = Invoke-RestMethod -Uri "$AppUrl/health" -TimeoutSec 5
        Write-Host "  Health: $($health.status) | Fault: $($health.fault_mode)" -ForegroundColor Green
        break
    } catch {
        Write-Host "  Waiting… ($waited/$maxWait s)" -ForegroundColor Gray
    }
} while ($waited -lt $maxWait)
if ($waited -ge $maxWait) { throw "App did not become healthy within ${maxWait}s" }

# ── Step 3: Inject fault ──────────────────────────────────────
Write-Step 3 "Injecting fault: $Fault"
$faultResp = Invoke-AppAPI POST "/admin/faults/$Fault"
Write-Host "  Response: $($faultResp | ConvertTo-Json -Compress)" -ForegroundColor Yellow

# ── Step 4: Generate traffic ──────────────────────────────────
Write-Step 4 "Generating traffic load for ${Duration}s (concurrency: $Concurrency)"
$endTime = (Get-Date).AddSeconds($Duration)
$totalReqs = 0

Write-Host "  Sending payment, history, and job requests…" -ForegroundColor Gray

$jobs = @()
while ((Get-Date) -lt $endTime) {
    for ($i = 0; $i -lt $Concurrency; $i++) {
        $uid = Get-Random -Minimum 1 -Maximum 200
        $mid = Get-Random -Minimum 1 -Maximum 50
        $amt = Get-Random -Minimum 100 -Maximum 10000

        $jobs += Start-Job -ScriptBlock {
            param($AppUrl, $uid, $mid, $amt)
            try { Invoke-RestMethod -Method POST -Uri "$AppUrl/api/v1/payments/initiate" `
                -ContentType "application/json" `
                -Body "{`"user_id`":$uid,`"merchant_id`":$mid,`"amount`":$amt}" `
                -TimeoutSec 15 | Out-Null } catch {}
            try { Invoke-RestMethod -Uri "$AppUrl/api/v1/transactions/history?user_id=$uid&limit=20" `
                -TimeoutSec 15 | Out-Null } catch {}
            try { Invoke-RestMethod -Method POST -Uri "$AppUrl/api/v1/jobs/enqueue" `
                -ContentType "application/json" `
                -Body "{`"job_type`":`"settlement`",`"payload`":{`"uid`":$uid}}" `
                -TimeoutSec 5 | Out-Null } catch {}
        } -ArgumentList $AppUrl, $uid, $mid, $amt
        $totalReqs += 3
    }

    # Clean up finished jobs to avoid memory bloat
    $jobs = $jobs | Where-Object { $_.State -eq "Running" }
    $remaining = [int]($endTime - (Get-Date)).TotalSeconds
    Write-Host "`r  Requests: $totalReqs | Queue: $(try{(Invoke-RestMethod "$AppUrl/api/v1/jobs/status" -TimeoutSec 3).queue_depth}catch{'?'}) | ${remaining}s remaining  " -NoNewline
    Start-Sleep -Milliseconds 500
}
Write-Host ""
Get-Job | Wait-Job | Out-Null
Get-Job | Remove-Job
Write-Host "  Traffic complete. Total requests ≈ $totalReqs" -ForegroundColor Green

# ── Step 5: Check queue depth ─────────────────────────────────
Write-Step 5 "Queue status"
$qs = Invoke-AppAPI GET "/api/v1/jobs/status"
if ($qs) {
    Write-Host "  Depth: $($qs.queue_depth)/$($qs.queue_max) ($($qs.utilization_pct)% utilization)" -ForegroundColor Cyan
}

# ── Step 6: Run Perl log analysis ────────────────────────────
Write-Step 6 "Running parse_logs.pl log analysis"
$perlPath = Get-Command perl -ErrorAction SilentlyContinue
if ($perlPath) {
    $logFile   = ".\logs\app.log"
    $reportOut = ".\logs\incident_report.json"
    if (Test-Path $logFile) {
        perl ".\scripts\parse_logs.pl" --log=$logFile --out=$reportOut --top=5
    } else {
        Write-Host "  [WARN] Log file not found: $logFile" -ForegroundColor Yellow
    }
} else {
    Write-Host "  [SKIP] perl not found on PATH – install Strawberry Perl to enable log analysis" -ForegroundColor Yellow
}

# ── Step 7: Apply DB fix (optional) ──────────────────────────
if ($ApplyIndex) {
    Write-Step 7 "Running db_benchmark.py – applying composite index"
    $pythonPath = Get-Command python -ErrorAction SilentlyContinue
    if ($pythonPath) {
        python .\scripts\db_benchmark.py `
            --host localhost --user payments_user --password payments_pass `
            --db payments_db --runs 10 --keep-index `
            --json-out .\logs\benchmark_report.json
        Write-Host "  Benchmark complete." -ForegroundColor Green
    } else {
        Write-Host "  [SKIP] python not found on PATH" -ForegroundColor Yellow
    }
} else {
    Write-Step 7 "DB index fix (skipped – use -ApplyIndex to run benchmark)"
    Write-Host "  Run:  .\scripts\run_demo.ps1 -Fault slow_sql_join -ApplyIndex" -ForegroundColor Gray
}

# ── Step 8: Recover ───────────────────────────────────────────
Write-Step 8 "Clearing fault (recovery)"
$rec = Invoke-AppAPI POST "/admin/faults/none"
Write-Host "  Fault cleared: $($rec | ConvertTo-Json -Compress)" -ForegroundColor Green

# ── Summary ───────────────────────────────────────────────────
Write-Banner "DEMO COMPLETE" "Green"
Write-Host @"

  Fault simulated : $Fault
  Duration        : ${Duration}s
  Requests sent   : ~$totalReqs

  DASHBOARDS:
    Grafana     → http://localhost:3000  (admin / admin123)
    Prometheus  → http://localhost:9090/alerts
    App health  → $AppUrl/health
    App metrics → $AppUrl/metrics

  REPORTS (in .\logs\):
    incident_report.json   – Perl log analysis
    benchmark_report.json  – DB benchmark (if -ApplyIndex used)

  NEXT STEPS:
    1. Open Grafana and inspect the Service Health dashboard
    2. Check fired alerts in Prometheus /alerts
    3. Review docs\postmortem-2026-payment-latency.md
    4. Run:  .\scripts\run_demo.ps1 -Fault queue_backlog
"@ -ForegroundColor Cyan

Pop-Location
