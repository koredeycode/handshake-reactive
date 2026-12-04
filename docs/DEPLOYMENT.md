# Handshake — live Cron100 deployment (2026-12-01)

Built from main commit bbc1540e (the Cron100 cutover). The retired deployment was tagged live-2026-11-27; its proof hashes are discarded and must not be reused. The legacy `Cron10` heartbeat belongs only to that retired tag — the live deployment uses `Cron100`. No mainnet addresses appear here.

One reactive contract on Reactive Lasna serves all 24 directed routes across Base Sepolia, Unichain Sepolia and Ethereum Sepolia. Six token-agnostic escrows hold the legs; the six test tokens are reused from the earlier deployment.

## Addresses

| Contract | Chain | Address |
|---|---|---|
| HandshakeReactive | Reactive Lasna (5318007) | 0xB6E8f776c38A32E9B8A2616CfD046AA4BB43288c |
| TestUSD (tUSD, 6 dp) | Base Sepolia (84532) | 0x6d1Da6e00066f4b3A16Fec64010478165BAb34E6 |
| TestAsset (tASSET, 18 dp) | Base Sepolia (84532) | 0x5802587852C915ce1DBeA8064cfc1eF90C14578c |
| PaymentEscrow | Base Sepolia (84532) | 0x60caEfD0027ce7440188109a73C9852145D551E7 |
| AssetEscrow | Base Sepolia (84532) | 0x7D5C695d8f95B71F8f03AbB7Ec8a6c788e10AF0f |
| TestUSD (tUSD, 6 dp) | Unichain Sepolia (1301) | 0x5802587852C915ce1DBeA8064cfc1eF90C14578c |
| TestAsset (tASSET, 18 dp) | Unichain Sepolia (1301) | 0x6d1Da6e00066f4b3A16Fec64010478165BAb34E6 |
| PaymentEscrow | Unichain Sepolia (1301) | 0x7d85bC6F0D5F36f2D432005B85bEbcfb652Cef07 |
| AssetEscrow | Unichain Sepolia (1301) | 0xD62E88d0c025f37a90469f93fe8a84c8C092fB1f |
| TestUSD (tUSD, 6 dp) | Ethereum Sepolia (11155111) | 0xD894D5bAade0C06137D45C616Cb9D2e6cbFa5fD4 |
| TestAsset (tASSET, 18 dp) | Ethereum Sepolia (11155111) | 0x9ffd2f7795fa3c029548c9faeac8da5cdb79047d |
| PaymentEscrow | Ethereum Sepolia (11155111) | 0x2dE7e853Ee90B726C042f6f1de1D3893D71621C6 |
| AssetEscrow | Ethereum Sepolia (11155111) | 0xF11F3c9d39cBbd2E12eE3E548B08B9B5BB00DdDC |

Callback proxies: Base 0x476F44b11F5C942c58f4c8E3d0300E5710743585, Unichain 0x775c9B990ADe401060B78D0e98684eEf8d2466C1, Sepolia 0xAa14d9Cd0f788Ca23d11805986C1d8bd035D23b4.

On-chain checks: subscriptionCount = 19 (18 event + Cron100), three venues registered, Cron100 subscribed on legacy system contract and no Cron10 subscription, all six escrows debt 0 with reserves > 0, RC reserves about 200 lREACT with debt 0 and native rescue floor above 1 lREACT.

Setup transactions: RC deploy 0x4ced903e9912c7d8862723b7da6541e0b60f3b36d32225120d1915ad36f85c0b; venue registration txs 0x4373fcb341346737af12c9049ece667b69d6695ca442930a13946b941464f3a7 (Base + Cron100), 0x395dfa2806034bf0b107edfade952719e6d7b552890be80035b0a48ca989225b (Unichain), 0x4a936e61bdcd558025e372c5f3e7a0923935877f7a383a9a05eb67d9686fcb81 (Sepolia).

## Test USDC — Circle faucet (catalog-only, 2026-12-03)

