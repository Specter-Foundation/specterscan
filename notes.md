# Ghostchain Operations Notes

## Issue: Blockscout Explorer Stops Working After Genesis Redeployment

**Date**: 2025-12-05
**Affected System**: umbrascan.com (Blockscout explorer on droplet 167.172.210.43)
**Root Cause**: Database state mismatch after genesis redeployment + incorrect RPC configuration

---

### Problem Description

After redeploying the L2 genesis, the blockchain explorer (Blockscout) stopped indexing blocks. The explorer would show 0 blocks even though the L2 chain had 27+ blocks.

**Symptoms observed**:
1. Explorer UI showing no blocks
2. Block catchup fetcher detecting missing blocks but immediately reporting "caught up" without persisting
3. Backend container repeatedly restarting
4. `txpool_content` RPC errors flooding logs every second

---

### Root Causes Identified

#### 1. Stale Database State
The database was truncated (`TRUNCATE TABLE blocks CASCADE`) but the indexer couldn't re-sync properly because of configuration issues.

#### 2. Incorrect RPC URLs in docker-compose.yml
The `docker-compose.yml` had environment variables pointing to `host.docker.internal` instead of the actual L2 RPC endpoints:

```yaml
# WRONG - was pointing to local/docker network
ETHEREUM_JSONRPC_HTTP_URL: http://host.docker.internal:8545
ETHEREUM_JSONRPC_TRACE_URL: http://host.docker.internal:8545

# CORRECT - actual L2 endpoints
ETHEREUM_JSONRPC_HTTP_URL: https://testnet.umbraline.com
ETHEREUM_JSONRPC_TRACE_URL: https://testnet.umbraline.com
ETHEREUM_JSONRPC_WS_URL: ws://104.248.181.73:8546/
```

#### 3. Missing WebSocket URL
The realtime block fetcher requires WebSocket connection. This wasn't configured, causing blocks to not sync in realtime.

#### 4. Pending Transaction Fetcher Not Disabled
Geth doesn't support the `txpool_content` RPC method. The setting in `envs/umbraline.env` was being overridden by the `environment:` block in `docker-compose.yml`.

---

### Solution Steps

#### Step 1: Verify Ghost-Signer is Running (CRITICAL)
```bash
ps aux | grep ghost-signer
# Must see: node /opt/ghost-signer/signer-service.js
```

#### Step 2: Stop Blockscout Services (NOT ghost-signer)
```bash
cd /opt/blockscout/docker-compose
docker compose stop backend nft_media_handler user-ops-indexer stats
```

#### Step 3: Full Database Reset
```bash
docker exec db psql -U blockscout -d postgres -c "DROP DATABASE IF EXISTS blockscout;"
docker exec db psql -U blockscout -d postgres -c "CREATE DATABASE blockscout OWNER blockscout;"
```

#### Step 4: Fix docker-compose.yml Configuration
Edit `/opt/blockscout/docker-compose/docker-compose.yml` backend service:

```yaml
backend:
    # ... other config ...
    environment:
        ETHEREUM_JSONRPC_HTTP_URL: https://testnet.umbraline.com
        ETHEREUM_JSONRPC_TRACE_URL: https://testnet.umbraline.com
        ETHEREUM_JSONRPC_WS_URL: ws://104.248.181.73:8546/
        CHAIN_ID: '5447'
        INDEXER_DISABLE_PENDING_TRANSACTIONS_FETCHER: 'true'
```

**Important**: Settings in the `environment:` block override settings in `env_file`. Always put critical overrides directly in docker-compose.yml.

#### Step 5: Restart Services
```bash
cd /opt/blockscout/docker-compose
docker compose up -d backend
# Wait for backend to start indexing (check logs)
docker logs -f backend 2>&1 | grep -E 'block|Index'
# Once blocks are indexing, start other services
docker compose up -d nft_media_handler stats user-ops-indexer
```

