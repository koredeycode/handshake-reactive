# Local end-to-end simulation — findings

**Branch:** `test/local-e2e-simulation` · **Base:** `317cc28` (`main` after PR #48)
**Run:** 2026-11-29T00:13:06Z → 00:15:41Z UTC
**Scope:** four forked Anvil chains, a local Postgres, the real API and the real UI, all on `127.0.0.1`. **No testnet deployment, no live transaction, no live service or database was written.**

---

## 1. Verdict

The full Option B flow works end to end against local forks: the RC + six escrows deploy with **19 subscriptions**, four user-flow scenarios produce **46 real local transactions**, the indexer ingests events from all four chains and hydrates terms from the RC, all four orders reach the expected API status, and the UI renders Settled / Refunded / Waiting-for-expiry states from live data.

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

## 3. Simulated user flows

| Scenario | Order ID | Flow | API result |
|---|---|---|---|
| happy-settlement | `0x5f05d3ee…28b9` | Base payment lock + Unichain asset lock → `react()` → both callbacks → both terminal events | `settled` ✅ |
| race-loser | `0x4517cd8e…6b95` | Base payment lock + two Sepolia asset sellers → winner settles, loser refunded | `settled` ✅ |
| stalled-unresolved | `0xb3a3ad45…51de` | Sepolia payment lock, no seller, deadline passed, **no** `expire()` | `awaitingLock` → UI `WAITING_FOR_EXPIRY` ✅ |
| stalled-expiry | `0x97f1e1c3…9029` | Sepolia payment lock, no seller, permissionless `expire()` → refund callback + terminal | `refunded` ✅ |

Full per-tx hashes are in the run report (`scripts/local-e2e/.local-flow-report.json`, gitignored) and the console log.

---

## 4. Indexer verification (evidence)

`/health`:

```json
{"ok":true,"database":true,"subscriptionCount":4,"outboxDepth":56}
```

Chain statuses — all four `live`, one subscription each, no reconnects:

```
5318007 live 1 lastBlock 9495009
84532   live 1
1301    live 1 lastBlock 69058777
11155111 live 1 lastBlock 12233354
```

`/metrics` showed `outbox_depth 56`, `indexer_events_total{chain="5318007",event="orderStateChanged"} 22`, `indexer_events_total{chain="1301",event="assetLocked"} 1`, `indexer_events_total{chain="5318007",event="callbackRequest"} 6`, and local RPC traffic.

`/orders?limit=100` returned 4 items. A sampled race-loser order had:

```json
{"status":"settled","settleRequested":true,"refundRequested":false,
 "paymentSeen":true,"assetSeen":true,"paymentClosed":true,"assetClosed":true,
 "winner":"0x70997970…18b32C","assetLockCount":1,"protocolViolation":null,
 "paymentToken":"0x2bf6…c1f3","assetToken":"0x2dE7…21C6","termsHash":"0x6ebe…0d"}
```

with a **15-entry timeline** whose head is the local Lasna `CREATED` tx `0xfeef92cf…e67663`. Terms were hydrated from the local RC, not inferred from the lock event.

**Conclusion: the indexer works correctly on local forks** — WS subscriptions, event decode, fold, terms hydration, SSE projection and REST all function together.

---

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

### F6 — Harness gotchas (documented, not product bugs)
- Anvil children must share a live parent shell; otherwise they are killed between tool calls. `run-all.sh` solves this by running the entire simulation in one command.
- `start-ui.sh` now force-frees port 5173 from stale untracked Vite processes.
- Sepolia fork source `https://ethereum-sepolia-rpc.publicnode.com` failed with "block not found"/archive 403; `https://sepolia.rpc.thirdweb.com` works. `start-chains.sh` defaults to the latter.
- Deployed addresses must be EIP-55 normalized for viem; `run-all.sh` does this.
- Local broadcast accounts need `anvil_setBalance` on all four forks before `forge script --broadcast`.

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
- `docs/LOCAL-E2E-FINDINGS.md`, `docs/screenshots/local-e2e/*.png`

No contract source was changed. No live transaction was sent.
