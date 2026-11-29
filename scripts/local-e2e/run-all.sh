#!/usr/bin/env bash
# FUTURE / TEST ONLY — one-shot local end-to-end simulation.
# Everything runs against 127.0.0.1 Anvil forks and a local Postgres container.
# No testnet RPC, no live deployment, no live service is written to.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"
DIR="${ROOT}/scripts/local-e2e"
RUN_LOG="${DIR}/.local-run.log"
: > "$RUN_LOG"

say() { echo "==> $*" | tee -a "$RUN_LOG"; }
run() { echo "+ $*" >> "$RUN_LOG"; "$@" 2>&1 | tee -a "$RUN_LOG"; }

cleanup() {
  if [[ "${KEEP_LOCAL:-0}" == "1" ]]; then
    say "KEEP_LOCAL=1: leaving local services running for inspection"
    return
  fi
  say "cleanup: stopping local services"
  for f in "${DIR}/.local-ui-pid" "${DIR}/.local-api-pid"; do
    [[ -f "$f" ]] || continue
    while read -r pid; do
      [[ "$pid" =~ ^[0-9]+$ ]] || continue
      kill "$pid" 2>/dev/null || true
      pkill -P "$pid" 2>/dev/null || true
    done < "$f"
  done
  if [[ -f "${DIR}/.local-pids" ]]; then
    while read -r pid; do
      [[ "$pid" =~ ^[0-9]+$ ]] || continue
      kill "$pid" 2>/dev/null || true
    done < "${DIR}/.local-pids"
  fi
  docker rm -f handshake-e2e-pg >/dev/null 2>&1 || true
}
trap cleanup EXIT

say "LOCAL E2E SIMULATION — $(date -u +%Y-%m-%dT%H:%M:%SZ)"
say "branch: $(git rev-parse --abbrev-ref HEAD)  head: $(git rev-parse --short HEAD)"

say "1/9 starting four forked Anvil chains"
run bash "${DIR}/start-chains.sh"

say "2/9 funding local broadcast accounts and deploying RC + 6 escrows"
DEPLOYER_ADDR="$(cast wallet address --account hs-deployer --password '')"
DEFAULT_SENDER='0x1804c8AB1F12E6bbf3894d4083f33e07309d1f38'
BALANCE_HEX='0x3635C9ADC5DEA00000' # 1000 ether, local Anvil only
for port in 8545 8546 8547 8548; do
  for addr in "$DEPLOYER_ADDR" "$DEFAULT_SENDER"; do
    run cast rpc anvil_setBalance "$addr" "$BALANCE_HEX" --rpc-url "http://127.0.0.1:${port}"
  done
done
run bash "${DIR}/deploy-local.sh"

# viem (used by API/UI/relay) rejects non-EIP-55 addresses. Normalize them.
say "3/9 normalizing deployed addresses to EIP-55"
node - <<'NODE' >> "$RUN_LOG" 2>&1
const fs = require('fs');
const { getAddress } = require('/home/yusufakoredey/hackathons/handshake/api/node_modules/viem');
const p = '/home/yusufakoredey/hackathons/handshake/scripts/local-e2e/.local-addresses.env';
let s = fs.readFileSync(p, 'utf8');
s = s.replace(/^([A-Z0-9_]+)=(0x[0-9a-fA-F]{40})$/gm, (m, k, a) => `${k}=${getAddress(a)}`);
fs.writeFileSync(p, s);
console.log('normalized:'); console.log(s);
NODE

say "4/9 starting local Postgres"
sleep 5 # let a previous container release TCP 55432
for attempt in 1 2 3; do
  if bash "${DIR}/start-postgres.sh" 2>&1 | tee -a "$RUN_LOG"; then break; fi
  [[ "$attempt" == 3 ]] && { echo "postgres failed after 3 attempts" >&2; exit 1; }
  sleep 5
done

say "5/9 starting API with local RPC/WS + local DB"
run bash "${DIR}/start-api.sh"

say "6/9 starting UI against local API and RPCs"
run bash "${DIR}/start-ui.sh"

say "7/9 simulating buyer/seller flows and relaying cross-chain logs"
sleep 8
run node "${DIR}/relay.mjs" --api-url http://127.0.0.1:8080
sleep 70 # let the 60s order deadlines pass in wall-clock time for the UI

say "8/9 verifying indexer and capturing UI evidence"
run bash "${DIR}/verify-api.sh"
run node "${DIR}/capture-ui.cjs"

say "9/9 auditing order hashes, statuses and leg states"
run node "${DIR}/audit-orders.mjs" --api-url http://127.0.0.1:8080

say "DONE — screenshots in docs/screenshots/local-e2e/, run log at ${RUN_LOG}"
if [[ "${KEEP_LOCAL:-0}" == "1" ]]; then
  say "LOCAL STACK LEFT RUNNING: UI 5173, API 8080, RPC 8545-8548, DB 55432"
  sleep "${HOLD_SECONDS:-86400}"
fi
