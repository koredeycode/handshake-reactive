#!/usr/bin/env bash
# READ-ONLY verification: prove the local API/indexer is ingesting the local chains.
# Only GET requests are issued; no DB, contract, or process state is mutated.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
API_URL="${API_URL:-http://127.0.0.1:8080}"
CHAIN_IDS=(5318007 84532 1301 11155111) # Lasna, Base Sepolia, Unichain Sepolia, Ethereum Sepolia

failures=0
pass() { printf 'PASS %s\n' "$*"; }
fail() { printf 'FAIL %s\n' "$*"; failures=$((failures + 1)); }
note() { printf 'NOTE %s\n' "$*"; }

for tool in curl jq; do
  if ! command -v "${tool}" >/dev/null 2>&1; then
    echo "ERROR: ${tool} is required" >&2
    exit 2
  fi
done

tmpdir="$(mktemp -d)"
trap 'rm -rf "${tmpdir}"' EXIT

# fetch <path> <outfile> -> prints HTTP status code (000 on transport failure)
fetch() {
  local path="$1" out="$2" code
  code="$(curl -sS --max-time 15 -o "${out}" -w '%{http_code}' "${API_URL}${path}" 2>/dev/null || true)"
  [[ -n "${code}" ]] || code="000"
  printf '%s' "${code}"
}

snippet() { head -c 500 "$1" | tr '\n' ' '; }

health_code="$(fetch /health "${tmpdir}/health.json")"
metrics_code="$(fetch /metrics "${tmpdir}/metrics.txt")"
orders_code="$(fetch '/orders?limit=100' "${tmpdir}/orders.json")"

echo "=== /health ==="
if [[ "${health_code}" == "200" ]] && jq -e . "${tmpdir}/health.json" >/dev/null 2>&1; then
  pass "/health HTTP ${health_code}"
else
  fail "/health HTTP ${health_code} body=$(snippet "${tmpdir}/health.json")"
fi
if jq -e . "${tmpdir}/health.json" >/dev/null 2>&1; then
  pass "/health summary $(jq -c '{ok,database,subscriptionCount,outboxDepth}' "${tmpdir}/health.json")"
  if [[ "$(jq -r '.database' "${tmpdir}/health.json")" == "true" ]]; then
    pass "database reachable"
  else
    fail "database not reachable: $(jq -c '{database,outboxDepth}' "${tmpdir}/health.json")"
  fi

  echo "--- indexer chains (from /health) ---"
  echo "    $(jq -c '.indexer // []' "${tmpdir}/health.json")"
  for cid in "${CHAIN_IDS[@]}"; do
    row="$(jq -c --argjson cid "${cid}" '[.indexer[]? | select(.chainId == $cid) | {chainId,status,subscriptions,lastBlock,reconnectCount}] | .[0] // empty' "${tmpdir}/health.json")"
    if [[ -z "${row}" ]]; then
      fail "chain ${cid} missing from /health indexer array"
      continue
    fi
    status="$(jq -r '.status' <<<"${row}")"
    subs="$(jq -r '.subscriptions' <<<"${row}")"
    if [[ "${status}" == "live" && "${subs}" =~ ^[0-9]+$ ]] && (( subs >= 1 )); then
      pass "chain ${cid} ${row}"
    elif [[ "${cid}" == 5318007 && "${status}" == "gapFillOnly" ]]; then
      # Lasna has no WSS in some local setups; HTTP gap-fill is accepted, but reported.
      note "Lasna (${cid}) is gapFillOnly (no WSS); accepted per e2e policy: ${row}"
      pass "chain ${cid} gapFillOnly accepted ${row}"
    else
      fail "chain ${cid} not live with subscriptions>=1: ${row}"
    fi
  done

  depth="$(jq -r '.outboxDepth // -1' "${tmpdir}/health.json")"
  if [[ "${depth}" =~ ^[0-9]+$ ]] && (( depth > 0 )); then
    pass "outbox_depth > 0: ${depth} ($(jq -c '{outboxDepth,subscriptionCount}' "${tmpdir}/health.json"))"
  else
    fail "outbox_depth not > 0: ${depth} ($(jq -c '{outboxDepth}' "${tmpdir}/health.json"))"
  fi
