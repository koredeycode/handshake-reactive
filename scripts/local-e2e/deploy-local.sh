#!/usr/bin/env bash
# FUTURE / TEST ONLY — deploy and fund against the four LOCAL Anvil forks.
# No live transactions: --rpc-url and every *_RPC env var point at 127.0.0.1.
#
# Usage (after start-chains.sh):
#   bash scripts/local-e2e/deploy-local.sh
#
# Exact commands run (all with the empty-password keystore account hs-deployer):
#   1) forge script script/Deploy.s.sol:DeployScript \
#        --rpc-url http://127.0.0.1:8545 --broadcast --account hs-deployer \
#        --password '' --slow
#   2) forge script script/Fund.s.sol:FundScript \
#        --rpc-url http://127.0.0.1:8545 --broadcast --account hs-deployer \
#        --password '' --slow
#   3) cast call --rpc-url http://127.0.0.1:8545 "$RC_ADDRESS" \
#        'subscriptionCount()(uint256)'    # must print 19
#
# What to observe:
#   - a "MANIFEST:" JSON block in the Deploy output (also saved in .deploy.log)
#   - 3 venue registrations on the Lasna fork (one setVenue per chain)
#   - "DEPLOY OK ...", "FUND OK ..." and "ASSERT subscriptionCount()==19 OK"
#   - scripts/local-e2e/.local-addresses.env with sourceable `export KEY=value` lines
#     (consumed by start-api.sh and the relay/UI scripts), including all six
#     chain-local token aliases needed by the 24-order matrix relays
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
PID_FILE="${SCRIPT_DIR}/.local-pids"
LOG_FILE="${SCRIPT_DIR}/.deploy.log"
ADDR_FILE="${SCRIPT_DIR}/.local-addresses.env"

REACTIVE_URL="http://127.0.0.1:8545"
BASE_URL="http://127.0.0.1:8546"
UNICHAIN_URL="http://127.0.0.1:8547"
SEPOLIA_URL="http://127.0.0.1:8548"

# Empty-password Foundry keystore account. --password '' keeps this non-interactive.
ACCOUNT="${HS_DEPLOYER_ACCOUNT:-hs-deployer}"
KEYSTORE_PASSWORD="${HS_KEYSTORE_PASSWORD:-}"

cd "${REPO_ROOT}"

for tool in forge cast python3; do
  command -v "${tool}" >/dev/null 2>&1 || { echo "ERROR: ${tool} not on PATH" >&2; exit 1; }
done

echo "==> LOCAL deploy/fund (FUTURE/TEST ONLY; all RPCs are 127.0.0.1)"

# --- preflight: the four forks must be up with the exact chain IDs -----------
check_chain() {
  local name="$1" url="$2" expected="$3" got
  got="$(cast chain-id --rpc-url "${url}" 2>/dev/null || true)"
  if [[ "${got}" != "${expected}" ]]; then
    echo "ERROR: ${name} @ ${url} reports chain-id '${got}', expected ${expected}." >&2
    echo "       Run: bash scripts/local-e2e/start-chains.sh" >&2
    exit 1
  fi
  echo "    ${name} ready: chain-id=${got} @ ${url}"
}
check_chain lasna "${REACTIVE_URL}" 5318007
check_chain base "${BASE_URL}" 84532
check_chain unichain "${UNICHAIN_URL}" 1301
check_chain sepolia "${SEPOLIA_URL}" 11155111

# --- local RPC/WS endpoints (HTTP and WS share each Anvil port) --------------
export REACTIVE_RPC="${REACTIVE_URL}"
export BASE_RPC="${BASE_URL}"
export UNICHAIN_RPC="${UNICHAIN_URL}"
export SEPOLIA_RPC="${SEPOLIA_URL}"
# HandshakeSupport.sepoliaRpc() falls back to ETHEREUM_SEPOLIA_RPC; preflight.sh
# uses ETH_SEPOLIA_RPC. Export both aliases so every tool stays local.
export ETH_SEPOLIA_RPC="${SEPOLIA_URL}"
export ETHEREUM_SEPOLIA_RPC="${SEPOLIA_URL}"
# Optional explicit leg overrides (unset = derived from BASE_RPC / UNICHAIN_RPC).
export PAYMENT_RPC="${BASE_URL}"
export ASSET_RPC="${UNICHAIN_URL}"

