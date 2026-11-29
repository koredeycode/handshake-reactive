#!/usr/bin/env node
/**
 * Read-only audit of the local E2E orders against the relay's own report.
 *
 * Checks, for every order produced by relay.mjs:
 *   - the API status matches the scenario's expectedApiStatus;
 *   - every tx hash that should be indexed (createOrder, escrow locks,
 *     callbacks, RC react state changes) is present on the API order
 *     (legs[].txHash or timeline[].txHash);
 *   - mint/approve hashes are reported as intentionally non-indexed;
 *   - leg states are consistent with the scenario outcome;
 *   - no protocol violations were recorded on the order.
 *
 * The API URL is guarded to http://127.0.0.1 (or localhost). No writes, no
 * transactions, no contract calls. Report: .local-order-audit.json.
 */

import { readFileSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const SCRIPT_DIR = dirname(fileURLToPath(import.meta.url));
const REPORT_FILE = join(SCRIPT_DIR, '.local-flow-report.json');
const AUDIT_FILE = join(SCRIPT_DIR, '.local-order-audit.json');
const DEFAULT_API_URL = 'http://127.0.0.1:8080';

function resolveApiUrl(raw) {
  const u = new URL(raw);
  if (u.protocol !== 'http:' || (u.hostname !== '127.0.0.1' && u.hostname !== 'localhost')) {
    throw new Error(`[local-only] --api-url must be http://127.0.0.1 (or localhost), got ${raw}`);
  }
  return raw.replace(/\/$/, '');
}

function parseArgs(argv) {
  let apiUrl = DEFAULT_API_URL;
  for (let i = 0; i < argv.length; i += 1) {
    if (argv[i] === '--api-url' && argv[i + 1]) apiUrl = resolveApiUrl(argv[++i]);
    else throw new Error(`Unknown argument: ${argv[i]}`);
  }
  return { apiUrl };
}

/** Classify a relay tx-hash key by whether it produces an indexed order event. */
function hashClass(key) {
  if (key.endsWith(':mint') || key.endsWith(':approve')) return 'not-indexed';
  if (key.endsWith(':createOrder')) return 'required';
  if (key.includes(':lock')) return 'required';
  if (key.includes(':callback-')) return 'required';
  if (key.includes(':react-')) return 'informational';
  if (key.endsWith(':expire')) return 'informational';
  return 'informational';
}

function expectedLegStates(scenario) {
  const label = scenario.scenario ?? '';
  if (label.includes(':happy-settlement')) {
    return { payment: ['released'], asset: ['released'], status: 'settled' };
  }
  if (label.includes(':race-loser')) {
    return { payment: ['released'], asset: ['released', 'refunded'], status: 'settled' };
  }
  if (label.includes(':stalled-expiry')) {
    return { payment: ['refunded'], asset: [], status: 'refunded' };
  }
  if (label.includes(':stalled-unresolved')) {
    return { payment: ['locked'], asset: [], status: 'awaitingLock' };
  }
  return null;
}

async function fetchOrder(apiUrl, orderId) {
  for (let attempt = 0; attempt < 10; attempt += 1) {
    try {
      const res = await fetch(`${apiUrl}/orders/${orderId}`);
      if (res.ok) return await res.json();
      if (res.status !== 404) return null;
    } catch { /* API may still be starting */ }
    await new Promise((r) => setTimeout(r, 1000));
  }
  return null;
}

async function main() {
  const { apiUrl } = parseArgs(process.argv.slice(2));
  const report = JSON.parse(readFileSync(REPORT_FILE, 'utf8'));
  if (!report.ok) throw new Error(`Relay report is not ok: ${report.error ?? 'unknown error'}`);
  const scenarios = report.scenarios ?? [];
  const audit = {
    generatedAt: new Date().toISOString(),
    apiUrl,
    runId: report.runId,
    matrix: report.matrix ?? null,
    orders: [],
    summary: {
      orders: scenarios.length, found: 0,
      statusMatches: 0, statusMismatches: 0,
      requiredHashesChecked: 0, requiredHashesMissing: 0,
      informationalHashesMissing: 0, intentionallyNonIndexed: 0,
      legStateMatches: 0, legStateMismatches: 0,
      protocolViolations: 0,
    },
  };

  for (const s of scenarios) {
    const order = await fetchOrder(apiUrl, s.orderId);
    const row = {
      scenario: s.scenario, orderId: s.orderId,
      sellerMode: s.sellerMode ?? null,
      expectedStatus: s.expectedApiStatus,
      status: order?.status ?? null,
      statusMatch: Boolean(order && order.status === s.expectedApiStatus),
      txHashes: {
        total: Object.keys(s.txHashes ?? {}).length,
        required: [], requiredPresent: [], requiredMissing: [],
        informational: [], informationalMissing: [], nonIndexed: [],
      },
      legs: [], legStateMatch: null, legStateDetail: null,
      protocolViolations: [],
      found: Boolean(order),
    };
    if (!order) {
      audit.orders.push(row);
      continue;
    }
    audit.summary.found += 1;
    if (row.statusMatch) audit.summary.statusMatches += 1;
    else audit.summary.statusMismatches += 1;

    const present = new Set([
      ...(order.legs ?? []).map((l) => l.txHash),
      ...(order.timeline ?? []).map((e) => e.txHash),
    ].filter(Boolean));
    for (const [key, hash] of Object.entries(s.txHashes ?? {})) {
      const cls = hashClass(key);
      if (cls === 'not-indexed') {
        row.txHashes.nonIndexed.push({ key, hash });
        audit.summary.intentionallyNonIndexed += 1;
      } else if (cls === 'required') {
        audit.summary.requiredHashesChecked += 1;
        const item = { key, hash, present: present.has(hash) };
        row.txHashes.required.push(item);
        if (item.present) row.txHashes.requiredPresent.push(item);
        else {
          row.txHashes.requiredMissing.push(item);
          audit.summary.requiredHashesMissing += 1;
        }
      } else {
        const item = { key, hash, present: present.has(hash) };
        row.txHashes.informational.push(item);
        if (!item.present) {
          row.txHashes.informationalMissing.push(item);
          audit.summary.informationalHashesMissing += 1;
        }
      }
    }

    row.legs = (order.legs ?? []).map((l) => ({
      role: l.role, seller: l.seller, state: l.state,
      chainId: l.chainId, txHash: l.txHash,
    }));
    const expected = expectedLegStates(s);
    if (expected) {
      const payment = row.legs.filter((l) => l.role === 'payment').map((l) => l.state).sort();
      const asset = row.legs.filter((l) => l.role === 'asset').map((l) => l.state).sort();
      const wantPayment = [...expected.payment].sort();
      const wantAsset = [...expected.asset].sort();
      row.legStateMatch = JSON.stringify(payment) === JSON.stringify(wantPayment)
        && JSON.stringify(asset) === JSON.stringify(wantAsset);
      row.legStateDetail = {
        payment: { actual: payment, expected: wantPayment },
        asset: { actual: asset, expected: wantAsset },
      };
      if (row.legStateMatch) audit.summary.legStateMatches += 1;
      else audit.summary.legStateMismatches += 1;
    }

    const violations = (order.timeline ?? []).filter((e) => e.payload?.protocolViolation === true);
    row.protocolViolations = violations.map((e) => ({
      stage: e.stage, txHash: e.txHash, chainId: e.chainId, payload: e.payload,
    }));
    audit.summary.protocolViolations += row.protocolViolations.length;
    audit.orders.push(row);
  }

  audit.ok = audit.summary.found === audit.summary.orders
    && audit.summary.statusMismatches === 0
    && audit.summary.requiredHashesMissing === 0
    && audit.summary.legStateMismatches === 0
    && audit.summary.protocolViolations === 0;

  writeFileSync(AUDIT_FILE, `${JSON.stringify(audit, null, 2)}\n`);
  console.log(JSON.stringify({
    ok: audit.ok,
    summary: audit.summary,
    statusMismatches: audit.orders.filter((o) => !o.statusMatch).map((o) => ({
      scenario: o.scenario, expected: o.expectedStatus, actual: o.status,
    })),
    requiredHashesMissing: audit.orders.flatMap((o) => o.txHashes.requiredMissing.map((h) => ({
      scenario: o.scenario, ...h,
    }))),
    legStateMismatches: audit.orders.filter((o) => o.legStateMatch === false).map((o) => ({
      scenario: o.scenario, ...o.legStateDetail,
    })),
    protocolViolations: audit.orders.flatMap((o) => o.protocolViolations.map((v) => ({
      scenario: o.scenario, ...v,
    }))),
    auditFile: AUDIT_FILE,
  }, null, 2));
  if (!audit.ok) process.exitCode = 1;
}

await main().catch((e) => {
  console.error(`[audit-orders] FAILED: ${e?.message ?? String(e)}`);
  process.exitCode = 1;
});
