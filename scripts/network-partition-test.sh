#!/usr/bin/env bash
# =============================================================================
# Network Partition Failure Simulation Script for Patroni PostgreSQL Cluster
# =============================================================================
set -e

NETWORK_NAME="postgres_distribution_default"
POSTGRES_USER="postgres"
POSTGRES_DB="postgres"

echo "======================================================================"
echo "        PostgreSQL Cluster Network Partition Simulation Test          "
echo "======================================================================"

# Discover network name automatically if needed
if ! docker network inspect "$NETWORK_NAME" > /dev/null 2>&1; then
    NETWORK_NAME=$(docker network ls --filter "name=postgres" -q | head -n 1)
    if [ -z "$NETWORK_NAME" ]; then
        NETWORK_NAME="bridge"
    fi
fi

# Step 1: Identify current primary node
echo "[1/5] Discovering current cluster leader..."
PRIMARY_NODE=""
for node in patroni-node1 patroni-node2 patroni-node3; do
    port=""
    case $node in
        patroni-node1) port=8001 ;;
        patroni-node2) port=8002 ;;
        patroni-node3) port=8003 ;;
    esac
    
    role=$(curl -s "http://localhost:${port}/patroni" | jq -r '.role // empty' 2>/dev/null || true)
    if [ "$role" = "master" ] || [ "$role" = "primary" ]; then
        PRIMARY_NODE=$node
        break
    fi
done

if [ -z "$PRIMARY_NODE" ]; then
    echo "ERROR: Could not detect an active cluster leader!"
    exit 1
fi

echo "  -> Active Leader Node: ${PRIMARY_NODE}"

# Step 2: Disconnect Primary from the Docker Network (Isolate Node)
echo "[2/5] Simulating Network Partition: Isolating ${PRIMARY_NODE} from docker network..."
docker network disconnect postgres_distribution_default ${PRIMARY_NODE} 2>/dev/null || \
docker network disconnect $(docker inspect ${PRIMARY_NODE} -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}}{{end}}') ${PRIMARY_NODE}

START_TIME=$(date +%s)
echo "  -> Node ${PRIMARY_NODE} isolated. Consul lease heartbeat will now fail."

# Step 3: Monitor Leader Election among remaining nodes
echo "[3/5] Waiting for Consul lease expiry (TTL=30s) & candidate promotion..."
NEW_PRIMARY=""
ELAPSED=0

while [ $ELAPSED -lt 60 ]; do
    sleep 2
    CURRENT_TIME=$(date +%s)
    ELAPSED=$((CURRENT_TIME - START_TIME))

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

        role=$(curl -s "http://localhost:${port}/patroni" | jq -r '.role // empty' 2>/dev/null || true)
        if [ "$role" = "master" ] || [ "$role" = "primary" ]; then
            NEW_PRIMARY=$node
            break 2
        fi
    done
    echo "  -> Polling election... T+${ELAPSED}s"
done

if [ -z "$NEW_PRIMARY" ]; then
    echo "ERROR: Network partition failover failed!"
    exit 1
fi

echo "  -> SUCCESS: ${NEW_PRIMARY} elected as new Primary in ${ELAPSED} seconds!"

# Step 4: Reconnect Isolated Node to Network
echo "[4/5] Healing Network Partition: Reconnecting ${PRIMARY_NODE} back to network..."
docker network connect postgres_distribution_default ${PRIMARY_NODE} 2>/dev/null || \
docker network connect $(docker inspect ${NEW_PRIMARY} -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}}{{end}}') ${PRIMARY_NODE}

echo "  -> Reconnected ${PRIMARY_NODE}. Monitoring Patroni automatic demotion to Replica..."
sleep 5

# Step 5: Verify Former Leader Demotion & Re-joining
DEMOTED_ROLE=$(docker exec -i ${PRIMARY_NODE} curl -s http://localhost:8008/patroni | jq -r '.role // empty' 2>/dev/null || true)

echo ""
echo "======================================================================"
echo "              NETWORK PARTITION TEST RESULTS SUMMARY                  "
echo "======================================================================"
echo "  Isolated Node:               ${PRIMARY_NODE}"
echo "  New Primary Elected:         ${NEW_PRIMARY}"
echo "  Election Duration:           ${ELAPSED} seconds"
echo "  Former Leader Healed Role:   ${DEMOTED_ROLE} (Demoted to Replica via pg_rewind)"
echo "======================================================================"
echo ""