export REACTIVE_WS="ws://127.0.0.1:8545"
export BASE_WS="ws://127.0.0.1:8546"
export UNICHAIN_WS="ws://127.0.0.1:8547"
export SEPOLIA_WS="ws://127.0.0.1:8548"

# Fresh forks mean stale addresses from an earlier run point at empty code.
# Clear every address the Solidity scripts read before deploying.
for stale in \
  RC_ADDRESS \
  PAYMENT_TOKEN_ADDRESS ASSET_TOKEN_ADDRESS PAYMENT_ASSET_TOKEN_ADDRESS \
  PAYMENT_ESCROW_ADDRESS ASSET_ESCROW_ADDRESS PAYMENT_ASSET_ESCROW_ADDRESS \
  UNICHAIN_PAYMENT_ESCROW_ADDRESS UNICHAIN_ASSET_TOKEN_ADDRESS UNICHAIN_ASSET_ESCROW_ADDRESS \
  SEPOLIA_PAYMENT_TOKEN_ADDRESS SEPOLIA_ASSET_TOKEN_ADDRESS \
  SEPOLIA_PAYMENT_ESCROW_ADDRESS SEPOLIA_ASSET_ESCROW_ADDRESS; do
  unset "${stale}"
done

# Local-only amounts: small enough that a fresh fork's deployer can fund all legs.
export RC_DEPLOY_VALUE_WEI=50000000000000000    # 0.05 ether
export RC_FUND_AMOUNT_WEI=50000000000000000     # 0.05 ether (default is 1 ether)
export PAYMENT_RESERVE_WEI=20000000000000000    # 0.02 ether per non-Sepolia escrow
export ASSET_RESERVE_WEI=20000000000000000
export SEPOLIA_RESERVE_WEI=20000000000000000
export AUTO_FUND=0                              # Fund.s.sol is the explicit step

# --- 1. Deploy (multi-fork broadcast: --slow sequences nonces per chain) -----
DEPLOY_CMD=(
  forge script script/Deploy.s.sol:DeployScript
  --rpc-url "${REACTIVE_URL}"
  --broadcast
  --account "${ACCOUNT}"
  --password "${KEYSTORE_PASSWORD}"
  --slow
)
echo "==> Deploy command: ${DEPLOY_CMD[*]}"
"${DEPLOY_CMD[@]}" 2>&1 | tee "${LOG_FILE}"
echo "==> DEPLOY OK (full output: ${LOG_FILE})"

# --- 2. Parse MANIFEST: JSON and write sourceable address exports -------------
# The manifest is logged with console2.log across several lines, so scan for the
# first balanced {...} after the MANIFEST: marker instead of relying on a line.
# Escrow addresses are then read authoritatively from RC.venue(chainId) on the
# local Lasna fork: the manifest only carries two of the six escrows.
python3 - "${LOG_FILE}" "${REACTIVE_URL}" > "${ADDR_FILE}.tmp" <<'PY'
import json
import re
import subprocess
import sys

log_path, reactive_url = sys.argv[1], sys.argv[2]
with open(log_path, encoding="utf-8", errors="replace") as fh:
    text = fh.read()

marker = "MANIFEST:"
pos = text.find(marker)
if pos < 0:
    sys.exit("ERROR: no 'MANIFEST:' line in %s (deploy failed?)" % log_path)
rest = text[pos + len(marker):]
start = rest.find("{")
if start < 0:
    sys.exit("ERROR: no JSON object after MANIFEST: in %s" % log_path)

depth = 0
in_string = False
escaped = False
end = None
for i, ch in enumerate(rest[start:], start):
    if in_string:
        if escaped:
            escaped = False
        elif ch == "\\":
            escaped = True
        elif ch == '"':
            in_string = False
        continue
    if ch == '"':
        in_string = True
    elif ch == "{":
        depth += 1
    elif ch == "}":
        depth -= 1
        if depth == 0:
            end = i
            break
