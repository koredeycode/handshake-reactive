# Handshake

**Cross-chain OTC settlement: both legs release within 2s of the second lock, decided by one reactive tx on Lasna.**

🔗 [Live app](https://handshake-reactive.vercel.app) · [Demo video](https://youtu.be/880S50HvJfg) · [Deployment, addresses & proofs](docs/DEPLOYMENT.md) · [DoraHacks BUIDL](https://dorahacks.io/build/53170) · [Submission text](docs/SUBMISSION.md)

[![ci](https://github.com/koredeycode/handshake-reactive/actions/workflows/ci.yml/badge.svg)](https://github.com/koredeycode/handshake-reactive/actions/workflows/ci.yml)

## The number

Measured on-chain from the **second** lock (the first leg's age is irrelevant to the arbiter). Block timestamps have 1-second resolution.

| Hop | Chain | Delta from second lock |
|---|---|---:|
| Second lock observed | payment/asset chain | 0 s |
| `react()` requests both callbacks | Reactive Lasna | **0 s** |
| First release | origin chain A | **+1 s** |
| Second release | origin chain B | **+2 s** |

Full receipts and the 1-second caveat: [docs/LATENCY.md](docs/LATENCY.md).

The table above is **live testnet** (one full settlement loop with on-chain receipts, n=1; see [docs/DEPLOYMENT.md](docs/DEPLOYMENT.md)). The distribution below is **local fork, n=24, wall-clock (includes RPC/indexer delay) — not live testnet**: second lock → `react()` p50 **150 ms** / p95 **431 ms** / worst **759 ms**; second lock → second release p50 **344 ms** / p95 **1,695 ms** / worst **1,722 ms**. No live p50/p95 distribution is claimed, because only one live settlement bundle has published receipts. The live RC's idle cron cost is **~6.7 lREACT/day** under Cron100; the retired `live-2026-11-27` deployment (legacy 10-second heartbeat) burned ~67 lREACT/day. Cost methodology, the local-fork figures and refund-path numbers: [docs/LATENCY.md](docs/LATENCY.md).

## Why Reactive / Omni is necessary

A legacy Reactive network with ~7 s blocks would add **7–14 s** to the arbiter hop alone. On Lasna's ~1 s finality the decision lands in the same second as the second lock. For an OTC/RFQ market maker that window is live inventory and price risk on both legs; collapsing it makes a reactive contract the settlement layer itself, not an alert on top of a slow bridge.

## What is guaranteed, and what is not

**Guaranteed by the contracts**

- No funds move until both valid legs are observed: escrows hold each leg until a callback from the pinned proxy with the injected reactive sender.
- Both releases are requested in **one** `react()` transaction with **one** nonce. A `termsHash`, token, amount, deadline or party mismatch marks the order invalid and refunds the locked legs.
- Once settlement is requested it can never become a refund. `_requestSettle` returns when `refundRequested`; the cron sweep never turns a settling order into a refund. Only a race loser or a late/invalid lock is refunded.
- The nonce must strictly increase and terminal `RELEASED` / `REFUNDED` states are final; repeated callbacks are no-ops. A late lock after a refund decision refunds that depositor immediately.
- The RC owner cannot change a venue while an order is in flight (`VenueInUse`), and `rescueToken` cannot touch locked balances.

**Not atomic**

- The two releases are separate transactions on two chains. If a callback is dropped, permissionless `retry()` or the bounded cron sweep (at most 8 orders per tick, 30 s cooldown) finishes the open leg. A single terminal event closes only its own leg.
- Correctness depends on the RC staying funded: `SYSTEM.debt(rc) == 0`. When debt is positive, Reactive pauses delivery until a top-up.

**Trust model**

One neutral arbiter on Lasna, no off-chain keeper and no shared preimage. The owner can register venues and rescue only unlocked reserves; it cannot redirect a live order or take escrowed funds. See [docs/DEPLOYMENT.md](docs/DEPLOYMENT.md) for the live addresses and [docs/PLATFORM.md](docs/PLATFORM.md) for the public read API.

## Architecture

One reactive contract on Lasna serves **all 24 directed routes** across Base Sepolia, Unichain Sepolia and Ethereum Sepolia — not one contract per market. It registers a venue per chain; six token-agnostic escrows hold the legs. The UI reads the chain catalog from `ui/public/markets.json` and escrow addresses from the RC's on-chain venue registry. The trade ticket's arrow flips direction, a blank seller creates an open order, and the order book aggregates routes. The sequence below is a named-seller flow; contract-level design notes are in [docs/DESIGN.md](docs/DESIGN.md).

### Components and event flow

```mermaid
flowchart LR
    Buyer -->|"createOrder / lock tUSD"| RC
    Seller -->|"lock tASSET"| AE

    subgraph LASNA["Reactive Lasna (5318007)"]
        RC["HandshakeReactive<br/>order state machine + arbiter"]
        SUB["setVenue() per chain: 19 subscriptions<br/>6 topics x 3 chains + one cron heartbeat"]
        RC --- SUB
    end

    subgraph BASE["Base Sepolia (84532)"]
        PB["callback proxy"]
        PE["PaymentEscrow"]
        TUSD["tUSD (TestUSD)"]
    end

    subgraph UNI["Unichain Sepolia (1301)"]
        PU["callback proxy"]
        AE["AssetEscrow"]
        TASSET["tASSET (TestAsset)"]
    end

    PE -->|"PaymentLocked / PaymentReleased / PaymentRefunded logs"| SUB
    AE -->|"AssetLocked / AssetReleased / AssetRefunded logs"| SUB
    SUB -->|"react() delivered by system contract"| RC

    RC -->|"two CallbackRequests in one react() tx"| PB
    RC -->|"two CallbackRequests in one react() tx"| PU
    PB -->|"release(rc, orderId, seller, amount, nonce)"| PE
    PU -->|"release(rc, orderId, seller, buyer, amount, nonce)"| AE

    PE -->|"tUSD to seller"| Seller
    AE -->|"tASSET to buyer"| Buyer
    TUSD --- PE
    TASSET --- AE
```

The third registered chain (Ethereum Sepolia, `11155111`) follows the same shape with its own payment/asset escrow pair and callback proxy; it is omitted from the diagram for clarity. The live deployment uses `Cron100` as the heartbeat (built from `bbc1540e`); the legacy 10-second heartbeat belonged only to the retired `live-2026-11-27` deployment.

### Sequence — named-seller settlement

```mermaid
sequenceDiagram
    autonumber
    actor B as Buyer
    participant RC as HandshakeReactive (Lasna)
    participant SYS as Reactive system + callback proxies
    participant PE as PaymentEscrow (Base Sepolia)
    participant AE as AssetEscrow (Unichain Sepolia)
    actor S as Seller

    B->>RC: createOrder(orderId, seller, tokens, amounts, duration)
    RC->>RC: store buyer, seller, terms and deadline, emit CREATED
    Note over RC: termsHash(orderId) is the canonical hash both legs must carry

    B->>PE: approve + lock(orderId, tUSD, amount, seller, termsHash, deadline)
    PE->>PE: escrow tUSD, emit PaymentLocked(orderId, buyer, seller, token, amount, termsHash, deadline)
    SYS->>RC: react(PaymentLocked log) - validate opcode, escrow and terms
    RC->>RC: paymentSeen = true, emit PAYMENT_SEEN

    S->>AE: approve + lock(orderId, tASSET, amount, buyer, termsHash, deadline)
    AE->>AE: escrow tASSET, emit AssetLocked(orderId, seller, buyer, token, amount, termsHash, deadline)
    SYS->>RC: react(AssetLocked log) - the react() handling the last leg
    RC->>RC: assetSeen = true, winner = seller

    alt both valid locks observed before deadline
        Note over RC: MONEY SHOT: this one react() tx emits TWO CallbackRequests<br/>with a single incremented nonce (Lasna; see DEPLOYMENT.md for hashes)
        RC->>SYS: requestCallbackV_1_0: PaymentEscrow.release(rc, orderId, seller, paymentAmount, nonce)
        RC->>SYS: requestCallbackV_1_0: AssetEscrow.release(rc, orderId, seller, buyer, assetAmount, nonce)
        SYS->>PE: chain callback proxy calls release(), injected rc arg = address(0)
        PE->>S: transfer tUSD, emit PaymentReleased(orderId, seller, amount, nonce)
        SYS->>AE: chain callback proxy calls release(), injected rc arg = address(0)
        AE->>B: transfer tASSET, emit AssetReleased(orderId, buyer, amount, nonce)
    else deadline passes before both legs are seen
        SYS->>RC: react(cron heartbeat log) from legacy system 0x0000000000000000000000000000000000fffFfF
        RC->>RC: _sweep() - at most 8 orders per tick, 30s cooldown
        RC->>SYS: requestCallbackV_1_0: refund() for each seen, unclosed leg
        SYS->>PE: proxy calls refund(rc, orderId, nonce)
        PE->>B: return tUSD, emit PaymentRefunded(orderId, buyer, amount, nonce)
        SYS->>AE: proxy calls refund(rc, orderId, seller, nonce)
        AE->>S: return tASSET, emit AssetRefunded(orderId, seller, amount, nonce)
    end

    PE-->>SYS: terminal log via subscription
    SYS->>RC: react(PaymentReleased or PaymentRefunded log)
    RC->>RC: paymentClosed = true
    AE-->>SYS: terminal log via subscription
    SYS->>RC: react(AssetReleased or AssetRefunded log)
    RC->>RC: assetClosed = true, isClosed(orderId) is now true
```

Both callbacks are requested by the same `react()` transaction once both legs are recorded as seen; the first leg's `react()` only sets its own flag. A single nonce is shared by the release batch, and escrows accept a callback only when `nonce > leg.nonce`. Each terminal event is observed back on Lasna and closes only its own leg, so a dropped or late callback can be finished by `retry()` or the bounded cron sweep rather than silently closing the order.

## Screenshots

![Order book](docs/screenshots/local-e2e/01-home-desktop.png)
![Settled order trail](docs/screenshots/local-e2e/03-settled-order-detail.png)
![My orders, paginated](docs/screenshots/local-e2e/13-my-orders-paginated.png)
![Expired order trail](docs/screenshots/local-e2e/14-expired-order-trail.png)

The older 67-file screenshot archive is kept locally but no longer tracked; see [docs/SCREENSHOTS.md](docs/SCREENSHOTS.md) for the earlier gallery.

## Judge quickstart

```bash
forge install && forge test
```

Then, in under two minutes:

1. Open [the live app](https://handshake-reactive.vercel.app) → **Faucet**; mint local testnet `tUSD` / `tASSET` to the connected wallet (no real funds).
2. Go to **New trade**, pick a direction (e.g. Base Sepolia → Unichain Sepolia), leave the seller blank for an open order or enter one, set amounts, and submit.
3. Follow **Order detail** to watch both legs lock, the single Lasna decision, and both releases; use **Track an order** to verify the same trail without a wallet.

## Known limitations and next steps

These are deliberate scope decisions, not hidden failures:

- **No Reactive-independent escape hatch yet.** Today only the reactive contract can refund a locked leg (`refund` is `onlyServiceProvider` + `onlyCallbackSender`). If the RC ran out of lREACT or Reactive stopped delivering, a depositor would have no on-chain exit. Planned remedy: `emergencyRefund(orderId)` on each escrow, callable only by the depositor after `deadline + EMERGENCY_DELAY` (e.g. 7 days), refused once the leg is no longer `LOCKED`, and emitted as a distinct terminal refund event. Require `settleRequested == false` so a still-in-flight counter-leg release cannot be refunded out from under a settled trade; the 7-day delay is far beyond any honest settlement window. This needs new escrow code, tests for both the never-decided and already-settled cases, and a redeploy — it is **not** part of the live deployment.
- **Settlement is eventual, not single-transaction atomic.** The two releases land in separate transactions; `retry()` and the bounded cron sweep finish a dropped leg. This is documented in the guarantees section above.
- **Live contracts are built from `bbc1540e`.** The live deployment is the Cron100 cutover (2026-12-01), not the retired `live-2026-11-27` tag; see [docs/DEPLOYMENT.md](docs/DEPLOYMENT.md) and [docs/SOURCIFY.md](docs/SOURCIFY.md).
- **Testnet demo tokens.** `TestUSD` / `TestAsset` are publicly mintable. A real testnet stablecoin route (Circle USDC on Base/Unichain Sepolia) is the next deployment step.
- **Nowhere is a private key or `.env` committed.** The faucet uses testnet-only public mint functions.

Proven settlement loops, refund loop and every transaction hash are in [docs/DEPLOYMENT.md](docs/DEPLOYMENT.md). Tooling and preflight checks are in [docs/TOOLING.md](docs/TOOLING.md); the operator/API index is [docs/README.md](docs/README.md).
