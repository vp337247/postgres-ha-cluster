#!/usr/bin/env bash
# =============================================================================
# PostgreSQL Cluster Continuous Health & Replication Lag Logger
# =============================================================================

LOG_DIR="logs"
LOG_FILE="${LOG_DIR}/cluster-monitor.log"

mkdir -p "$LOG_DIR"

echo "======================================================================"
echo " Starting Patroni Cluster Health & Lag Logger (Polling every 5s)...  "
echo " Logging output to: ${LOG_FILE}"
echo "======================================================================"

echo "Timestamp | Node | Role | State | Lag (Bytes) | HAProxy Primary Status" >> "$LOG_FILE"

while true; do
    TIMESTAMP=$(date +"%Y-%m-%d %H:%M:%S")
    
    for node in patroni-node1 patroni-node2 patroni-node3; do
        port=""
        case $node in
            patroni-node1) port=8001 ;;
            patroni-node2) port=8002 ;;
            patroni-node3) port=8003 ;;
        esac

        response=$(curl -s "http://localhost:${port}/cluster" 2>/dev/null || true)
        
        if [ -n "$response" ]; then
            role=$(echo "$response" | jq -r ".members[] | select(.name==\"$node\") | .role" 2>/dev/null || echo "unknown")
            state=$(echo "$response" | jq -r ".members[] | select(.name==\"$node\") | .state" 2>/dev/null || echo "unknown")
            lag=$(echo "$response" | jq -r ".members[] | select(.name==\"$node\") | .lag // 0" 2>/dev/null || echo "0")
        else
            role="DOWN"
            state="UNREACHABLE"
            lag="N/A"
        fi

        LINE="[${TIMESTAMP}] Node: ${node} | Role: ${role} | State: ${state} | Lag: ${lag}"
        echo "$LINE" >> "$LOG_FILE"
        echo "$LINE"
    done

    echo "----------------------------------------------------------------------" >> "$LOG_FILE"
    sleep 5
done
