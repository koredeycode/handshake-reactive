#!/usr/bin/env bash
# Start the Vite UI (ui/) against the LOCAL E2E stack only: local API, local RPCs,
# local RC address. Re-run safe: a UI started by this script is stopped first.
# No secrets are written to disk or to the log.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
ADDR_FILE="${SCRIPT_DIR}/.local-addresses.env"
PID_FILE="${SCRIPT_DIR}/.local-ui-pid"
LOG_FILE="${SCRIPT_DIR}/.local-ui.log"
HOST="127.0.0.1"
PORT="5173"
BASE_URL="http://${HOST}:${PORT}"
START_TIMEOUT="${UI_START_TIMEOUT:-60}"

cd "${REPO_ROOT}"

# --- stop a previous UI started by this harness (only if the PID is ours) ---
if [[ -f "${PID_FILE}" ]]; then
  old_pid="$(cat "${PID_FILE}" 2>/dev/null || true)"
  if [[ "${old_pid}" =~ ^[0-9]+$ ]] && kill -0 "${old_pid}" 2>/dev/null; then
    old_cmd="$(ps -p "${old_pid}" -o args= 2>/dev/null || true)"
    # npm normalises "--prefix ui" away in ps output, so match the stable part.
    if [[ "${old_cmd}" == *"vite"* || "${old_cmd}" == *"npm run dev"* ]]; then
      echo "==> Stopping previous UI (pid ${old_pid})"
      # Kill the whole tree: npm -> sh -> node(vite).
      tree_pids() {
        local root="$1" child
        printf '%s\n' "${root}"
        for child in $(pgrep -P "${root}" 2>/dev/null || true); do
          tree_pids "${child}"
        done
      }
      for pid in $(tree_pids "${old_pid}"); do
        kill "${pid}" 2>/dev/null || true
      done
      # Vite may be reparented when npm/sh exit, so also match it by cmdline.
      for pid in $(pgrep -f "${REPO_ROOT}/ui/node_modules/.bin/vite .*--port ${PORT}" 2>/dev/null || true); do
        kill "${pid}" 2>/dev/null || true
      done
      for _ in $(seq 1 20); do
        kill -0 "${old_pid}" 2>/dev/null || break
        sleep 0.2
      done
    else
      echo "WARNING: ${PID_FILE} points at pid ${old_pid}, which is not our UI; leaving it alone" >&2
    fi
  fi
  rm -f "${PID_FILE}"
  # Give the old server a moment to release the listening socket.
  for _ in $(seq 1 20); do
    curl -fsS --max-time 1 -o /dev/null "${BASE_URL}/" 2>/dev/null || break
    sleep 0.2
  done
fi

# --- refuse to start if something else already owns the port -----------------
# Vite silently picks the next port when 5173 is busy; that would break the
# capture harness's local-only URL assertions, so fail loudly instead.
if curl -fsS --max-time 2 -o /dev/null "${BASE_URL}/" 2>/dev/null; then
  echo "==> Port ${PORT} is held by an untracked local process; stopping it (local only)"
  fuser -k "${PORT}/tcp" 2>/dev/null || true
  sleep 2
  if curl -fsS --max-time 2 -o /dev/null "${BASE_URL}/" 2>/dev/null; then
    echo "ERROR: could not free ${BASE_URL}" >&2
    exit 1
  fi
fi

# --- deployed local addresses (from the chains/relay agent) ------------------
# The file exports RC_ADDRESS (and escrows). We only read RC_ADDRESS here and
# never echo it: it is a build-time Vite value, not a log line.
rc_address=""
if [[ -f "${ADDR_FILE}" ]]; then
  echo "==> Loading local addresses from ${ADDR_FILE}"
  set -a
  # shellcheck disable=SC1090
  source "${ADDR_FILE}"
  set +a
  rc_address="${VITE_RC_ADDRESS:-${RC_ADDRESS:-}}"
else
  echo "WARNING: ${ADDR_FILE} not found; UI will use its bundled RC address" >&2
fi
if [[ -z "${rc_address}" ]]; then
  echo "WARNING: no RC_ADDRESS/VITE_RC_ADDRESS in ${ADDR_FILE}; UI will use its bundled RC address" >&2
fi

