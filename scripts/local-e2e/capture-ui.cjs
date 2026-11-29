#!/usr/bin/env node
/**
 * Local-only Playwright screenshot harness for the Handshake E2E simulation.
 *
 * Guarantees:
 *   - Every page navigation targets http://127.0.0.1:5173 (asserted before goto
 *     and again on the resulting page URL).
 *   - Every API request (browser or this process) targets http://127.0.0.1:8080.
 *   - Only loopback origins are reachable: the UI, the API and the four local
 *     anvil RPCs (8545-8548) configured by start-ui.sh. Anything else —
 *     hosted API, public RPC fallbacks, WalletConnect relay — is aborted before
 *     it leaves the browser and reported in the manifest.
 *
 * Orders are discovered dynamically from GET /orders?limit=100. A JSON manifest
 * is printed to stdout; nothing else is written to stdout.
 */
'use strict';

const { chromium } = require('/home/yusufakoredey/merview/node_modules/playwright');
const { mkdirSync } = require('node:fs');
const path = require('node:path');

const UI_BASE = 'http://127.0.0.1:5173';
const API_BASE = 'http://127.0.0.1:8080';
// Local anvil RPCs are safe loopback endpoints that start-ui.sh configures.
const LOCAL_RPCS = [8545, 8546, 8547, 8548].map((port) => `http://127.0.0.1:${port}`);
const ALLOWED_ORIGINS = [UI_BASE, API_BASE, ...LOCAL_RPCS];
const CHROME = '/usr/bin/google-chrome';
const REPO_ROOT = path.resolve(__dirname, '../..');
const OUT_REL = 'docs/screenshots/local-e2e';
const OUT_DIR = path.join(REPO_ROOT, OUT_REL);
const WAIT_MS = 2500;
const DESKTOP = { width: 1440, height: 900 };
const MOBILE = { width: 390, height: 844 };

const violations = [];      // guard failures that were NOT blocked (fatal)
const blockedRequests = []; // outbound requests the guard aborted (informational)
const errors = [];
const captures = [];
const skipped = [];
const pageErrors = [];

/** Exact-origin check: no hostname aliases, no https, no other ports. */
function isOrigin(url, origin) {
  try {
    const parsed = new URL(url);
    const expected = new URL(origin);
    return (
      parsed.protocol === expected.protocol &&
      parsed.hostname === expected.hostname &&
      parsed.port === expected.port
    );
  } catch {
    return false;
  }
}

function isNonNetwork(url) {
  return /^(data|blob|about):/i.test(url);
}

function assertUiUrl(url) {
  if (!isOrigin(url, UI_BASE)) {
    const message = `refusing navigation to non-local UI URL: ${url}`;
    violations.push({ kind: 'navigation', url, message });
    throw new Error(message);
  }
}

function assertApiUrl(url) {
  if (!isOrigin(url, API_BASE)) {
    const message = `refusing API request to non-local URL: ${url}`;
    violations.push({ kind: 'api-request', url, message });
    throw new Error(message);
  }
}

/** Node-side GET; redirects are refused so a local URL cannot bounce off-box. */
async function getApiJson(apiPath) {
  const url = API_BASE + apiPath;
  assertApiUrl(url);
  const res = await fetch(url, {
    redirect: 'error',
    signal: AbortSignal.timeout(10_000),
  });
  if (!res.ok) throw new Error(`GET ${url} -> HTTP ${res.status}`);
  return res.json();
}

/** UI's deriveStatus() "needs attention" branch, mirrored from the API row. */
function stalledKind(row, nowSeconds) {
  if (!row || row.status === 'settled' || row.status === 'refunded' || row.status === 'cancelled') return null;
  if (row.status === 'invalid' || row.invalid) return null;
  const deadline = Number(row.deadline ?? 0);
  const deadlinePassed = deadline > 0 && deadline <= nowSeconds;
  const decided = !!row.settleRequested || !!row.refundRequested;
  if (row.status === 'stalled') return 'STALLED';
  if (!deadlinePassed || decided) return null;
  const unclosedSeenLeg =
    (!!row.paymentSeen && !row.paymentClosed) || (!!row.assetSeen && !row.assetClosed);
  return unclosedSeenLeg ? 'WAITING_FOR_EXPIRY' : 'STALLED';
}