#### Step 6: Reload Nginx Proxy
```bash
docker exec proxy nginx -s reload
```

#### Step 7: Verify Everything Works
```bash
# Check block count
docker exec db psql -U blockscout -d blockscout -c "SELECT COUNT(*) FROM blocks;"

# Test API
curl -s https://umbrascan.com/api/v2/main-page/indexing-status

# Verify ghost-signer still running
ps aux | grep ghost-signer
curl -s http://localhost:3847/health
```

---

### Infrastructure Reference

| Component | Location | Notes |
|-----------|----------|-------|
| Explorer (Blockscout) | 167.172.210.43 | Docker containers in /opt/blockscout/docker-compose |
| L2 Geth Node | 104.248.181.73 | RPC: 8545, WS: 8546 |
| Ghost-Signer | 167.172.210.43 | /opt/ghost-signer/signer-service.js (port 3847) |
| Public URL | umbrascan.com | Proxied via nginx container |
| L2 RPC (public) | testnet.umbraline.com | Points to 104.248.181.73:8545 |

### Key Files

| File | Purpose |
|------|---------|
| `/opt/blockscout/docker-compose/docker-compose.yml` | Main compose file - **RPC URLs must be set here** |
| `/opt/blockscout/docker-compose/envs/umbraline.env` | Environment vars (can be overridden by docker-compose.yml) |
| `/opt/ghost-signer/.env` | Ghost-signer config (DO NOT MODIFY during explorer fixes) |

---

### Prevention Checklist

When redeploying genesis or making L2 changes:

- [ ] **Before changes**: Note ghost-signer PID (`ps aux | grep ghost-signer`)
- [ ] **After genesis redeploy**: Verify L2 is producing blocks (`cast block-number --rpc-url https://testnet.umbraline.com`)
- [ ] **Reset explorer database**: Full DROP/CREATE, not just TRUNCATE
- [ ] **Verify docker-compose.yml**: RPC URLs point to actual L2 endpoints, not localhost/docker
- [ ] **Check WebSocket URL**: Must be set for realtime block fetching
- [ ] **Disable pending tx fetcher**: `INDEXER_DISABLE_PENDING_TRANSACTIONS_FETCHER: 'true'` in docker-compose.yml
- [ ] **Reload proxy**: `docker exec proxy nginx -s reload`
- [ ] **After changes**: Verify ghost-signer still running with same PID

---

### Common Errors and Solutions

| Error | Cause | Solution |
|-------|-------|----------|
| `txpool_content does not exist` | Geth doesn't support this method | Add `INDEXER_DISABLE_PENDING_TRANSACTIONS_FETCHER: 'true'` to docker-compose.yml |
| Block catchup says "caught up" but 0 blocks | Wrong RPC URL or DB state issue | Fix RPC URLs + full database reset |
| 502 Bad Gateway | Backend not running or proxy stale | Check backend status + reload proxy |
| `system_memory_high_watermark` | Erlang VM memory alarm | Usually benign, check actual system memory with `free -m` |
| Backend keeps restarting | Usually config issues | Check logs: `docker logs backend --tail 100 2>&1 \| grep -E 'error\|SIGTERM'` |

---

### Useful Commands

```bash
# SSH to explorer droplet
ssh root@167.172.210.43

# Check all container status
docker ps -a --format 'table {{.Names}}\t{{.Status}}'

# Check block count in database
docker exec db psql -U blockscout -d blockscout -c "SELECT COUNT(*) FROM blocks;"

# Check latest block
docker exec db psql -U blockscout -d blockscout -c "SELECT MAX(number) FROM blocks;"

# Test API internally
docker exec proxy curl -s http://backend:4000/api/v2/main-page/indexing-status

# Check L2 block number
cast block-number --rpc-url https://testnet.umbraline.com

# View backend logs
docker logs backend --tail 100 -f

# Ghost-signer health
curl -s http://localhost:3847/health
```

---

*Last updated: 2025-12-05*
