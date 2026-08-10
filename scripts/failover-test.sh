#!/usr/bin/env bash
# =============================================================================
# Automated Failover Test Script for PostgreSQL Patroni Cluster
# =============================================================================
set -e

# Configuration
GRAFANA_URL="http://localhost:3000/api/annotations"
PGBOUNCER_HOST="localhost"
PGBOUNCER_PORT="6432"
POSTGRES_USER="postgres"
POSTGRES_DB="postgres"
MAX_TIMEOUT=60

echo "======================================================================"
echo "          PostgreSQL HA Cluster Automated Failover Simulation          "
echo "======================================================================"

# Step 1: Identify current primary node using Patroni REST API
echo "[1/6] Discovering current cluster leader..."
PRIMARY_NODE=""
for node in patroni-node1 patroni-node2 patroni-node3; do
    port=""
    case $node in
        patroni-node1) port=8001 ;;
        patroni-node2) port=8002 ;;
        patroni-node3) port=8003 ;;
    esac
    
    role=$(curl -s --max-time 2 "http://localhost:${port}/patroni" | jq -r '.role // empty' 2>/dev/null || true)
    if [ "$role" = "master" ] || [ "$role" = "primary" ]; then
        PRIMARY_NODE=$node
        break
    fi
done

if [ -z "$PRIMARY_NODE" ]; then
    echo "ERROR: Could not detect an active cluster leader via Patroni REST API!"
    exit 1
fi

echo "  -> Current Leader Node: ${PRIMARY_NODE}"

# Step 2: Write timestamped record before failure via PgBouncer
TIMESTAMP=$(date +"%Y-%m-%d %H:%M:%S")
TEST_VALUE="pre-failover-checkpoint-${TIMESTAMP}"

echo "[2/6] Writing pre-failover data row to PgBouncer (${PGBOUNCER_HOST}:${PGBOUNCER_PORT})..."
docker exec -i ${PRIMARY_NODE} psql -U ${POSTGRES_USER} -d ${POSTGRES_DB} -c \
    "CREATE TABLE IF NOT EXISTS failover_test (id SERIAL PRIMARY KEY, val TEXT, created_at TIMESTAMP DEFAULT NOW());" > /dev/null

docker exec -i ${PRIMARY_NODE} psql -U ${POSTGRES_USER} -d ${POSTGRES_DB} -c \
    "INSERT INTO failover_test (val) VALUES ('${TEST_VALUE}');" > /dev/null

echo "  -> Successfully committed row: '${TEST_VALUE}'"

# Step 3: Push Grafana annotation for visual dashboard timeline tracking
echo "[3/6] Sending Grafana visual failover annotation marker..."
curl -s --max-time 2 -X POST "${GRAFANA_URL}" \
    -H "Content-Type: application/json" \
    -u "admin:admin" \
    -d "{\"text\":\"FAILOVER TEST: Primary ${PRIMARY_NODE} killed\",\"tags\":[\"failover\"],\"dashboardUID\":\"postgres-ha-dash\"}" > /dev/null || true
echo "  -> Grafana annotation created."

# Step 4: Kill the primary container & start timer
echo "[4/6] Killing primary container (${PRIMARY_NODE})..."
START_TIME=$(date +%s)
docker kill ${PRIMARY_NODE} > /dev/null

echo "[5/6] Polling HAProxy / Patroni for new leader election (Max timeout: ${MAX_TIMEOUT}s)..."
NEW_PRIMARY=""
ELAPSED=0

while true; do
    CURRENT_TIME=$(date +%s)
    ELAPSED=$((CURRENT_TIME - START_TIME))

    if [ $ELAPSED -ge $MAX_TIMEOUT ]; then
        echo ""
        echo "======================================================================"
        echo "  FAILOVER FAILED — no healthy nodes elected within ${MAX_TIMEOUT} seconds!"
        echo "======================================================================"
        exit 1
    fi

    for node in patroni-node1 patroni-node2 patroni-node3; do
        if [ "$node" = "$PRIMARY_NODE" ]; then
            continue
        fi
        
        port=""
        case $node in
            patroni-node1) port=8001 ;;
            patroni-node2) port=8002 ;;
            patroni-node3) port=8003 ;;
        esac

        role=$(curl -s --max-time 2 "http://localhost:${port}/patroni" | jq -r '.role // empty' 2>/dev/null || true)
        if [ "$role" = "master" ] || [ "$role" = "primary" ]; then
            if docker exec -i ${node} psql -U ${POSTGRES_USER} -d ${POSTGRES_DB} -c "SELECT 1;" > /dev/null 2>&1; then
                NEW_PRIMARY=$node
                break 2
            fi
        fi
    done
    
    echo "  -> Polling... T+${ELAPSED}s (waiting for election & write availability)"
    sleep 1
done

FAILOVER_DURATION=$ELAPSED
echo "  -> NEW LEADER PROMOTED & SERVING WRITES: ${NEW_PRIMARY} in ${FAILOVER_DURATION} seconds!"

# Step 5: Verify pre-failure row on new primary (Zero Data Loss Check)
echo "[6/6] Verifying pre-failure data row persistence on ${NEW_PRIMARY}..."
FETCHED_VAL=$(docker exec -i ${NEW_PRIMARY} psql -U ${POSTGRES_USER} -d ${POSTGRES_DB} -t -c \
    "SELECT val FROM failover_test WHERE val = '${TEST_VALUE}';" | tr -d '[:space:]')

DATA_LOSS="NO"
if [ "$FETCHED_VAL" = "$TEST_VALUE" ]; then
    DATA_LOSS="NO (Zero Data Loss)"
else
    DATA_LOSS="YES (Data mismatch)"
fi

# Step 6: Summary Report
echo ""
echo "======================================================================"
echo "                     FAILOVER TEST RESULTS SUMMARY                    "
echo "======================================================================"
echo "  Old Primary Killed:   ${PRIMARY_NODE}"
echo "  New Primary Promoted: ${NEW_PRIMARY}"
echo "  Failover Duration:    ${FAILOVER_DURATION} seconds"
echo "  Data Loss Detected:   ${DATA_LOSS}"
echo "======================================================================"
echo ""