function orderSummary(row, derivedStatus) {
  if (!row) return null;
  return {
    orderId: row.orderId,
    apiStatus: row.status ?? null,
    derivedStatus: derivedStatus ?? null,
    refundReason: row.refundReason ?? null,
    expired: !!row.expired || row.status === 'expired',
    settleRequested: !!row.settleRequested,
    refundRequested: !!row.refundRequested,
    paymentClosed: !!row.paymentClosed,
    assetClosed: !!row.assetClosed,
    deadline: row.deadline ?? null,
  };
}

function pickOrders(items) {
  const rows = (Array.isArray(items) ? items : []).filter(
    (row) => row && typeof row.orderId === 'string' && /^0x[0-9a-fA-F]{64}$/.test(row.orderId),
  );
  const nowSeconds = Math.floor(Date.now() / 1000);

  const settledRow =
    rows.find((row) => row.status === 'settled') ||
    rows.find((row) => row.paymentClosed && row.assetClosed) ||
    null;

  const refundedRow =
    rows.find((row) => ['refunded', 'cancelled', 'expired'].includes(String(row.status ?? '').toLowerCase())) ||
    rows.find((row) => row.refundRequested && !!row.refundReason) ||
    null;

  const stalledEntry =
    rows.map((row) => ({ row, kind: stalledKind(row, nowSeconds) })).find((entry) => entry.kind) || null;

  return {
    settled: orderSummary(settledRow, 'SETTLED'),
    refunded: orderSummary(refundedRow, refundedRow?.status === 'expired' ? 'EXPIRED' : 'REFUNDED'),
    stalled: stalledEntry ? orderSummary(stalledEntry.row, stalledEntry.kind) : null,
    // The public tracker and the mobile detail reuse a real, existing order.
    verify: orderSummary(settledRow || refundedRow || stalledEntry?.row || rows[0],
      settledRow ? 'SETTLED' : null),
    mobileDetail: orderSummary(settledRow || refundedRow || rows[0], settledRow ? 'SETTLED' : null),
    totalOrders: rows.length,
  };
}

async function capturePage(context, shot) {
  const page = await context.newPage();
  page.setViewportSize(shot.viewport);
  page.on('pageerror', (err) => {
    pageErrors.push({ shot: shot.name, message: String(err && err.message || err) });
  });
  try {
    const url = UI_BASE + shot.route;
    assertUiUrl(url);
    await page.goto(url, { waitUntil: 'domcontentloaded', timeout: 30_000 });
    assertUiUrl(page.url());
    await page.waitForTimeout(WAIT_MS);
    const file = path.join(OUT_REL, `${shot.name}.png`);
    await page.screenshot({ path: path.join(REPO_ROOT, file), fullPage: false });
    captures.push({
      name: shot.name,
      file,
      route: shot.route,
      viewport: shot.viewport,
      orderId: shot.order ? shot.order.orderId : null,
      status: shot.order ? shot.order.derivedStatus : null,
      ok: true,
    });
  } catch (err) {
    const message = String(err && err.message || err);
    errors.push(`${shot.name}: ${message}`);
    captures.push({
      name: shot.name,
      file: null,
      route: shot.route,
      viewport: shot.viewport,
      orderId: shot.order ? shot.order.orderId : null,
      status: shot.order ? shot.order.derivedStatus : null,
      ok: false,
      error: message.slice(0, 300),
    });
  } finally {
    await page.close().catch(() => {});
  }
}

