# Design notes — contract level

Judge-facing overview: [README.md](../README.md). Live addresses and proofs: [DEPLOYMENT.md](DEPLOYMENT.md).

## Subscriptions

`setVenue(chainId, paymentEscrow, assetEscrow)` registers a venue **per chain**. Six escrow event topics × three chains + one `Cron100` heartbeat from the legacy system contract `0x0000000000000000000000000000000000fffFfF` = **19 subscriptions** on the live deployment. `react()` is `onlySystem` and filters both the cron source address and its exact topic0. `VenueInUse()` blocks venue rotation while orders are in flight. The live contracts are built from `bbc1540e` and use `Cron100`; the legacy 10-second heartbeat belonged only to the retired `live-2026-11-27` deployment.

## Nonce and callback authentication

One `uint64` nonce per order is bumped for every callback batch. Escrows require `nonce > leg.nonce`, accept callbacks only from the pinned callback proxy plus the injected reactive sender, and treat `RELEASED` / `REFUNDED` as terminal — repeated callbacks are no-ops. Nonces are per-leg floors: a cron or retry request bumps the global nonce without overwriting a leg's floor.

## Per-leg closure and recovery

Closure is tracked per leg: a single terminal event cannot hide a dropped callback on the other leg. `retry(bytes32)` and the bounded cron sweep (at most 8 orders per tick, 30 s cooldown) can finish the open leg. Late `Locked` logs after a refund decision immediately refund that depositor. The settlement-requested state is terminal: cron and retry may re-request releases, never a refund of a settling order.

## Asset callback argument layout

`AssetEscrow` callbacks carry the seller explicitly:

- `release(address,bytes32,address,address,uint256,uint64)`
- `refund(address,bytes32,address,uint64)`

This lets a race loser be refunded without touching the winner's leg. As with all callbacks, the first argument is reserved for the reactive address injected by the proxy — pass `address(0)` when calling through the proxy.

## Terms hash

`termsHash(bytes32)` on the reactive contract returns the canonical hash the UI passes into `lock()`. A token, amount, deadline, venue or party mismatch marks the order invalid and refunds the locked legs. The hash includes venue fields so the same order ID cannot be replayed against a different market.

## Compiler setting

`via_ir` is enabled because the public `orders` mapping getter returns the full 22-field `Order` struct, which exceeds the legacy EVM stack limit.

Build and test with `forge build && forge test`. Deployment, funding, proof and latency tooling are in [TOOLING.md](TOOLING.md).
