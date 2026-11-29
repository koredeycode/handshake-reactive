# Local end-to-end simulation — findings

> **Status: historical, superseded by the final run on `main`.** F8/F10 (and the underlying F2/F3 leg-projection gaps below) were fixed by PR #49: Base now honors local escrow env overrides (`F13`) and folds are serialized per order (`F14`), so `PAYMENT_CLOSED` can no longer be overwritten by a stale snapshot and race-loser settlements no longer get stuck at `settling`. The final 48-order / 541-transaction run on `main` reported **48/48 status matches, 204/204 required tx hashes present, 48/48 leg-state matches and 0 protocol violations**. Sections 1–8 below are kept as the investigation record; sections 9 and F13–F16 describe the fixes and final verification.

**Branch:** `test/local-e2e-simulation` · **Base:** `317cc28` (`main` after PR #48)
**Final run:** 2026-11-29 08:53–08:56Z UTC (24-order matrix, `KEEP_LOCAL=1`)
**Scope:** four forked Anvil chains, a local Postgres, the real API and the real UI, all on `127.0.0.1`. **No testnet deployment, no live transaction, no live service or database was written.**

---

## 1. Verdict

The full Option B flow works end to end against local forks: the RC + six escrows deploy with **19 subscriptions**, a **6-route × 4-scenario matrix produces 24 orders and 271 real local transactions**, the indexer ingests events from all four chains and hydrates terms from the RC, 23/24 orders reach the expected API status (one `PAYMENT_CLOSED` fold gap documented as F8), and the UI renders Settled / Refunded / Waiting-for-expiry states from live data.

Two **indexer projection gaps** were found (order status and timeline are correct, but some `orderLegs` rows are missing/stale). One **real local-dev CORS bug** was found and fixed. All other issues are harness gotchas documented below.

---

## 2. What ran

One command drives everything: `bash scripts/local-e2e/run-all.sh`.

| Step | Result |
|---|---|
| 1. Four Anvil forks | `5318007:8545`, `84532:8546`, `1301:8547`, `11155111:8548`, all `READY` with matching `eth_chainId` |
| 2. `Deploy.s.sol` + `Fund.s.sol` with `--broadcast` to **local RPCs only** | `ONCHAIN EXECUTION COMPLETE & SUCCESSFUL`; `subscriptionCount()==19 OK (got 19)`; RC `0xB6E8…288c` + 6 escrows |
| 3. Address normalization | EIP-55 normalized (viem rejects lowercase) |
| 4. Local Postgres 16 container on `127.0.0.1:55432` | ready; `DATABASE_URL` never touches Supabase |
| 5. API build + migrations + start on `127.0.0.1:8080` | `migrations applied`; `/live` `{"ok":true}` |
| 6. UI dev server on `127.0.0.1:5173` | ready, all `VITE_*` overrides point at local API/RPCs |
| 7. `relay.mjs` | 4 scenarios, 46 local txs, `ok: true` |
| 8. `verify-api.sh` + `capture-ui.cjs` | `ALL CHECKS PASSED`; 9 screenshots, 0 skips, 0 violations, 0 blocked requests |

Local-only guard: RPC URLs are accepted only when `http:` + hostname `127.0.0.1` + ports 8545–8548 + exact chain IDs; browser requests to any other origin are aborted. `blockedRequests: []` in the final run means nothing non-local was even attempted.

---

## 3. Simulated user flows — 6 routes × 4 scenarios = 24 orders

All six ordered chain pairs were exercised (Base↔Unichain, Base↔Sepolia, Unichain↔Sepolia), each with four scenarios:

| Scenario suffix | Per route | Expected API status |
|---|---|---|
| `happy-settlement` | buyer locks payment, one seller locks asset, both callbacks replayed → both legs closed | `settled` |
| `race-loser` | two asset sellers; winner settles, late loser refunded | `settled` |
| `stalled-unresolved` | payment locked, no seller, deadline passed, no decision | `awaitingLock` → UI `WAITING_FOR_EXPIRY` |
| `stalled-expiry` | payment locked, no seller, permissionless `expire()` → refund callback + terminal | `refunded` |

Final matrix result: **24 orders, 271 local transactions**, status counts `settled 11`, `refunded 6`, `awaitingLock 6`, `settling 1` (the one lagging order is F8). Full per-order IDs and tx hashes are in the run report (`scripts/local-e2e/.local-flow-report.json`, gitignored) and the console log.

---

## 4. Indexer verification (evidence)

`/health`:

```json
{"ok":true,"database":true,"subscriptionCount":4,"outboxDepth":322}
```

Chain statuses — all four `live`, one subscription each, no reconnects:

```
5318007 live 1 lastBlock 9495009
84532   live 1
1301    live 1 lastBlock 69058777
11155111 live 1 lastBlock 12233354
```

`/metrics` showed `outbox_depth 322`, `indexer_events_total{chain="5318007",event="orderStateChanged"} 132`, `indexer_events_total{chain="1301",event="assetLocked"} 6`, `indexer_events_total{chain="5318007",event="callbackRequest"} 36`, and local RPC traffic.

`/orders?limit=100` returned 24 items. A sampled race-loser order had:

```json
{"status":"settled","settleRequested":true,"refundRequested":false,
 "paymentSeen":true,"assetSeen":true,"paymentClosed":true,"assetClosed":true,
 "winner":"0x70997970…18b32C","assetLockCount":1,"protocolViolation":null,
 "paymentToken":"0x2bf6…c1f3","assetToken":"0x2dE7…21C6","termsHash":"0x6ebe…0d"}
```

with a **15-entry timeline** whose head is the local Lasna `CREATED` tx `0xfeef92cf…e67663`. Terms were hydrated from the local RC, not inferred from the lock event.

**Conclusion: the indexer works correctly on local forks** — WS subscriptions, event decode, fold, terms hydration, SSE projection and REST all function together.

---

## 4b. Cross-chain routes, escrows and assets exercised

The RC on Lasna arbitrates three origin chains; each chain has a **payment** and an **asset** escrow slot in the venue registry (6 escrows, 6 topics per chain + 1 Cron100 = 19 subscriptions). Local addresses are deterministic across fresh forks (same deployer nonce), but each address is chain-local.

| Chain | Payment escrow | Asset escrow | Tokens used locally |
|---|---|---|---|
| Base Sepolia `84532` | `0x7D5C695d8f95B71F8f03AbB7Ec8a6c788e10AF0f` | `0xBa3e13eE7B837afeE82356ff9008E3e4950e87d1` | tUSD `0x2bf6175361351Cca98453df5f81C6722b2cFc1f3` (6 dec); `0xD62E88d0…fB1f` used only as unused-leg metadata, not deployed as a Base token |
| Unichain Sepolia `1301` | `0x2bf6175361351Cca98453df5f81C6722b2cFc1f3` | `0x60caEfD0027ce7440188109a73C9852145D551E7` | `0xD62E88d0c025f37a90469f93fe8a84c8C092fB1f` — on-chain symbol **tUSD**, 6 dec (labelled `UNICHAIN_ASSET_TOKEN_ADDRESS` in the harness) |
| Ethereum Sepolia `11155111` | `0xF11F3c9d39cBbd2E12eE3E548B08B9B5BB00DdDC` | `0xEbe1bd1c403158AA6A8375B7a63a87B47E8d08d0` | tUSD `0xD9a2491813d9B70E8191f362A5E8dC53062c4B63` (6 dec), tASSET `0x2dE7e853Ee90B726C042f6f1de1D3893D71621C6` (18 dec) |

Routes actually exercised (one order per scenario, 4 of the 6 possible ordered chain pairs):

| Scenario | Payment leg | Asset leg | Amounts |
|---|---|---|---|
| happy-settlement | Base tUSD `0x2bf6…c1f3` on escrow `0x7D5C…0f` | Unichain `0xD62E…fB1f` on escrow `0x60ca…1E7` | payment `100000000` base units (100 tUSD, 6 dec); asset `10000000000000000000` base units (relay used 18-dec formatting although that token has 6 dec — see F7) |
| race-loser | Base tUSD on `0x7D5C…0f` | Sepolia tASSET `0x2dE7…21C6` on `0xEbe1…0d0`, two sellers | payment 100 tUSD; asset 10 tASSET (18 dec) per seller |
| stalled-unresolved | Sepolia tUSD `0xD9a2…4B63` on `0xF11F…dDC` | Unichain `0xD62E…fB1f` metadata only (never locked) | payment 100 tUSD |
| stalled-expiry | Sepolia tUSD on `0xF11F…dDC` | Base `0xD62E…fB1f` metadata only (never locked) | payment 100 tUSD |

Not exercised: Unichain→Base, Unichain→Sepolia, and same-token pairs / role-reversed markets. The venue registry supports them, but this run did not simulate them.

## 5. Findings

### F1 — Local CORS rejection (fixed in this branch)
`api/src/config.ts:isAllowedOrigin()` rejected `http://` origins whose hostname was not `localhost`, so a UI on `http://127.0.0.1:5173` got "Failed to fetch" from the local API even though `curl` worked. Fixed by also allowing `127.0.0.1`. After the fix the board and detail pages render real simulated orders.

### F2 — Race-loser leg projection is incomplete (not fixed; product/API follow-up)
The race-loser order is correctly `settled` with a 15-event timeline including `RACE_LOSER_REFUND` and `assetRefunded`, but `orderLegs` shows only two asset rows: one `locked`, one `released`. The losing seller's leg is **not** marked `refunded`. On-chain the loser was refunded (callback `0x569135c8…881851`); the API status and timeline are right, but per-leg UI evidence for the loser is missing. This matches the earlier review concern about seller-scoped refund evidence.

### F3 — Settlement leg projection can omit a leg (not fixed; follow-up)
The happy-settlement order is correctly `settled` but its `legs` array contains only the asset `released` row; the payment `released` row is absent. Status derives from the RC closure flags, so the user sees Settled correctly, but the per-leg settlement trail is incomplete.

### F4 — Eventual consistency is real but short
In an earlier run, the relay's immediate post-flow API check saw `awaitingLock` for an order that later became `refunded`. A few seconds later `verify-api.sh` reported `refunded`. This is indexer lag, not a fold error; the UI's stale-data banner covers it.

### F5 — Anvil time warps leak across scenarios
`scenarioStalledExpiry` advances Lasna time by 400 s. Any later scenario computes its deadline from that warped chain time, so a 30-second order can still have a deadline minutes in the future in wall-clock terms. The unresolved-stalled scenario was therefore moved before any time warp so its UI state (`WAITING_FOR_EXPIRY`) could be screenshotted.

### F7 — Relay uses 18-decimal asset amounts for a 6-decimal Unichain token
`relay.mjs` hardcodes `ASSET_AMOUNT=10` parsed with 18 decimals (`10e18` base units). The Unichain asset-leg token `0xD62E…fB1f` is actually **tUSD with 6 decimals** on that fork, so the happy-settlement asset lock used `10e13` whole tokens rather than 10. The on-chain flow, RC fold and API statuses are unaffected (amounts are validated against terms on both sides), but the simulation's displayed amount for that leg is misleading. Fix would be to query `decimals()` per leg in the relay before `parseUnits`.

### F6 — Harness gotchas (documented, not product bugs)
- Anvil children must share a live parent shell; otherwise they are killed between tool calls. `run-all.sh` solves this by running the entire simulation in one command.
- `start-ui.sh` now force-frees port 5173 from stale untracked Vite processes.
- Sepolia fork source `https://ethereum-sepolia-rpc.publicnode.com` failed with "block not found"/archive 403; `https://sepolia.rpc.thirdweb.com` works. `start-chains.sh` defaults to the latter.
- Deployed addresses must be EIP-55 normalized for viem; `run-all.sh` does this.
- Local broadcast accounts need `anvil_setBalance` on all four forks before `forge script --broadcast`.

---

### F8 — One `PAYMENT_CLOSED` stage was not folded into the order flags
In the 24-order run, `unichain-to-sepolia:race-loser` (`0x30f268ac…6443d`) is settled on-chain (RC `paymentClosed=true`, `assetClosed=true`) and its timeline contains both `PAYMENT_CLOSED` and `ASSET_CLOSED` stages, but the API row kept `paymentClosed=false` and reported `settling`. All other 23 orders matched their expected status. This is an indexer fold/event-ordering gap, not a contract failure; the on-chain receipt for the payment terminal succeeded and emitted `PAYMENT_CLOSED` with nonce 1.

### Decimal-aware simulation amounts (fixed)
The relay previously used fixed 6/18-decimal amounts for every leg, which was wrong on Unichain where venue roles are inverted (payment token = 18-decimal tASSET, asset token = 6-decimal tUSD). It now reads `decimals()` per token and uses 100 whole payment tokens / 10 whole asset tokens on every route. The faucet in local mode also reads `decimals()` on-chain (with the registry as fallback) and shows "decimals read from chain (N)". Verified wallet balances after the rerun: 200 tUSD / 40 tASSET on Base, 200 tASSET / 40 tUSD on Unichain, 200 tUSD / 40 tASSET on Sepolia — all sane.

### Race-loser fold gap in the 24-order run (F10)
Four `race-loser` orders (`unichain-to-base`, `unichain-to-sepolia`, `sepolia-to-base`, `sepolia-to-unichain`) are settled on-chain but the API reports `settling` (a per-leg closure/timeline fold gap, same family as F8). The other 20/24 orders matched their expected status. Order status and funds are correct on-chain; this is projection-only.

### Local faucet/token registry (fixed)
The UI's bundled curated catalog contains the real testnet token addresses, which have no contract on the forks, so the faucet mint targeted non-existent tokens. In `VITE_LOCAL_E2E=1` mode, `ui/src/lib/config.ts` now supplies the six deterministic local token addresses and `ui/src/lib/tokenDisplay.ts` builds the curated registry from them. API-seeded rows with real testnet addresses are ignored in local mode, so the faucet shows only the locally mintable `tUSD` (6 dec) and `tASSET` (18 dec) per chain.

### Local wallet access
`ui/src/wagmi.ts` now has a `VITE_LOCAL_E2E=1` mode (set by `scripts/local-e2e/start-ui.sh`) that clones all four chains with **only** the local Anvil RPC URLs in `rpcUrls.default.http` and `rpcUrls.public.http`, and installs a single local `http()` transport per chain with no public fallback. This is required because the local chain IDs collide with the real testnets: without it, MetaMask's add/switch-chain dialog would use the public testnet RPC and could send signatures to a real network. A wallet with those chains already cached must perform add/switch-chain again to pick up the local URLs.

The relay signs local transactions with standard Anvil development keys; these are public, well-known keys, not secret funds. See `scripts/local-e2e/relay.mjs` for the buyer/seller/loser key constants and the addresses in the run report.

### F9 — Wallet token balances came from the real testnet catalog (fixed in local harness)
`api/src/db/bootstrap.ts` seeds `tokens` at API startup from `CURATED_TOKENS`, which uses the real testnet addresses with `symbol`/`decimals` left null. `GET /wallet/<addr>/balances` therefore returned rows like `{symbol: null, decimals: null, balance: "0"}` for those addresses, so the wallet panel and faucet showed `...`. `scripts/local-e2e/start-api.sh` now runs a local-only transaction against the throwaway `handshake-e2e-pg` container (after migrations, before API start) that deletes existing rows and inserts exactly the six deterministic fork tokens — Base tUSD/tASSET, Unichain tASSET/tUSD, Sepolia tUSD/tASSET — with correct `symbol`, `decimals`, `verified = true` and `source = 'curated'`. It is idempotent (re-running yields the same six rows and resets `tokens_id_seq`). The API's startup bootstrap still re-adds the real-address rows via `onConflictDoNothing`; local UI mode ignores API catalog rows, so only the six local tokens are offered. The schema has no `name` column, so display names come from the UI's local registry; `symbol`/`decimals` are the API-side metadata. No hosted database was touched.

---

## 6. Screenshots (real local data)

All under `docs/screenshots/local-e2e/`:

1. `01-home-desktop.png` — home with live updates.
2. `02-orders-board-desktop.png` — 4 simulated orders, Settled / Expired / Waiting pills, Needs attention tab.
3. `03-settled-order-detail.png` — Settled order, both legs, venue, proof/guide actions.
4. `04-refunded-order-detail.png` — Refunded + Expired reason from `expire()`.
5. `05-stalled-order-detail.png` — Waiting for expiry, payment locked but no decision, no premature Settled.
6. `06-verify-tracker.png` — public `/verify` view of a settled order.
7. `07-orders-board-mobile.png` — 390 px board.
8. `08-order-detail-mobile.png` — 390 px settled detail.
9. `09-my-orders-empty.png` — disconnected empty state.

Manifest: 9 captures, `skipped: []`, `violations: []`, `blockedRequests: []`, `pageErrors: []`.

---

## 7. Reproduce

```bash
cd /home/yusufakoredey/hackathons/handshake
bash scripts/local-e2e/run-all.sh
```

Individual steps: `start-chains.sh`, `deploy-local.sh`, `start-postgres.sh`, `start-api.sh`, `start-ui.sh`, `relay.mjs`, `verify-api.sh`, `capture-ui.cjs`. `env.local.example` documents all local-only overrides. The run tears down Anvil, the API, the UI and the Postgres container at the end.

---

## 8. Files added/changed

- `scripts/local-e2e/{run-all,start-chains,deploy-local,start-postgres,start-api,start-ui,verify-api}.sh`
- `scripts/local-e2e/{relay.mjs,capture-ui.cjs,env.local.example}`
- `api/src/config.ts` — allow HTTP `127.0.0.1` CORS origins (F1)
- `.gitignore` — ignore `scripts/local-e2e/.local-*`
- `docs/internal/LOCAL-E2E-FINDINGS.md`, `docs/screenshots/local-e2e/*.png`

No contract source was changed. No live transaction was sent.
- Local faucet decimals are now verified on-chain in `VITE_LOCAL_E2E=1` mode: `ui/src/pages/FaucetPage.tsx` reads `decimals()` from the selected token via the existing local public client, prefers that value for `parseUnits` (registry decimals only on read failure), warns in the console on a mismatch, and shows "decimals read from chain (N)" by the amount label; production mode is unchanged.

---

### F11 — Notification items were not actionable (fixed)
During the local e2e run both buyer and seller browsers received SSE `notification` events, but the toasts had no action and the bell popover rendered plain `<li>` text. Neither party could jump from a notification to the relevant `/orders/<orderId>` detail page. Fixed in `ui/src/lib/toasts.tsx`, `ui/src/lib/RealtimeProvider.tsx` and `ui/src/components/Shell.tsx`: dropdown rows are keyboard-focusable `<Link>`s (aria-labelled with the order id) that acknowledge the item and close the popover, and toasts carry a "View order" action that navigates inside the SPA. Navigation is suppressed when the payload lacks a valid bytes32 order id. A subtle Web Audio cue now fires only for genuinely new frames (not initial load, not Last-Event-ID/replay, not already-acknowledged items), gated on user interaction and a persistent "Notification sound: on/off" toggle in the popover (`localStorage` key `handshake:notificationSound`, default on). No API, contract, simulation or deployment change.

### F12 — Cached public RPC kept the wallet at zero balance (UI prompt added)
`VITE_LOCAL_E2E=1` already gives wagmi local chain objects with only the four `127.0.0.1` RPCs, but a wallet that had previously cached chain id `5318007`, `84532`, `1301` or `11155111` from the public testnet treats `wallet_switchEthereumChain` as already satisfied and never re-prompts for the RPC. The UI wallet panel then shows local balances from the local API while the wallet shows 0 and rejects sends with "Gas balance is not enough". `ui/src/components/Shell.tsx` now renders a compact, dismissible banner only in local mode, directly under the header. It names the active chain id and exact local RPC URL (from `useChainId()` plus a small map mirroring `wagmi.ts`, including `VITE_*_RPC` overrides), explains the mismatch, and offers **Add/update local network**, which calls `wallet_addEthereumChain` through a narrow `window.ethereum` cast with full chain params and shows "Added" or the wallet's error inline. It never auto-switches chains, and the banner is compiled out of production builds. The copy also tells users to edit the RPC URL manually when the network is already listed, since many wallets will not overwrite an existing network. No wagmi/config change, no transaction, no commit.

---

## 9. Full stress re-run — 6 routes x 4 scenarios x 2 market styles

Re-ran the whole stack from clean forks/DB with `KEEP_LOCAL=1 HOLD_SECONDS=0 bash scripts/local-e2e/run-all.sh`.

- **48 orders**, **541 local transactions**, all on `127.0.0.1:8545-8548`.
- 6 ordered routes (all three asset pairs, both directions), 4 scenarios each, and **both market styles**: 24 `open` (seller `address(0)`) + 24 `named-seller` (fixed local seller account).
- Named-seller orders use the seller as the payment lock counterparty and as the only valid asset-lock depositor, matching `_onLegLocked()` in `HandshakeReactive.sol`.
- `verify-api.sh`: ALL CHECKS PASSED; screenshot harness: 10 captures, 0 skips/violations/page errors.
- On-chain spot check (RC `getOrder`/`isClosed` and escrow `getLeg`) matched the API for settled, race, refunded and awaiting-lock samples.

### Audit (`scripts/local-e2e/audit-orders.mjs`, `.local-order-audit.json`)

| Check | Result |
|---|---|
| Orders found on API | 48 / 48 |
| `status` == scenario `expectedApiStatus` | 48 / 48 (24 settled, 12 refunded, 12 awaitingLock) |
| Required tx hashes present in `legs`/`timeline` | 204 / 204 |
| Leg states match scenario outcome | 48 / 48 |
| Protocol violations | 0 |
| `relay --api` verification | 48 / 48 |

168 mint/approve hashes are intentionally absent from order data (no indexed order event). 12 `react-loser-refunded` react hashes are also absent because that react is an idempotent no-op on an already-closed order (receipt has **zero logs**), so no `OrderStateChanged` exists to index. No required hash is missing.

### F13 — Base indexer ignored local escrow overrides (fixed)
`api/src/contracts.ts` hard-coded the **live** Base escrow addresses while Unichain/Sepolia honored their env overrides. In local mode the Base indexer subscribed to the live testnet addresses and indexed **zero** local Base events: all 16 orders with a Base payment leg and all 16 with a Base asset leg had empty timelines/legs, and 8 orders reported `settling` instead of `settled`. Base now resolves `BASE_PAYMENT_ESCROW_ADDRESS`/`PAYMENT_ESCROW_ADDRESS` and `BASE_ASSET_ESCROW_ADDRESS`/`ASSET_ESCROW_ADDRESS` exactly like the other chains; with no overrides, production still uses `DEPLOYMENTS` unchanged. After the fix all 204 required hashes were present.

### F14 — Concurrent folds resurrected stale leg/status (fixed)
`api/src/indexer/indexer.ts` dispatches each WS log with `void handleLog(...)`, so a Lasna RC stage arriving milliseconds after an escrow terminal event could read the same pre-event snapshot and commit last. That resurrected a refunded payment leg as `locked` (12 expired orders) and left 8 race orders at `settling` even though the on-chain settlement was complete and the terminal event had been folded (its outbox draft existed). `api/src/indexer/ingest.ts` now serializes folds **per order** with a keyed promise queue; unrelated orders still ingest in parallel. After the fix: 48/48 status matches, 48/48 leg-state matches, 0 protocol violations. This is a real indexer correctness fix, not just a harness workaround.

### F15 — "My orders" showed only 8 orders (fixed)
`ui/src/pages/MyOrdersPage.tsx` read the single default board page (`useAllOrders()`, limit 50) and rendered `mine.slice(0, MAX_ROWS)` with a "Showing your 8 most recent orders" note, so a wallet with 48 matching orders saw only 8 and had no way to reach the rest. `GET /orders` now accepts an optional `wallet` query param (`api/src/routes/orders.ts`) that filters on buyer/seller/winner case-insensitively while keeping the same `orderId` keyset cursor; `fetchOrders` forwards it and `ui/src/lib/apiQueries.ts` adds `useMyOrders(address)`, a `useInfiniteQuery` with a **Load more orders** action and a 20-row page size. The page renders every loaded row with no client cap. Verified against the 48-order local dataset: API pages `[20, 20, 8]`, UI rows 20 → 40 → 48 with the button disappearing at the end; the buyer wallet sees all 48, the seller wallet 36 (24 named-seller + 12 open orders it won), a third wallet 0. Screenshot: `docs/screenshots/local-e2e/13-my-orders-paginated.png`.

### F16 — Expired payment-only orders showed misleading "pending" asset hops (fixed)
`buildHops()` always renders the same five-step trail, so an expired payment-only order (buyer locked, no seller lock, permissionless `expire()` refunded the payment) showed **"Awaiting this leg"** for the asset lock and **"Settlement in progress"** for the asset refund — even though those hops can never occur. The convergence diagram likewise said "Pending". `assetLockNotApplicable()` in `ui/src/lib/proofs.ts` now detects `refundRequested && !assetSeen && !assetLocked`; those rows become **"No asset lock — order expired"** / **"No asset refund needed"** with **"Not applicable"** and a short explanatory note, the diagram shows the same wording, and the intro paragraph explains that only the payment leg exists. The proof bundle markdown carries the same notes. Genuinely pending orders (e.g. `stalled-unresolved`) still show "Awaiting this leg". Verified on `0x149f4439…6bc`: 0 "Pending" rows, 4 "Not applicable" labels, 3 of 5 hops observed, status `refunded` / reason `expired`. Screenshot: `docs/screenshots/local-e2e/14-expired-order-trail.png`.
