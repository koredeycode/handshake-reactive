#!/usr/bin/env bash
# Build, migrate, and start the Handshake API/indexer against LOCAL Anvil + postgres.
# Safe to re-run: a previously started API (tracked by .local-api-pid) is stopped first.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
ADDR_FILE="${LOCAL_ADDRESSES_FILE:-${SCRIPT_DIR}/.local-addresses.env}"
BLOCK_FILE="${LOCAL_DEPLOY_BLOCK_FILE:-${SCRIPT_DIR}/.local-deploy-block.env}"
PID_FILE="${SCRIPT_DIR}/.local-api-pid"
LOG_FILE="${SCRIPT_DIR}/.local-api.log"
API_URL="http://127.0.0.1:8080"

if ! command -v jq >/dev/null 2>&1; then
  echo "ERROR: jq is required to validate /live" >&2
  exit 2
fi

cd "${REPO_ROOT}"

# --- stop a previous run, if any (only if the PID really is our API) ---
if [[ -f "${PID_FILE}" ]]; then
  old_pid="$(cat "${PID_FILE}" 2>/dev/null || true)"
  if [[ "${old_pid}" =~ ^[0-9]+$ ]] && kill -0 "${old_pid}" 2>/dev/null; then
    old_cmd="$(ps -p "${old_pid}" -o args= 2>/dev/null || true)"
    if [[ "${old_cmd}" == *"api/dist/index.js"* ]]; then
      echo "==> Stopping previous API (pid ${old_pid})"
      kill "${old_pid}" 2>/dev/null || true
      for _ in $(seq 1 20); do
        kill -0 "${old_pid}" 2>/dev/null || break
        sleep 0.2
      done
    fi
  fi
  rm -f "${PID_FILE}"
fi

# --- deployed addresses from the chains/relay agent (RC_ADDRESS + escrows) ---
if [[ ! -f "${ADDR_FILE}" ]]; then
  echo "ERROR: missing ${ADDR_FILE}; expected RC_ADDRESS and escrow overrides" >&2
  exit 1
fi
echo "==> Loading addresses from ${ADDR_FILE}"
set -a
# shellcheck disable=SC1090
source "${ADDR_FILE}"
set +a

# --- optional fresh-indexer start blocks (written by another agent) ---
if [[ -f "${BLOCK_FILE}" ]]; then
  echo "==> Loading start blocks from ${BLOCK_FILE}"
  set -a
  # shellcheck disable=SC1090
  source "${BLOCK_FILE}"
  set +a
else
  echo "==> No ${BLOCK_FILE}; using API defaults for start blocks"
fi

# --- local infrastructure env (overrides any hosted defaults) ---
export DATABASE_URL="postgresql://handshake:handshake@127.0.0.1:55432/handshake"
export REACTIVE_RPC="http://127.0.0.1:8545"
export REACTIVE_WS="ws://127.0.0.1:8545"
export BASE_RPC="http://127.0.0.1:8546"
export BASE_WS="ws://127.0.0.1:8546"
export UNICHAIN_RPC="http://127.0.0.1:8547"
export UNICHAIN_WS="ws://127.0.0.1:8547"
export SEPOLIA_RPC="http://127.0.0.1:8548"
export SEPOLIA_WS="ws://127.0.0.1:8548"
export PORT=8080
export HOST=0.0.0.0
export LOG_LEVEL="${LOG_LEVEL:-info}"

# --- build ---
echo "==> Building API (npm run build --prefix api)"
npm run build --prefix api

# --- migrate the LOCAL database (migrations resolve from api/ via --prefix) ---
echo "==> Applying migrations to local postgres"
npm run db:migrate --prefix api

# --- local-only token seed (throwaway e2e DB, never a hosted database) ---
# The API bootstraps CURATED_TOKENS with the REAL testnet addresses and no
# symbol/decimals, which makes /wallet/<addr>/balances return "..." rows in
# local mode. Replace them with the six deterministic tokens deployed on the
# local forks. This runs after migrations and before the API starts; bootstrap
# uses onConflictDoNothing, so it cannot overwrite these rows. Re-running this
# script deletes and re-inserts the same six rows (and resets the id sequence).
echo "==> Seeding local token catalog into handshake-e2e-pg"
docker exec -i handshake-e2e-pg \
  psql -U handshake -d handshake -v ON_ERROR_STOP=1 -f - <<'SQL'
BEGIN;
DELETE FROM tokens;
ALTER SEQUENCE tokens_id_seq RESTART WITH 1;
INSERT INTO tokens (chain_id, address, symbol, decimals, verified, source) VALUES
  (84532,   '0x2bf6175361351Cca98453df5f81C6722b2cFc1f3', 'tUSD',   6,  true, 'curated'),
  (84532,   '0x60caEfD0027ce7440188109a73C9852145D551E7', 'tASSET', 18, true, 'curated'),
  (1301,    '0x7d85bC6F0D5F36f2D432005B85bEbcfb652Cef07', 'tASSET', 18, true, 'curated'),
  (1301,    '0xD62E88d0c025f37a90469f93fe8a84c8C092fB1f', 'tUSD',   6,  true, 'curated'),
  (11155111,'0xD9a2491813d9B70E8191f362A5E8dC53062c4B63', 'tUSD',   6,  true, 'curated'),
  (11155111,'0x2dE7e853Ee90B726C042f6f1de1D3893D71621C6', 'tASSET', 18, true, 'curated');
COMMIT;
SQL

# --- start in background ---
echo "==> Starting API; log: ${LOG_FILE}"
: > "${LOG_FILE}"
setsid nohup node api/dist/index.js >> "${LOG_FILE}" 2>&1 &
api_pid=$!
echo "${api_pid}" > "${PID_FILE}"
echo "    pid=${api_pid}"

stop_started_api() {
  kill "${api_pid}" 2>/dev/null || true
  rm -f "${PID_FILE}"
}

# --- liveness gate: /live must report ok before we return success ---
echo "==> Waiting for ${API_URL}/live"
live_body=""
live_ok=0
for _ in $(seq 1 60); do
  if ! kill -0 "${api_pid}" 2>/dev/null; then
    echo "ERROR: API process exited during startup" >&2
    tail -n 60 "${LOG_FILE}" >&2 || true
    rm -f "${PID_FILE}"
    exit 1
  fi
  live_body="$(curl -sS --max-time 2 "${API_URL}/live" 2>/dev/null || true)"
  if [[ -n "${live_body}" ]] && jq -e '.ok == true' <<<"${live_body}" >/dev/null 2>&1; then
    live_ok=1
    break
  fi
  sleep 0.5
done

if (( live_ok == 0 )); then
  echo "ERROR: /live did not report ok within 30s" >&2
  tail -n 60 "${LOG_FILE}" >&2 || true
  stop_started_api
  exit 1
fi

echo "==> /live OK: ${live_body}"
echo "==> API ready at ${API_URL} (pid ${api_pid}; pid file ${PID_FILE})"
