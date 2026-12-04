# Handshake — measured latency (Cron100 deployment, 2026-12-01)

## Method

On-chain block.timestamp deltas from transaction receipts. Each chain has 1-second timestamp granularity and independent clocks, so the reactive hop reads as the same second (occasionally -1/+1) from different chains. All hashes are from docs/DEPLOYMENT.md.

Measurement starts at the SECOND origin lock: the arbiter cannot settle before both legs exist.

## Settlement — Base -> Unichain, order 0xf5d1cf...88844a

| Hop | Chain | UTC (epoch) | Delta from second lock |
|---|---|---:|---:|
| PaymentLocked (first leg) | Base Sepolia | 1796120781 | -3 s |
| AssetLocked (second leg) | Unichain Sepolia | 1796120784 | 0 s |
| react() with two CallbackRequests | Lasna | 1796120783 | 0 s (same second; -1 by clock skew) |
| PaymentReleased | Base Sepolia | 1796120785 | **+1 s** |
| AssetReleased | Unichain Sepolia | 1796120786 | **+2 s** |

Both releases are requested in one Lasna transaction; there is no commit/release round trip and no keeper in the settlement path.

## Refund path — payment-only order 0xbb35c0...acc82e0

| Hop | Chain | UTC (epoch) | Delta |
|---|---|---:|---:|
| Deadline (order terms) | Lasna | 1796122984 | 0 s |
| Cron100 decision + refund CallbackRequest | Lasna | 1796123038 | +54 s |
| PaymentRefunded | Base Sepolia | 1796123040 | **+56 s** |

No manual call was made. Cron100 fires roughly every 2 minutes (blocks divisible by 100), so the worst-case refund latency is about 2 minutes plus the short callback delay.

## Why Reactive / Omni is necessary

A legacy network with ~7 s blocks would add 7-14 s to the arbiter hop alone. On Lasna's ~1 s finality the decision lands in the same second as the second lock. For OTC/RFQ settlement that window is the market maker's inventory and price risk.

## Cost and reliability numbers

- Subscriptions remain 19 (18 event + one cron). The live `bbc1540e` deployment uses `Cron100` (~2 min, ~6-7 lREACT/day idle); the retired `live-2026-11-27` deployment used `Cron10` (~10 s, ~67 lREACT/day).
- RC reserves are prepaid at about 200 lREACT; debt is 0 while delivery is healthy. When debt is positive, Reactive stops delivering events until a top-up.
- Escrow gas: about 0.02 ETH per escrow on Base/Sepolia and 0.005 on Unichain.
- Live testnet loops with published receipts on the Cron100 deployment: one full
  settlement and one timeout refund (tables above). There is **no live
  p50/p95/worst distribution**: n=1 settlement loop, so no multi-sample live
  statistics are claimed. The README headline table is that live loop.
- **Local four-chain Anvil fork matrix (local fork, n=24, wall-clock incl.
  RPC/indexer delay — NOT live testnet):** second lock → `react()` p50 150 ms,
  p95 431 ms, worst 759 ms; second lock → second release p50 344 ms, p95 1,695 ms,
  worst 1,722 ms. These are observer wall-clock numbers, not on-chain receipts.

## Caveats

- Testnet tokens with public mint, not mainnet liquidity.
- 1-second block timestamps and cross-chain clock skew; wall-clock observer numbers include network and indexer delay.
- The public indexer on Lasna uses HTTP gap fill when WSS is unavailable, so callbackRequest stages can be indexed after the destination releases; on-chain timestamps above are authoritative.
