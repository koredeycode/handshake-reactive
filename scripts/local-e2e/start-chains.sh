#!/usr/bin/env bash
# FUTURE / TEST ONLY — local Anvil forks of the four Handshake chains.
# No live transactions are sent: Anvil serves a local copy of each testnet's state.
#
# Usage (from the repo root or anywhere):
#   bash scripts/local-e2e/start-chains.sh
#
# Starts four auto-mining Anvil forks, all bound to 127.0.0.1:
#   lasna      chain 5318007  http://127.0.0.1:8545  (WS: ws://127.0.0.1:8545)
#   base       chain 84532    http://127.0.0.1:8546  (WS: ws://127.0.0.1:8546)
#   unichain   chain 1301     http://127.0.0.1:8547  (WS: ws://127.0.0.1:8547)
#   sepolia    chain 11155111 http://127.0.0.1:8548  (WS: ws://127.0.0.1:8548)
#
# What to observe: four "READY <name> chain-id=<expected>" lines. Each PID is
# written to scripts/local-e2e/.local-pids (one PID per line, same order as
# NAMES below). Re-running this script stops those PIDs before starting fresh
# forks (new fork state => a clean deploy is possible).
# Stop manually with: kill $(cat scripts/local-e2e/.local-pids)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PID_FILE="${SCRIPT_DIR}/.local-pids"
LOG_DIR="${TMPDIR:-/tmp}/handshake-local-e2e-logs"

NAMES=(lasna base unichain sepolia)
CHAIN_IDS=(5318007 84532 1301 11155111)
PORTS=(8545 8546 8547 8548)

# Public fork sources. Override an individual URL from the shell if a provider
# rate-limits you; the defaults are the canonical RPCs used by this repo.
RPCS=(
  "${LASNA_FORK_RPC:-https://lasna-rpc.rnk.dev/}"
  "${BASE_FORK_RPC:-https://sepolia.base.org}"
  "${UNICHAIN_FORK_RPC:-https://sepolia.unichain.org}"
  "${SEPOLIA_FORK_RPC:-https://sepolia.rpc.thirdweb.com}"
)

for tool in anvil cast; do
  command -v "${tool}" >/dev/null 2>&1 || { echo "ERROR: ${tool} not on PATH" >&2; exit 1; }
done

echo "==> Handshake LOCAL e2e chains (FUTURE/TEST ONLY; forks are local, no live writes)"

# --- idempotency: stop PIDs recorded by a previous run -----------------------
if [[ -f "${PID_FILE}" ]]; then
  while read -r old_pid; do
    [[ "${old_pid}" =~ ^[0-9]+$ ]] || continue
    if kill -0 "${old_pid}" 2>/dev/null; then
      echo "==> Stopping previous anvil pid ${old_pid}"
      kill "${old_pid}" 2>/dev/null || true
    fi
  done < "${PID_FILE}"

  for _ in $(seq 1 30); do
    still_alive=0
    while read -r old_pid; do
      [[ "${old_pid}" =~ ^[0-9]+$ ]] || continue
      if kill -0 "${old_pid}" 2>/dev/null; then still_alive=1; fi
    done < "${PID_FILE}"
    if (( still_alive == 0 )); then break; fi
    sleep 0.2
  done
  while read -r old_pid; do
    [[ "${old_pid}" =~ ^[0-9]+$ ]] || continue
    if kill -0 "${old_pid}" 2>/dev/null; then
      echo "==> Force-stopping stubborn anvil pid ${old_pid}"
      kill -9 "${old_pid}" 2>/dev/null || true
    fi
  done < "${PID_FILE}"
  rm -f "${PID_FILE}"
fi

# Refuse to start if a non-anvil process is already holding one of our ports.
for port in "${PORTS[@]}"; do
  if (exec 3<>"/dev/tcp/127.0.0.1/${port}") 2>/dev/null; then
    exec 3<&- 3>&- || true
    echo "ERROR: port ${port} is already in use; stop that process and re-run." >&2
    exit 1
  fi
done

# --- start four forks --------------------------------------------------------
mkdir -p "${LOG_DIR}"
: > "${PID_FILE}"
ready=0
cleanup_on_failure() {
  if (( ready == 1 )); then return; fi
  while read -r pid; do
    [[ "${pid}" =~ ^[0-9]+$ ]] || continue
    kill "${pid}" 2>/dev/null || true
  done < "${PID_FILE}"
  rm -f "${PID_FILE}"
}
trap cleanup_on_failure EXIT

for i in "${!NAMES[@]}"; do
  name="${NAMES[$i]}"
  chain_id="${CHAIN_IDS[$i]}"
  port="${PORTS[$i]}"
  fork_url="${RPCS[$i]}"
  log_file="${LOG_DIR}/anvil-${name}.log"

  echo "==> Starting ${name}: chain ${chain_id} @ http://127.0.0.1:${port} (fork ${fork_url})"
  # Auto-mining is intentional: no --no-mining. All state changes stay local.
  setsid nohup anvil \
    --host 127.0.0.1 \
    --port "${port}" \
    --chain-id "${chain_id}" \
    --fork-url "${fork_url}" \
    > "${log_file}" 2>&1 &
  anvil_pid=$!
  echo "${anvil_pid}" >> "${PID_FILE}"
  echo "    pid=${anvil_pid}; log=${log_file}"
done

# --- readiness: eth_chainId must match the exact expected chain ID -----------
for i in "${!NAMES[@]}"; do
  name="${NAMES[$i]}"
  expected="${CHAIN_IDS[$i]}"
  port="${PORTS[$i]}"
  url="http://127.0.0.1:${port}"
  got=""
  for _ in $(seq 1 60); do
    got="$(cast chain-id --rpc-url "${url}" 2>/dev/null || true)"
    if [[ "${got}" == "${expected}" ]]; then break; fi
    sleep 1
  done
  if [[ "${got}" != "${expected}" ]]; then
    echo "ERROR: ${name} did not report chain-id ${expected} (got '${got}')" >&2
    tail -n 30 "${LOG_DIR}/anvil-${name}.log" >&2 || true
    exit 1
  fi
  anvil_pid="$(sed -n "$((i + 1))p" "${PID_FILE}")"
  echo "READY ${name} chain-id=${got} @ ${url} (pid ${anvil_pid}; WS ws://127.0.0.1:${port})"
done

ready=1
echo "==> All four local forks ready. Next: bash scripts/local-e2e/deploy-local.sh"
