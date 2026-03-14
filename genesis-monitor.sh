#\!/bin/bash
# Genesis Reset Monitor for Blockscout
# Detects chain resets and automatically clears stale DB data

LOG_FILE="/var/log/genesis-monitor.log"
RPC_URL="https://testnet.specterchain.com"

log() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') - $1" >> "$LOG_FILE"
}

# Get chain's current block number
get_chain_block() {
    local result
    result=$(curl -s -m 10 -X POST -H 'Content-Type: application/json' \
        --data '{"jsonrpc":"2.0","method":"eth_blockNumber","params":[],"id":1}' \
        "$RPC_URL" 2>/dev/null)
    echo "$result" | sed -n 's/.*"result":"\(0x[^"]*\)".*/\1/p'
}

# Get chain's block hash at height 1
get_chain_genesis_hash() {
    local result
    result=$(curl -s -m 10 -X POST -H 'Content-Type: application/json' \
        --data '{"jsonrpc":"2.0","method":"eth_getBlockByNumber","params":["0x1", false],"id":1}' \
        "$RPC_URL" 2>/dev/null)
    echo "$result" | sed -n 's/.*"hash":"\(0x[^"]*\)".*/\1/p' | head -1
}

# Get DB's max indexed block
get_db_block() {
    docker exec db psql -U blockscout -d blockscout -t -c "SELECT COALESCE(MAX(number), -1) FROM blocks;" 2>/dev/null | tr -d ' \n'
}

# Get DB's block hash at height 1 - FIXED: properly add 0x prefix
get_db_genesis_hash() {
    local raw_hash
    raw_hash=$(docker exec db psql -U blockscout -d blockscout -t -c "SELECT encode(hash::bytea, 'hex') FROM blocks WHERE number = 1 LIMIT 1;" 2>/dev/null | tr -d ' \n')
    # Remove any existing prefix and add 0x
    raw_hash="${raw_hash#\\x}"
    raw_hash="${raw_hash#0x}"
    if [ -n "$raw_hash" ]; then
        echo "0x${raw_hash}"
    fi
}

# Reset the database
reset_database() {
    log "RESETTING Blockscout database..."
    
    cd /opt/blockscout/docker-compose
    docker compose stop backend 2>&1 | grep -v 'obsolete' || true
    
    docker exec db psql -U blockscout -d blockscout -c "TRUNCATE TABLE blocks CASCADE;" 2>/dev/null
    docker exec db psql -U blockscout -d blockscout -c "TRUNCATE TABLE addresses, address_coin_balances, address_coin_balances_daily, address_token_balances CASCADE;" 2>/dev/null
    docker exec db psql -U blockscout -d blockscout -c "TRUNCATE TABLE smart_contracts, tokens, address_current_token_balances CASCADE;" 2>/dev/null
    
    docker compose start backend 2>&1 | grep -v 'obsolete' || true
    
    log "Database reset complete. Backend restarted."
}

# Main check
main() {
    # Get chain state
    chain_block_hex=$(get_chain_block)
    if [ -z "$chain_block_hex" ]; then
        log "WARNING: Cannot reach RPC endpoint, skipping check"
        exit 0
    fi
    chain_block=$((chain_block_hex))
    
    # Get DB state  
    db_block=$(get_db_block)
    if [ -z "$db_block" ] || [ "$db_block" = "-1" ]; then
        log "INFO: DB is empty, nothing to check"
        exit 0
    fi
    
    # Check 1: DB has more blocks than chain (definite reset)
    if [ "$db_block" -gt "$chain_block" ]; then
        log "GENESIS RESET DETECTED: DB block ($db_block) > chain block ($chain_block)"
        reset_database
        exit 0
    fi
    
    # Check 2: Compare block 1 hashes (detect full reset with same/similar height)
    chain_hash=$(get_chain_genesis_hash)
    db_hash=$(get_db_genesis_hash)
    
    if [ -n "$chain_hash" ] && [ -n "$db_hash" ]; then
        # Normalize both hashes to lowercase for comparison
        chain_hash_lower=$(echo "$chain_hash" | tr '[:upper:]' '[:lower:]')
        db_hash_lower=$(echo "$db_hash" | tr '[:upper:]' '[:lower:]')
        
        if [ "$chain_hash_lower" \!= "$db_hash_lower" ]; then
            log "GENESIS RESET DETECTED: Block 1 hash mismatch"
            log "  Chain hash: $chain_hash"
            log "  DB hash:    $db_hash"
            reset_database
            exit 0
        fi
    fi
    
    log "OK: Chain (block $chain_block) and DB (block $db_block) are consistent"
}

main