The three deployed test tokens per chain are ours and mintable from the app's Faucet page. Circle's testnet USDC is also listed in the curated catalog (verified, 6 decimals) so it appears automatically in the trade ticket and balance views. It is **not** mintable by Handshake: claim it from the public [Circle testnet faucet](https://faucet.circle.com/) (20 USDC per address, per network, every 2 hours; no account required). Addresses are from [Circle's published contract list](https://developers.circle.com/stablecoins/usdc-contract-addresses) and were verified on-chain (`symbol() == "USDC"`, `decimals() == 6`).

| Chain | Circle testnet USDC |
|---|---|
| Base Sepolia (84532) | `0x036CbD53842c5426634e7929541eC2318f3dCF7e` |
| Unichain Sepolia (1301) | `0x31d0220469e10c4E71834a79b1f276d740d3768F` |
| Ethereum Sepolia (11155111) | `0x1c7D4B196Cb0C7B01d743Fbc6116a902379C7238` |

The catalog is the canonical token list in `ui/src/lib/tokens.json` (mirrored to `ui/public/tokens.json`) and `api/src/contracts.ts`. Note the two reused addresses: `0x6d1Da6e0…34E6` is tUSD on Base but tASSET on Unichain, and `0x58025878…c78c` is tASSET on Base but tUSD on Unichain. USDC is catalog-only, so it is deliberately excluded from the indexer log filter (the public faucet emits high-volume Transfer logs); balances are served by `/wallet/:address/balances`.

## Proof bundle — settlement (Base -> Unichain, 5/5)

5/5 = all five settlement hops after `createOrder` confirmed with receipts. This is one settlement loop (n=1), not five loops.

Order 0xf5d1cf7580d9e0408f1bf3896ffc52dad6319a24b761164ff6c706755c88844a, terms hash 0x037bd8ea184db092e70aee9f4a9123d7307557368c8676eb63ae17a8f19e4a8a, 2 tUSD -> 0.02 tASSET.

| Hop | Chain | Tx hash |
|---|---|---|
| createOrder | Lasna | 0x47003626df47c32a7071363a38099e567ca68ae017e775eec6fb21e7072d72e3 |
| PaymentLocked | Base Sepolia | 0x2f84dd83c7aacb2e99b3d28af1e0c33d5f9cc08dfddafa26a38f774734662e7d |
| AssetLocked | Unichain Sepolia | 0x04ee99098dd577f6e86678c3df62af0048042993453c8428ecfca460395c4fce |
| react() with two CallbackRequests | Lasna | 0xc96aff0ec08359a8bf53087af0560516631504f01b43288b7be03b0bb3552154 |
| PaymentReleased | Base Sepolia | 0xfd34d671ebfdb9c8d689ea8e53ca4b7d0532c0f588f6875dbcaa9866ff21eee5 |
| AssetReleased | Unichain Sepolia | 0x3eed37903d31280d3b1e9f34d0e3d088de17bf84f8a974a306155e20dc2d2d96 |

## Proof bundle — timeout refund (payment-only)

Order 0xbb35c0000b65456d0fd04ee66953c0cde9d4b9e56caf5b32ab3fcff2bacc82e0, terms hash 0xab117e5e47dc9bfa441d5399cd409ffdaa5186e4600bfa4edc30d7f8031701f6, 1 tUSD locked on Base, no asset lock, refunded by the Cron100 sweep with no manual call.

| Hop | Chain | Tx hash |
|---|---|---|
| createOrder | Lasna | 0x8219cf3cfa03a398e76d3c18117ccd1ea1fa01e209cf6ebf8d69ae17837ecefe |
| PAYMENT_SEEN | Lasna | 0x1c52a8735c71b07fa0cd5e824e98ba7debe914aea12fef58163906bb0d7696ed |
| PaymentLocked | Base Sepolia | 0x3f5e2da7351ca1a67fd002a48aa58ef70532cc63dbea3b9d4699ffeca85c17aa |
| Cron100 refund decision + CallbackRequest | Lasna | 0xc231f2261c961fcb32748d06aa2ff94db06bbe35143786625657f9b213ca1e9e |
| PaymentRefunded | Base Sepolia | 0x5d34bcd2a8ba0de78803126908e67b848d3a3f6ec30a67d854bf48f43e6c9d0c |

Reproduce with scripts/proof.sh and scripts/proof-range.py. Old hashes are not carried forward. See docs/LATENCY.md for measured timings and docs/SOURCIFY.md for verification.
