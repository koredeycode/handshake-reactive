# Handshake — measured latency (full Option B, 2026-11-27)

## Method

On-chain `block.timestamp` deltas (1-second granularity) from the transaction
receipts of each proof hop. The observer in `ts/observe.ts` can record WebSocket
arrival times for a higher-resolution figure; both are reported because EVM
timestamps alone cannot prove sub-second differences. All hashes come from
`scripts/proof.sh` and are listed in [`DEPLOYMENT.md`](./DEPLOYMENT.md).

The measurement starts at the **second** origin lock: the loop cannot settle
before both legs exist, so the first leg's age is irrelevant to the arbiter's
critical path.

## Base → Unichain, payment-first (order `0xb0f4…5ff19`)

| Hop | Chain | UTC | Delta from second lock |
|---|---|---|---:|
| PaymentLocked (first leg) | Base Sepolia | 08:56:43 | −6 s |
| AssetLocked (second leg) | Unichain Sepolia | 08:56:49 | 0 s |
| react() with two CallbackRequest logs | Lasna | 08:56:49 | **0 s** |
| PaymentReleased | Base Sepolia | 08:56:50 | **+1 s** |
| AssetReleased | Unichain Sepolia | 08:56:51 | **+2 s** |

Both callbacks are requested in the same Lasna transaction; there is no
commit/release round trip and no keeper in the settlement path.

## Other pairs

The same mechanism was proven on all six ordered chain pairs (see the proof matrix
in [`DEPLOYMENT.md`](./DEPLOYMENT.md)). The arbiter hop is the same single `react()`
transaction everywhere; callback delivery is one or two block timestamps after it
on Base Sepolia, Unichain Sepolia and Ethereum Sepolia.

## Refund path

Refunds are driven by the cron heartbeat (`Cron10` on the live tagged deployment, `Cron100`-ready code on `main`) plus the permissionless `retry()`. In the Tier-1
timeout loops the deadline was 30 s; the refund callback landed on the payment
chain within the next cron interval after expiry. Cron billing is paid from the
RC's lREACT reserve, so the refund path is not instantaneous and requires funding
maintenance (see operational notes in [`DEPLOYMENT.md`](./DEPLOYMENT.md)).

## Distribution and reliability evidence

The on-chain table above is one loop. The full **local** four-chain matrix on `main` (48 orders, 541 transactions, same indexer and API as production) gives a distribution across 24 settled loops and 12 timeout refunds. These are **local fork** measurements of indexer-observed wall-clock deltas from the second lock, not live testnet receipts, and they include RPC/indexer delay.

| Measured locally (24 settled loops) | p50 | p95 | worst |
|---|---:|---:|---:|
| Second lock → `react()` with two `CallbackRequest`s | 150 ms | 431 ms | 759 ms |
| Second lock → first release | 291 ms | 1,674 ms | 1,701 ms |
| Second lock → second release | 344 ms | 1,695 ms | 1,722 ms |

Refund path (12 expired payment-only loops), `REFUND_REQUESTED` → `PaymentRefunded`: p50 53 ms, p95 96 ms, worst 1,507 ms. The worst case is one slow RPC/indexer delivery, not a contract delay. Raw evidence: `scripts/local-e2e/.local-flow-report.json` and the internal findings in [`internal/LOCAL-E2E-FINDINGS.md`](./internal/LOCAL-E2E-FINDINGS.md).

**Live loop count.** [DEPLOYMENT.md](DEPLOYMENT.md) records 8 fully proven settlement bundles plus timeout/refund loops; the hosted API currently lists 41 orders (9 open, 20 awaitingLock, 12 settling). Historical rows that predate the current indexer fixes can still project `settling`; the on-chain trails are complete.

## Cost of the heartbeat and a settlement

The RC pays for every delivered log from its lREACT reserve at `0x8888…8888`; `debt > 0` pauses delivery until a top-up.

| Item | Measurement / estimate |
|---|---|
| One settlement loop | 4 metered `react()` deliveries — two lock logs and two terminal logs — plus cron ticks during the window; the two releases are requested in one of those deliveries. Per-loop lREACT was not isolated from idle cron burn. |
| Idle cron (live tag, `Cron10` ~10 s) | ~5.016 lREACT burned in ~1.8 h with no orders → **~2.8 lREACT/hour ≈ 67 lREACT/day**, ~0.0078 lREACT per tick (~8,640 ticks/day) |
| Idle cron after the prepared `Cron100` cutover (~2 min) | ~6.7 lREACT/day (same subscriptions, 10× fewer ticks); **not deployed** |
| Escrow gas | Native ETH on each origin chain (~0.02 ETH per escrow in the recorded setup) |

On testnets these are faucet tokens, so the real recurring cost is the small Fly API machine. See [PLATFORM.md](PLATFORM.md) for the funding and alerting runbook.

## Why this needs Omni / Reactive

On the legacy Reactive network (~7 s blocks, ~7 s finality), the arbiter hop alone
would add 7–14 s to each loop, versus the measured 0 s here. For OTC/RFQ settlement
that window is exactly the inventory and price risk a market maker carries.

## Caveats

- Testnet numbers with purpose-built ERC-20s, not mainnet liquidity.
- EVM block timestamps have 1-second resolution; wall-clock observer numbers
  include network and observer delay.
- The single RC has 19 subscriptions, so cron burn is materially higher than in
  the old 7-subscription instances. Keep the RC funded; when `debt > 0`, Reactive
  stops delivering events until a top-up.
