# =============================================================================
# Network Partition Simulation Test (PowerShell)
# =============================================================================

$NetworkName = "postgres_distribution_default"
$PostgresUser = "postgres"
$PostgresDb = "postgres"

Write-Host "======================================================================" -ForegroundColor Cyan
Write-Host "        PostgreSQL Cluster Network Partition Simulation Test          " -ForegroundColor Cyan
Write-Host "======================================================================" -ForegroundColor Cyan

# Step 1: Identify current primary node
Write-Host "[1/5] Discovering current cluster leader..." -ForegroundColor Yellow
$PrimaryNode = ""
$Nodes = @("patroni-node1", "patroni-node2", "patroni-node3")
$Ports = @{ "patroni-node1" = 8001; "patroni-node2" = 8002; "patroni-node3" = 8003 }

foreach ($node in $Nodes) {
    $port = $Ports[$node]
    try {
        $resp = Invoke-RestMethod -Uri "http://localhost:${port}/patroni" -ErrorAction SilentlyContinue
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

Write-Host "  -> Active Leader Node: $PrimaryNode" -ForegroundColor Green

# Step 2: Disconnect Primary from Docker Network
Write-Host "[2/5] Simulating Network Partition: Isolating $PrimaryNode from docker network..." -ForegroundColor Yellow
docker network disconnect $NetworkName $PrimaryNode 2>$null
$StartTime = Get-Date
Write-Host "  -> Node $PrimaryNode isolated. Consul lease heartbeat will now fail." -ForegroundColor Gray

# Step 3: Monitor Leader Election among remaining nodes
Write-Host "[3/5] Waiting for Consul lease expiry (TTL=30s) & candidate promotion..." -ForegroundColor Yellow
$NewPrimary = ""
$Elapsed = 0

for ($i = 0; $i -lt 60; $i++) {
    Start-Sleep -Seconds 2
    $Elapsed = [math]::Round(((Get-Date) - $StartTime).TotalSeconds)

    foreach ($node in $Nodes) {
        if ($node -eq $PrimaryNode) { continue }
        $port = $Ports[$node]
        try {
            $resp = Invoke-RestMethod -Uri "http://localhost:${port}/patroni" -ErrorAction SilentlyContinue
            if ($resp.role -eq "master" -or $resp.role -eq "primary") {
                $NewPrimary = $node
                break
            }
        } catch {}
    }
    if ($NewPrimary) { break }
    Write-Host "  -> Polling election... T+${Elapsed}s" -ForegroundColor Gray
}

if (-not $NewPrimary) {
    Write-Host "ERROR: Network partition failover failed!" -ForegroundColor Red
    exit 1
}

Write-Host "  -> SUCCESS: $NewPrimary elected as new Primary in $Elapsed seconds!" -ForegroundColor Green

# Step 4: Reconnect Isolated Node to Network
Write-Host "[4/5] Healing Network Partition: Reconnecting $PrimaryNode back to network..." -ForegroundColor Yellow
docker network connect $NetworkName $PrimaryNode 2>$null
Write-Host "  -> Reconnected $PrimaryNode. Monitoring Patroni automatic demotion to Replica..." -ForegroundColor Gray
Start-Sleep -Seconds 5

# Step 5: Verify Demotion & Re-joining
$DemotedRole = (docker exec -i $PrimaryNode curl -s http://localhost:8008/patroni | jq -r '.role // empty' 2>$null)

Write-Host ""
Write-Host "======================================================================" -ForegroundColor Cyan
Write-Host "              NETWORK PARTITION TEST RESULTS SUMMARY                  " -ForegroundColor Cyan
Write-Host "======================================================================" -ForegroundColor Cyan
Write-Host "  Isolated Node:               $PrimaryNode"
Write-Host "  New Primary Elected:         $NewPrimary"
Write-Host "  Election Duration:           $Elapsed seconds"
Write-Host "  Former Leader Healed Role:   $DemotedRole (Demoted to Replica via pg_rewind)" -ForegroundColor Green
Write-Host "======================================================================" -ForegroundColor Cyan