if end is None:
    sys.exit("ERROR: unbalanced MANIFEST JSON in %s" % log_path)

# console2.log output may be indented by forge's log printer; JSON ignores
# leading/trailing whitespace on each line, so normalize it defensively.
raw_json = "\n".join(line.strip() for line in rest[start:end + 1].splitlines())
data = json.loads(raw_json)

ZERO = "0x" + "0" * 40
ADDR_RE = re.compile(r"^0x[0-9a-fA-F]{40}$")


def manifest_addr(key, required=False):
    value = str(data.get(key, "")).strip()
    if not ADDR_RE.match(value):
        if required:
            sys.exit("ERROR: MANIFEST field %r is missing or not an address: %r" % (key, value))
        return None
    if value.lower() == ZERO:
        if required:
            sys.exit("ERROR: MANIFEST field %r is the zero address" % key)
        return None
    return value


def venue(chain_id):
    """Read (paymentEscrow, assetEscrow, registered) from the local RC."""
    args = [
        "cast", "call", "--rpc-url", reactive_url, rc,
        "venue(uint256)(address,address,bool)", str(chain_id),
    ]
    try:
        out = subprocess.run(args, check=True, text=True, stdout=subprocess.PIPE,
                             stderr=subprocess.PIPE).stdout.strip()
    except subprocess.CalledProcessError as exc:
        sys.exit("ERROR: cast call venue(%d) failed: %s\n%s" % (chain_id, exc.stderr, exc.stdout))
    # Decoded multi-return output (one value per line or whitespace separated).
    tokens = out.split()
    if len(tokens) >= 3 and ADDR_RE.match(tokens[0]) and ADDR_RE.match(tokens[1]):
        payment, asset = tokens[0], tokens[1]
        registered = tokens[2].lower() in ("true", "1", "0x1")
    elif re.fullmatch(r"0x[0-9a-fA-F]{192}", out):
        # ... or raw ABI-encoded 3x32-byte words if cast did not decode.
        words = [out[2 + i * 64: 2 + (i + 1) * 64] for i in range(3)]
        payment, asset = "0x" + words[0][24:], "0x" + words[1][24:]
        registered = int(words[2], 16) == 1
    else:
        sys.exit("ERROR: unexpected venue(%d) output: %r" % (chain_id, out))
    if not registered or payment.lower() == ZERO or asset.lower() == ZERO:
        sys.exit("ERROR: venue(%d) is not registered with two escrows: %s" % (chain_id, out))
    return payment, asset


rc = manifest_addr("reactive", required=True)
pay_escrow = manifest_addr("paymentEscrow", required=True)
uni_asset_escrow = manifest_addr("assetEscrow", required=True)
sep_pay_escrow = manifest_addr("sepoliaPaymentEscrow", required=True)
sep_asset_escrow = manifest_addr("sepoliaAssetEscrow", required=True)

# Cross-check the manifest against on-chain state when both are available.
base_pay, base_asset = venue(84532)
uni_pay, uni_asset = venue(1301)
sep_pay, sep_asset = venue(11155111)
for label, from_manifest, from_chain in (
    ("paymentEscrow / venue(84532).payment", pay_escrow, base_pay),
    ("assetEscrow / venue(1301).asset", uni_asset_escrow, uni_asset),
    ("sepoliaPaymentEscrow / venue(11155111).payment", sep_pay_escrow, sep_pay),
    ("sepoliaAssetEscrow / venue(11155111).asset", sep_asset_escrow, sep_asset),
):
    if from_manifest.lower() != from_chain.lower():
        sys.exit("ERROR: manifest mismatch for %s: %s != %s" % (label, from_manifest, from_chain))

