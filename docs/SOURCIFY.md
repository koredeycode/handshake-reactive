# Sourcify verification — Cron100 deployment (2026-12-01)

The verified source is main commit bbc1540e (the Cron100 live cutover), not the retired tag live-2026-11-27. All 7 newly deployed contracts are exact matches (creation and runtime); the six reused test tokens remain verified at their existing addresses.

Only the source at `bbc1540e` is verified on-chain. Later comment-only cleanups on `main` do not change the deployed bytecode or these exact matches, and imply no redeploy.

Submitted with forge 1.10.0 (kept at personal/forge110/forge, gitignored), solc 0.8.30 / via_ir / optimizer 200 / EVM prague from foundry.toml, using --verifier sourcify --skip-is-verified-check. Escrow constructor args were ABI-encoded as (callbackProxy, reactiveSender).

Lookup: https://sourcify.dev/server/v2/contract/<chainId>/<address>

| Contract | Chain (ID) | Address | Match ID | Result |
|---|---|---|---|---|
| HandshakeReactive | Reactive Lasna (5318007) | 0xB6E8f776c38A32E9B8A2616CfD046AA4BB43288c | 60373368 | exact (creation + runtime) |
| PaymentEscrow | Base Sepolia (84532) | 0x60caEfD0027ce7440188109a73C9852145D551E7 | 60373355 | exact (creation + runtime) |
| AssetEscrow | Base Sepolia (84532) | 0x7D5C695d8f95B71F8f03AbB7Ec8a6c788e10AF0f | 60373371 | exact (creation + runtime) |
| PaymentEscrow | Unichain Sepolia (1301) | 0x7d85bC6F0D5F36f2D432005B85bEbcfb652Cef07 | 60373369 | exact (creation + runtime) |
| AssetEscrow | Unichain Sepolia (1301) | 0xD62E88d0c025f37a90469f93fe8a84c8C092fB1f | 60373370 | exact (creation + runtime) |
| PaymentEscrow | Ethereum Sepolia (11155111) | 0x2dE7e853Ee90B726C042f6f1de1D3893D71621C6 | 60373372 | exact (creation + runtime) |
| AssetEscrow | Ethereum Sepolia (11155111) | 0xF11F3c9d39cBbd2E12eE3E548B08B9B5BB00DdDC | 60373374 | exact (creation + runtime) |

## Constructor arguments (escrows)

- Base proxy 0x476F44b11F5C942c58f4c8E3d0300E5710743585
- Unichain proxy 0x775c9B990ADe401060B78D0e98684eEf8d2466C1
- Sepolia proxy 0xAa14d9Cd0f788Ca23d11805986C1d8bd035D23b4
- Reactive sender for all six: 0xB6E8f776c38A32E9B8A2616CfD046AA4BB43288c

The old live-2026-11-27 match IDs and proof hashes are retired and must not be reused in submission docs.