fi

echo "=== /metrics ==="
if [[ "${metrics_code}" == "200" ]]; then
  pass "/metrics HTTP ${metrics_code}"
else
  fail "/metrics HTTP ${metrics_code} body=$(snippet "${tmpdir}/metrics.txt")"
fi
if grep -q '^outbox_depth [0-9]' "${tmpdir}/metrics.txt"; then
  metric_depth="$(grep -E '^outbox_depth [0-9]+' "${tmpdir}/metrics.txt" | head -n 1 | awk '{print $2}')"
  pass "metrics outbox_depth sample: $(grep -E '^outbox_depth [0-9]+' "${tmpdir}/metrics.txt" | head -n 1)"
  if [[ "${metric_depth}" =~ ^[0-9]+$ ]] && (( metric_depth > 0 )); then
    pass "metrics outbox_depth > 0: ${metric_depth}"
  else
    fail "metrics outbox_depth not > 0: ${metric_depth}"
  fi
else
  fail "metrics missing outbox_depth sample: $(snippet "${tmpdir}/metrics.txt")"
fi
if grep -q '^# HELP indexer_events_total' "${tmpdir}/metrics.txt"; then
  pass "metrics exposes indexer_events_total: $(grep -E '^indexer_events_total\{' "${tmpdir}/metrics.txt" | head -n 3 | tr '\n' ' ')"
else
  fail "metrics missing indexer_events_total: $(snippet "${tmpdir}/metrics.txt")"
fi
if grep -q '^# HELP rpc_requests_total' "${tmpdir}/metrics.txt"; then
  pass "metrics exposes rpc_requests_total (local chain RPC traffic observed)"
else
  fail "metrics missing rpc_requests_total: $(snippet "${tmpdir}/metrics.txt")"
fi

echo "=== /orders?limit=100 ==="
if [[ "${orders_code}" == "200" ]] && jq -e . "${tmpdir}/orders.json" >/dev/null 2>&1; then
  pass "/orders HTTP ${orders_code}"
  item_count="$(jq -r '.items | length' "${tmpdir}/orders.json")"
  pass "/orders items=${item_count} $(jq -c '{limit,nextCursor,itemCount:(.items|length)}' "${tmpdir}/orders.json")"
  candidate="$(jq -c '[.items[] | select(.paymentToken != null and .assetToken != null)] | .[0] // empty' "${tmpdir}/orders.json")"
  if [[ -z "${candidate}" ]]; then
    fail "no order has full terms (paymentToken/assetToken): $(jq -c '.items[0:2]' "${tmpdir}/orders.json")"
  else
    order_id="$(jq -r '.orderId' <<<"${candidate}")"
    pass "order ${order_id} has full terms: ${candidate}"
    detail_code="$(fetch "/orders/${order_id}" "${tmpdir}/order-detail.json")"
    if [[ "${detail_code}" == "200" ]] && jq -e . "${tmpdir}/order-detail.json" >/dev/null 2>&1; then
      timeline_len="$(jq -r '.timeline | if type == "array" then length else -1 end' "${tmpdir}/order-detail.json")"
      if [[ "${timeline_len}" =~ ^[0-9]+$ ]] && (( timeline_len > 0 )); then
        pass "order ${order_id} timeline non-empty (${timeline_len}): $(jq -c '{orderId,paymentToken,assetToken,timelineLength:(.timeline|length),timelineHead:.timeline[0:2]}' "${tmpdir}/order-detail.json")"
      else
        fail "order ${order_id} timeline empty: $(jq -c '{orderId,timeline:.timeline}' "${tmpdir}/order-detail.json")"
      fi
    else
      fail "GET /orders/${order_id} HTTP ${detail_code} body=$(snippet "${tmpdir}/order-detail.json")"
    fi
  fi
else
  fail "/orders HTTP ${orders_code} body=$(snippet "${tmpdir}/orders.json")"
fi

echo "=== summary ==="
if (( failures == 0 )); then
  echo "ALL CHECKS PASSED"
  exit 0
fi
echo "${failures} CHECK(S) FAILED"
exit 1
