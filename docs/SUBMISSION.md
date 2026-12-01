# DoraHacks submission — Handshake

Project name: Handshake
Tagline: Cross-chain OTC settlement: both legs release within 2s of the second lock, decided by one reactive tx on Lasna.
Track: Every Second Counts (Reactive Omni Buildathon)
Repository: https://github.com/koredeycode/handshake-reactive
Live app: https://handshake-reactive.vercel.app
Demo video: recording pending; shot list in docs/DEMO-SCRIPT.md (add playable URL here)
BUIDL page: add the public DoraHacks URL here
Deadline: 2026-12-05 20:00 UTC

## Deployed addresses (main commit bbc1540e, 2026-12-01)

| Contract | Chain | Address |
|---|---|---|
| HandshakeReactive | Reactive Lasna (5318007) | 0xB6E8f776c38A32E9B8A2616CfD046AA4BB43288c |
| PaymentEscrow | Base Sepolia (84532) | 0x60caEfD0027ce7440188109a73C9852145D551E7 |
| AssetEscrow | Base Sepolia (84532) | 0x7D5C695d8f95B71F8f03AbB7Ec8a6c788e10AF0f |
| PaymentEscrow | Unichain Sepolia (1301) | 0x7d85bC6F0D5F36f2D432005B85bEbcfb652Cef07 |
| AssetEscrow | Unichain Sepolia (1301) | 0xD62E88d0c025f37a90469f93fe8a84c8C092fB1f |
| PaymentEscrow | Ethereum Sepolia (11155111) | 0x2dE7e853Ee90B726C042f6f1de1D3893D71621C6 |
| AssetEscrow | Ethereum Sepolia (11155111) | 0xF11F3c9d39cBbd2E12eE3E548B08B9B5BB00DdDC |

Testnet tokens are reused from the prior deployment; full table in docs/DEPLOYMENT.md. Sourcify exact matches are recorded in docs/SOURCIFY.md.

## Settlement loop (Base -> Unichain)

Order 0xf5d1cf7580d9e0408f1bf3896ffc52dad6319a24b761164ff6c706755c88844a

| Hop | Chain | Tx hash |
|---|---|---|
| createOrder | Lasna | 0x47003626df47c32a7071363a38099e567ca68ae017e775eec6fb21e7072d72e3 |
| PaymentLocked | Base Sepolia | 0x2f84dd83c7aacb2e99b3d28af1e0c33d5f9cc08dfddafa26a38f774734662e7d |
| AssetLocked | Unichain Sepolia | 0x04ee99098dd577f6e86678c3df62af0048042993453c8428ecfca460395c4fce |
| react() with two CallbackRequests | Lasna | 0xc96aff0ec08359a8bf53087af0560516631504f01b43288b7be03b0bb3552154 |
| PaymentReleased | Base Sepolia | 0xfd34d671ebfdb9c8d689ea8e53ca4b7d0532c0f588f6875dbcaa9866ff21eee5 |
| AssetReleased | Unichain Sepolia | 0x3eed37903d31280d3b1e9f34d0e3d088de17bf84f8a974a306155e20dc2d2d96 |

## Refund loop (payment-only timeout)

Order 0xbb35c0000b65456d0fd04ee66953c0cde9d4b9e56caf5b32ab3fcff2bacc82e0

| Hop | Chain | Tx hash |
|---|---|---|
| createOrder | Lasna | 0x8219cf3cfa03a398e76d3c18117ccd1ea1fa01e209cf6ebf8d69ae17837ecefe |
| PaymentLocked | Base Sepolia | 0x3f5e2da7351ca1a67fd002a48aa58ef70532cc63dbea3b9d4699ffeca85c17aa |
| Cron100 refund decision | Lasna | 0xc231f2261c961fcb32748d06aa2ff94db06bbe35143786625657f9b213ca1e9e |
| PaymentRefunded | Base Sepolia | 0x5d34bcd2a8ba0de78803126908e67b848d3a3f6ec30a67d854bf48f43e6c9d0c |

## Latency

| Hop | Delta from second lock |
|---|---:|
| react() requests both callbacks | 0 s |
| First release | +1 s |
| Second release | +2 s |

Timeout refund measured at 56 s from deadline to refund callback under Cron100. Details and caveats in docs/LATENCY.md.

## Description

Handshake is a cross-chain OTC/RFQ settlement system built around a single reactive contract on Reactive Lasna. One contract registers a venue per chain for Base Sepolia, Unichain Sepolia and Ethereum Sepolia, giving six token-agnostic escrows and 24 directed routes. A buyer and seller lock their legs on their own chains; when the second valid log arrives, one react() transaction verifies the terms and requests both release callbacks with a single nonce. No keeper, shared preimage or off-chain escrow is in the settlement path. Measured from the second lock, the decision lands in the same second and both releases follow within one and two seconds. If a leg never arrives, the Cron100 sweep refunds the depositor automatically; the measured refund path was 56 seconds. The contracts enforce the central delivery-versus-payment invariant: a settlement can never turn into a refund, and no funds move before both legs are seen. The public UI, REST/SSE indexer and no-wallet Verify page let anyone check every hop. Settlement is eventual, not single-transaction atomic; retry() finishes a dropped callback. Live contracts are Sourcify-verified exact matches.

Built during the event: repository history starts 2026-11-26; protocol, backend, frontend, local simulation and proof work landed by 2026-12-01.

## Judge runbook

git clone https://github.com/koredeycode/handshake-reactive.git && cd handshake-reactive
forge install && forge test
npm ci --prefix ui && npm run build --prefix ui

Then open the live app, use the faucet, create a trade and follow the order detail trail. No wallet funds or private keys are needed.
