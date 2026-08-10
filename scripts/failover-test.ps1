# =============================================================================
# Automated Failover Test Script for PostgreSQL Patroni Cluster (PowerShell)
# =============================================================================

$GrafanaUrl = "http://localhost:3000/api/annotations"
$PostgresUser = "postgres"
$PostgresDb = "postgres"
$MaxTimeoutSeconds = 60

Write-Host "======================================================================" -ForegroundColor Cyan
Write-Host "          PostgreSQL HA Cluster Automated Failover Simulation          " -ForegroundColor Cyan
Write-Host "======================================================================" -ForegroundColor Cyan

# Step 1: Discover Leader Node
Write-Host "[1/6] Discovering current cluster leader..." -ForegroundColor Yellow
$PrimaryNode = ""
$Nodes = @("patroni-node1", "patroni-node2", "patroni-node3")
$Ports = @{ "patroni-node1" = 8001; "patroni-node2" = 8002; "patroni-node3" = 8003 }

foreach ($node in $Nodes) {
    $port = $Ports[$node]
    try {
        $resp = Invoke-RestMethod -Uri "http://localhost:${port}/patroni" -TimeoutSec 2 -ErrorAction SilentlyContinue
        if ($resp.role -eq "master" -or $resp.role -eq "primary") {
            $PrimaryNode = $node
            break
        }
    } catch {}
}

if (-not $PrimaryNode) {
    Write-Host "ERROR: Could not detect an active cluster leader!" -ForegroundColor Red
    exit 1
}

Write-Host "  -> Current Leader Node: $PrimaryNode" -ForegroundColor Green

# Step 2: Write checkpoint record
$Timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
$TestValue = "pre-failover-checkpoint-$Timestamp"

Write-Host "[2/6] Writing pre-failover checkpoint row..." -ForegroundColor Yellow
docker exec -i $PrimaryNode psql -U $PostgresUser -d $PostgresDb -c "CREATE TABLE IF NOT EXISTS failover_test (id SERIAL PRIMARY KEY, val TEXT, created_at TIMESTAMP DEFAULT NOW());" | Out-Null
docker exec -i $PrimaryNode psql -U $PostgresUser -d $PostgresDb -c "INSERT INTO failover_test (val) VALUES ('$TestValue');" | Out-Null
Write-Host "  -> Successfully committed row: '$TestValue'" -ForegroundColor Green

# Step 3: Push Grafana Annotation
Write-Host "[3/6] Sending Grafana visual failover annotation marker..." -ForegroundColor Yellow
try {
    $Body = @{
        text = "FAILOVER TEST: Primary $PrimaryNode killed"
        tags = @("failover")
        dashboardUID = "postgres-ha-dash"
    } | ConvertTo-Json

    $Headers = @{
        Authorization = "Basic " + [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes("admin:admin"))
    }
    Invoke-RestMethod -Uri $GrafanaUrl -Method Post -Headers $Headers -ContentType "application/json" -Body $Body -TimeoutSec 2 | Out-Null
    Write-Host "  -> Grafana annotation created successfully." -ForegroundColor Green
} catch {
    Write-Host "  -> (Grafana annotation skipped or pending)" -ForegroundColor Gray
}

# Step 4: Kill Primary Container
Write-Host "[4/6] Killing primary container ($PrimaryNode)..." -ForegroundColor Red
$StartTime = Get-Date
docker kill $PrimaryNode | Out-Null

# Step 5: Poll for new leader election with strict timeout cutoff
Write-Host "[5/6] Polling HAProxy / Patroni for new leader election (Max timeout: ${MaxTimeoutSeconds}s)..." -ForegroundColor Yellow
$NewPrimary = ""
$Elapsed = 0

while ($true) {
    $Elapsed = [math]::Round(((Get-Date) - $StartTime).TotalSeconds)

    if ($Elapsed -ge $MaxTimeoutSeconds) {
        Write-Host ""
        Write-Host "======================================================================" -ForegroundColor Red
        Write-Host "  FAILOVER FAILED — no healthy nodes elected within ${MaxTimeoutSeconds} seconds!" -ForegroundColor Red
        Write-Host "======================================================================" -ForegroundColor Red
        exit 1
    }

    foreach ($node in $Nodes) {
        if ($node -eq $PrimaryNode) { continue }
        $port = $Ports[$node]
        try {
            $resp = Invoke-RestMethod -Uri "http://localhost:${port}/patroni" -TimeoutSec 2 -ErrorAction SilentlyContinue
            if ($resp.role -eq "master" -or $resp.role -eq "primary") {
                $test = docker exec -i $node psql -U $PostgresUser -d $PostgresDb -c "SELECT 1;" 2>$null
                if ($LASTEXITCODE -eq 0) {
                    $NewPrimary = $node
                    break
                }
            }
        } catch {}
    }

    if ($NewPrimary) { break }

    Write-Host "  -> Polling... T+${Elapsed}s (waiting for election & write availability)" -ForegroundColor Gray
    Start-Sleep -Seconds 1
}

Write-Host "  -> NEW LEADER PROMOTED & SERVING WRITES: $NewPrimary in ${Elapsed} seconds!" -ForegroundColor Green

# Step 6: Verify Zero Data Loss
Write-Host "[6/6] Verifying pre-failure data row persistence on $NewPrimary..." -ForegroundColor Yellow
$FetchedVal = (docker exec -i $NewPrimary psql -U $PostgresUser -d $PostgresDb -t -c "SELECT val FROM failover_test WHERE val = '$TestValue';").Trim()

$DataLoss = "NO (Zero Data Loss)"
if ($FetchedVal -ne $TestValue) {
    $DataLoss = "YES (Data Mismatch)"
}

Write-Host ""
Write-Host "======================================================================" -ForegroundColor Cyan
Write-Host "                     FAILOVER TEST RESULTS SUMMARY                    " -ForegroundColor Cyan
Write-Host "======================================================================" -ForegroundColor Cyan
Write-Host "  Old Primary Killed:   $PrimaryNode"
Write-Host "  New Primary Promoted: $NewPrimary"
Write-Host "  Failover Duration:    $Elapsed seconds"
Write-Host "  Data Loss Detected:   $DataLoss" -ForegroundColor Green
Write-Host "======================================================================" -ForegroundColor Cyan
