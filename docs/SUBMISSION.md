# DoraHacks submission — Handshake

**Project name:** Handshake
**Tagline:** Cross-chain OTC settlement: both legs release within 2s of the second lock, decided by one reactive tx on Lasna.
**Track:** Every Second Counts (Reactive Omni Buildathon)
**Repository:** https://github.com/koredeycode/handshake-reactive
**Live app:** https://handshake-reactive.vercel.app
**Demo video:** recording pending — shot list in [docs/DEMO-SCRIPT.md](docs/DEMO-SCRIPT.md)
**BUIDL page:** paste the public DoraHacks URL here after submission
**Deadline:** 2026-12-05 20:00 UTC

## Deployed addresses

Source: [docs/DEPLOYMENT.md](docs/DEPLOYMENT.md). Live contracts are built from tag `live-2026-11-27` (commit `1bb050e`); `main` has post-deployment hardening that is not yet live.

| Contract | Chain | Address |
|---|---|---|
| HandshakeReactive | Reactive Lasna (5318007) | `0x037cef4c80c7424b2c7fb45770990b5763f67474` |
| PaymentEscrow | Base Sepolia (84532) | `0xebe1bd1c403158aa6a8375b7a63a87b47e8d08d0` |
| AssetEscrow | Base Sepolia (84532) | `0xA1493823ede37E1cE4e3c0B862FC3389e98Bf85b` |
| PaymentEscrow | Unichain Sepolia (1301) | `0xa2ea651bd30Eb9212E5BCd272d3a9a877D6dFa38` |
| AssetEscrow | Unichain Sepolia (1301) | `0x037CeF4c80C7424b2c7Fb45770990b5763f67474` |
| PaymentEscrow | Ethereum Sepolia (11155111) | `0x5Ee944ddc392a9729d52702AB4c2e327848533a1` |
| AssetEscrow | Ethereum Sepolia (11155111) | `0xbC2037B06278633968D869253F6F512562F86306` |

Testnet demo tokens: Base tUSD `0x6d1Da6e00066f4b3A16Fec64010478165BAb34E6` / tASSET `0x5802587852C915ce1DBeA8064cfc1eF90C14578c`; Unichain tASSET `0x5802587852C915ce1DBeA8064cfc1eF90C14578c` / tUSD `0x6d1Da6e00066f4b3A16Fec64010478165BAb34E6`; Sepolia tUSD `0xD894D5bAade0C06137D45C616Cb9D2e6cbFa5fD4` / tASSET `0x9ffd2f7795fa3c029548c9faeac8da5cdb79047d`.

## One settlement loop — Base → Unichain, payment-first

Order: `0xe895d8784acbe92e236f59ef1580a3709afefe5581032eddd6529f5449ac3327` (full hashes in [DEPLOYMENT.md](docs/DEPLOYMENT.md)).

| Hop | Chain | Tx hash |
|---|---|---|
| createOrder | Reactive Lasna | `0x1b30171f772f0ef02cff21bd6c11b0783be83250e9e72e9d8264c3aa0bbbd7c2` |
| PaymentLocked | Base Sepolia | `0x79d6acedf5577b6dc16bb45730124d6efde36d186b4d9c41e08614c9c3384713` |
| AssetLocked | Unichain Sepolia | `0x8cd3eeb3bac806d5f448987b9873e549a65d691b7a28eca764dde4401a5b157f` |
| react() with two CallbackRequests | Reactive Lasna | `0xb51d98b27406d644313d69c951f42c7fb2855cd915650ac8005dbd6f963da105` |
| PaymentReleased | Base Sepolia | `0xa7ceb4de113f73466c1f711884ab768c9214a07bf200659952b26082baf75113` |
| AssetReleased | Unichain Sepolia | `0x2a92c04431a74eda49849dbee7bc5db72839f86790dbc3d4d51c58644f41def7` |

## One refund loop — timeout, payment-only

Order: `0x4444444444444444444444444444444444444444444444444444444444444444`. All three hashes were re-verified on-chain from their receipts on 2026-11-30.

| Hop | Chain | Tx hash |
|---|---|---|
| PaymentLocked | Base Sepolia | `0x01a526e4a05814a828d3c88d5d55b26fa1a0d5d74a6afc3dfb85065699c1bd67` |
| Cron-driven refund decision (CallbackRequest + OrderStateChanged) | Reactive Lasna | `0x6e373ced02f971e4ca522761a5538eed37765a77f8aeb75888e5126eb2077dca` |
| PaymentRefunded | Base Sepolia | `0x68d6a8abb1419addd8c6ef59bda98eeb7c174c7c14ab674b68811a1d9e90033c` |

## Latency

| Hop | Delta from second lock |
|---|---:|
| Second lock observed | 0 s |
| react() requests both callbacks | 0 s |
| First release | +1 s |
| Second release | +2 s |

On-chain block timestamps have 1-second resolution. Distribution across 24 local-matrix loops: second lock → react p50 150 ms / p95 431 ms / worst 759 ms; → second release p50 344 ms / p95 1,695 ms / worst 1,722 ms. Full methodology and cost numbers: [docs/LATENCY.md](docs/LATENCY.md).

## Description (~190 words)

Handshake is a cross-chain OTC/RFQ settlement system built around a single reactive contract on Reactive Lasna. One contract registers a venue for each of Base Sepolia, Unichain Sepolia and Ethereum Sepolia, giving six token-agnostic escrows and 24 directed routes. A buyer and seller lock their legs on their own chains; when the second valid Locked log arrives, one react() transaction verifies the terms and requests both release callbacks with a single nonce. No keeper, shared preimage or off-chain escrow is in the settlement path. Measured from the second lock: the decision lands in the same second, the first release one second later and the second two seconds later. If a leg never arrives, a bounded cron sweep refunds the depositor instead. The contracts enforce the central delivery-versus-payment invariant — a settlement can never turn into a refund, and no funds move before both legs are seen. The public UI, REST/SSE indexer and no-wallet Verify page let anyone check every hop. The system is eventually atomic, not single-transaction atomic: retry() finishes a dropped callback. Live contracts are Sourcify-verified and traced to tag live-2026-11-27.

Built entirely during the event: repository history starts 2026-11-26 and all protocol, backend, frontend and proof work landed by 2026-11-29.

## Judge runbook (3 commands)

```bash
git clone https://github.com/koredeycode/handshake-reactive.git && cd handshake-reactive
forge install && forge test
npm ci --prefix ui && npm run build --prefix ui
```

Then open the live app, mint faucet tokens, create a trade, and follow the order detail trail. No wallet funds or private keys are needed.