lines = [
    "# GENERATED by scripts/local-e2e/deploy-local.sh — LOCAL FORKS ONLY.",
    "# Safe to `set -a; source`; never use these addresses against live testnets.",
    "export RC_ADDRESS=%s" % rc,
    # All six escrows, read from venue() because the manifest only carries two of them.
    "export PAYMENT_ESCROW_ADDRESS=%s" % base_pay,
    "export ASSET_ESCROW_ADDRESS=%s" % base_asset,
    "export UNICHAIN_PAYMENT_ESCROW_ADDRESS=%s" % uni_pay,
    "export UNICHAIN_ASSET_ESCROW_ADDRESS=%s" % uni_asset,
    "export SEPOLIA_PAYMENT_ESCROW_ADDRESS=%s" % sep_pay,
    "export SEPOLIA_ASSET_ESCROW_ADDRESS=%s" % sep_asset,
]
# Token addresses come from DeployScript's machine-readable LOCAL_TOKEN lines.
# The manifest only carries four; the 24-order matrix also needs Base's asset
# token and Unichain's payment token. Fail loudly if any of the six is absent.
TOKEN_KEYS = (
    "PAYMENT_TOKEN_ADDRESS",
    "BASE_ASSET_TOKEN_ADDRESS",
    "UNICHAIN_PAYMENT_TOKEN_ADDRESS",
    "UNICHAIN_ASSET_TOKEN_ADDRESS",
    "SEPOLIA_PAYMENT_TOKEN_ADDRESS",
    "SEPOLIA_ASSET_TOKEN_ADDRESS",
)
token_re = re.compile(r"\bLOCAL_TOKEN\s+([A-Z][A-Z0-9_]*)\s+(0x[0-9a-fA-F]{40})(?![0-9a-fA-F])")
token_lines = {}
for match in token_re.finditer(text):
    token_lines[match.group(1)] = match.group(2)

missing = [key for key in TOKEN_KEYS if key not in token_lines]
if missing:
    sys.exit("ERROR: missing LOCAL_TOKEN lines in %s for: %s" % (log_path, ", ".join(missing)))
for key in TOKEN_KEYS:
    value = token_lines[key]
    if value.lower() == ZERO:
        sys.exit("ERROR: LOCAL_TOKEN %s is the zero address" % key)
    lines.append("export %s=%s" % (key, value))

# Legacy alias kept for existing tooling: the Unichain asset token.
lines.append("export ASSET_TOKEN_ADDRESS=%s" % token_lines["UNICHAIN_ASSET_TOKEN_ADDRESS"])

print("\n".join(lines))
PY

if [[ ! -s "${ADDR_FILE}.tmp" ]]; then
  echo "ERROR: manifest parsing produced an empty address file" >&2
  exit 1
fi
mv "${ADDR_FILE}.tmp" "${ADDR_FILE}"
echo "==> Wrote ${ADDR_FILE}:"
sed 's/^/    /' "${ADDR_FILE}"

set -a
# shellcheck disable=SC1090
source "${ADDR_FILE}"
set +a

# --- 3. Fund the RC and all six escrows on the local forks -------------------
FUND_CMD=(
  forge script script/Fund.s.sol:FundScript
  --rpc-url "${REACTIVE_URL}"
  --broadcast
  --account "${ACCOUNT}"
  --password "${KEYSTORE_PASSWORD}"
  --slow
)
echo "==> Fund command: ${FUND_CMD[*]}"
"${FUND_CMD[@]}" 2>&1 | tee -a "${LOG_FILE}"
echo "==> FUND OK"

# --- 4. Assert 19 subscriptions on the local Lasna fork ----------------------
raw_count="$(cast call --rpc-url "${REACTIVE_URL}" "${RC_ADDRESS}" 'subscriptionCount()(uint256)' 2>/dev/null)"
count="$(python3 -c 'import sys; print(int(sys.argv[1], 0))' "${raw_count}")"
if [[ "${count}" != "19" ]]; then
  echo "ERROR: subscriptionCount() == ${count}, expected 19" >&2
  exit 1
fi
echo "ASSERT subscriptionCount()==19 OK (got ${count})"
echo "==> Local e2e chain state is ready. Addresses: ${ADDR_FILE}; log: ${LOG_FILE}"