# --- build-time Vite overrides ------------------------------------------------
# Shell env wins over ui/.env.local in Vite's loadEnv(), so these replace the
# hosted API/RPC defaults that would otherwise be baked into the dev bundle.
export VITE_API_URL="http://127.0.0.1:8080"
export VITE_RC_ADDRESS="${rc_address}"
export VITE_LASNA_RPC="http://127.0.0.1:8545"
export VITE_BASE_RPC="http://127.0.0.1:8546"
export VITE_UNICHAIN_RPC="http://127.0.0.1:8547"
export VITE_SEPOLIA_RPC="http://127.0.0.1:8548"
# Make injected-wallet add/switch-chain use the Anvil RPCs (chain objects get
# Anvil-only default+public URLs) with no public fallback. The chain ids are
# real testnet ids, so without this a wallet could sign for the real network.
export VITE_LOCAL_E2E=1
# Faucet mint targets: prefer an explicit VITE_* override, then the deploy
# manifest's address (sourced above), then the deterministic local defaults.
# The Unichain payment token is tASSET and the asset token is tUSD, matching
# how deploy-local.sh wires the venue. Shell env beats ui/.env.local in Vite.
export VITE_BASE_PAYMENT_TOKEN_ADDRESS="${VITE_BASE_PAYMENT_TOKEN_ADDRESS:-${PAYMENT_TOKEN_ADDRESS:-0x2bf6175361351Cca98453df5f81C6722b2cFc1f3}}"
export VITE_BASE_ASSET_TOKEN_ADDRESS="${VITE_BASE_ASSET_TOKEN_ADDRESS:-${BASE_ASSET_TOKEN_ADDRESS:-0x60caEfD0027ce7440188109a73C9852145D551E7}}"
export VITE_UNICHAIN_PAYMENT_TOKEN_ADDRESS="${VITE_UNICHAIN_PAYMENT_TOKEN_ADDRESS:-${UNICHAIN_PAYMENT_TOKEN_ADDRESS:-0x7d85bC6F0D5F36f2D432005B85bEbcfb652Cef07}}"
export VITE_UNICHAIN_ASSET_TOKEN_ADDRESS="${VITE_UNICHAIN_ASSET_TOKEN_ADDRESS:-${UNICHAIN_ASSET_TOKEN_ADDRESS:-0xD62E88d0c025f37a90469f93fe8a84c8C092fB1f}}"
export VITE_SEPOLIA_TUSD_ADDRESS="${VITE_SEPOLIA_TUSD_ADDRESS:-${SEPOLIA_PAYMENT_TOKEN_ADDRESS:-0xD9a2491813d9B70E8191f362A5E8dC53062c4B63}}"
export VITE_SEPOLIA_TASSET_ADDRESS="${VITE_SEPOLIA_TASSET_ADDRESS:-${SEPOLIA_ASSET_TOKEN_ADDRESS:-0x2dE7e853Ee90B726C042f6f1de1D3893D71621C6}}"
# Safe only because VITE_RC_ADDRESS is the local RC from the addresses file;
# the UI's own two-factor gate also refuses the known live RC address.
export VITE_EXPIRE_ENABLED=1
# Injected wallet only: never open the external WalletConnect relay websocket.
export VITE_WALLETCONNECT_PROJECT_ID=""

# --- launch ------------------------------------------------------------------
echo "==> Starting UI: npm run dev --prefix ui -- --host ${HOST} --port ${PORT}"
echo "    log: ${LOG_FILE}"
: > "${LOG_FILE}"
setsid nohup npm run dev --prefix ui -- --host "${HOST}" --port "${PORT}" >>"${LOG_FILE}" 2>&1 &
ui_pid=$!
echo "${ui_pid}" > "${PID_FILE}"
echo "    pid: ${ui_pid}"

# --- wait for HTTP 200 --------------------------------------------------------
deadline=$((SECONDS + START_TIMEOUT))
until curl -fsS --max-time 2 -o /dev/null "${BASE_URL}/" 2>/dev/null; do
  if ! kill -0 "${ui_pid}" 2>/dev/null; then
    echo "ERROR: UI process exited before ${BASE_URL} was ready; last log lines:" >&2
    tail -n 30 "${LOG_FILE}" >&2 || true
    rm -f "${PID_FILE}"
    exit 1
  fi
  if (( SECONDS >= deadline )); then
    echo "ERROR: timed out after ${START_TIMEOUT}s waiting for ${BASE_URL}; last log lines:" >&2
    tail -n 30 "${LOG_FILE}" >&2 || true
    kill "${ui_pid}" 2>/dev/null || true
    rm -f "${PID_FILE}"
    exit 1
  fi
  sleep 0.5
done

echo "==> UI ready at ${BASE_URL} (pid ${ui_pid})"