(async () => {
  mkdirSync(OUT_DIR, { recursive: true });

  let orders = null;
  let browser = null;

  try {
    // Discover orders; retry briefly so capture can be launched just after the API.
    for (let attempt = 1; attempt <= 4; attempt += 1) {
      try {
        const data = await getApiJson('/orders?limit=100');
        orders = pickOrders(data && data.items);
        break;
      } catch (err) {
        const message = String(err && err.message || err);
        if (attempt === 4) errors.push(`GET /orders?limit=100 failed: ${message}`);
        else await new Promise((resolve) => setTimeout(resolve, 500 * attempt));
      }
    }

    browser = await chromium.launch({
      headless: true,
      executablePath: CHROME,
      args: ['--no-sandbox', '--disable-dev-shm-usage'],
    });
    const context = await browser.newContext({ viewport: DESKTOP, deviceScaleFactor: 1 });

    // Local-only guard for every page request, including SSE (EventSource).
    // http://127.0.0.1:5173 is our own dev server: its static JSON/config
    // fetches are legitimate (Vite loads markets.json/contracts.json from it).
    // Only loopback origins are allowed; public RPC fallbacks, the hosted API
    // and the WalletConnect relay are aborted before they leave the browser.
    await context.route('**/*', async (route) => {
      const request = route.request();
      const url = request.url();
      if (isNonNetwork(url)) return route.continue();
      if (ALLOWED_ORIGINS.some((origin) => isOrigin(url, origin))) return route.continue();
      blockedRequests.push({ kind: 'external-request', url, type: request.resourceType() });
      return route.abort('blockedbyclient');
    });

    // Vite HMR is the only expected websocket; block every other one.
    await context.routeWebSocket('**/*', (ws) => {
      const url = ws.url();
      const httpUrl = url.replace(/^wss?:/, 'http:');
      if (ALLOWED_ORIGINS.some((origin) => isOrigin(httpUrl, origin))) {
        ws.connectToServer();
        return;
      }
      blockedRequests.push({ kind: 'external-websocket', url });
      ws.close({ code: 1008, reason: 'local-only harness' });
    });

    const shots = [
      { name: '01-home-desktop', route: '/', viewport: DESKTOP },
      { name: '02-orders-board-desktop', route: '/orders', viewport: DESKTOP },
      orders?.settled && {
        name: '03-settled-order-detail', route: `/orders/${orders.settled.orderId}`,
        viewport: DESKTOP, order: orders.settled,
      },
      orders?.refunded && {
        name: '04-refunded-order-detail', route: `/orders/${orders.refunded.orderId}`,
        viewport: DESKTOP, order: orders.refunded,
      },
      orders?.stalled && {
        name: '05-stalled-order-detail', route: `/orders/${orders.stalled.orderId}`,
        viewport: DESKTOP, order: orders.stalled,
      },
      orders?.verify?.orderId && {
        name: '06-verify-tracker', route: `/verify/${orders.verify.orderId}`,
        viewport: DESKTOP, order: orders.verify,
      },
      { name: '07-orders-board-mobile', route: '/orders', viewport: MOBILE },
      orders?.mobileDetail?.orderId && {
        name: '08-order-detail-mobile', route: `/orders/${orders.mobileDetail.orderId}`,
        viewport: MOBILE, order: orders.mobileDetail,
      },
      // Fresh browser context => no injected wallet: expect the empty state.
      { name: '09-my-orders-empty', route: '/my-orders', viewport: DESKTOP },
    ].filter(Boolean);

    const wanted = [
      '03-settled-order-detail', '04-refunded-order-detail', '05-stalled-order-detail',
      '06-verify-tracker', '08-order-detail-mobile',
    ];
    for (const name of wanted) {
      if (!shots.some((shot) => shot.name === name)) skipped.push(name);
    }

    for (const shot of shots) await capturePage(context, shot);
    await context.close();
  } catch (err) {
    errors.push(`fatal: ${String(err && err.message || err)}`);
  } finally {
    if (browser) await browser.close().catch(() => {});
  }

  const manifest = {
    ok: errors.length === 0 && violations.length === 0 && captures.every((shot) => shot.ok),
    generatedAt: new Date().toISOString(),
    uiBase: UI_BASE,
    apiBase: API_BASE,
    allowedOrigins: ALLOWED_ORIGINS,
    waitMs: WAIT_MS,
    fullPage: false,
    orders,
    captures,
    skipped,
    violations,
    blockedRequests,
    blockedNote: `${blockedRequests.length} non-local request(s) aborted by the local-only guard; none reached the network.`,
    pageErrors,
    errors,
  };
  console.log(JSON.stringify(manifest, null, 2));
  if (!manifest.ok) process.exitCode = 1;
})();
