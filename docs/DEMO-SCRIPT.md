# Demo video — shot list

Target: 3 minutes, narrated, 1080p. **No transactions during the take** — all loops below are already proven; open captured order and explorer URLs instead. Run `npm run preflight` first ([TOOLING.md](TOOLING.md), "Preflight").

Public links used on screen: [live app](https://handshake-reactive.vercel.app), [deployment & proof](DEPLOYMENT.md), [latency](LATENCY.md).

| Time | Screen / action | Narration (short form) | On-screen evidence |
|---|---|---|---|
| 0:00–0:20 | Home / order board, no wallet connected | "OTC/RFQ across chains normally needs trust or a slow bridge. Handshake uses one reactive contract as a neutral arbiter." | Live order board; 3 chain chips; 24 routes |
| 0:20–0:50 | Create an order in the UI (Base Sepolia → Unichain Sepolia); show both locks on the order detail page | "Create the order, lock payment on Base, lock asset on Unichain. The second lock is the starting gun." | Order `0xe895…c3327`; `PaymentLocked` `0x79d6aced…3384713`; `AssetLocked` `0x8cd3eeb3…a5b157f` |
| 0:50–1:30 | **Money shot:** Lasna `react()` receipt in Reactscan, scroll to show **two `CallbackRequest` logs**, then both releases in the explorers | "One Lasna transaction requests both callbacks with one nonce; the two release transactions land a second or two apart." | `react()` `0xb51d98b2…63da105`; `PaymentReleased` `0xa7ceb4de…af75113`; `AssetReleased` `0x2a92c044…f41def7` |
| 1:30–2:00 | A timed-out order: deadline passes, cron sweep refunds the locked leg with no manual call | "If only one leg arrives, the cron sweep refunds the depositor. Nobody is stranded." | Refund path and `retry()` as documented in [DEPLOYMENT.md](DEPLOYMENT.md) and [LATENCY.md](LATENCY.md) |
| 2:00–2:30 | Order book with open orders and the 24-route coverage; show the reverse direction | "Open orders let any seller compete; later sellers are refunded. All six chain pairs work in both directions." | Open-order filter; `docs/MARKETS.md` route table |
| 2:30–3:00 | Closing slide | "Second lock to decision: 0 s. First release: +1 s. Second: +2 s. Verify it yourself — no wallet needed." | Latency table + links to app, repo and BUIDL page |

## Recording checklist

1. `npm run preflight` — debt zero, reserves funded, 19 subscriptions active.
2. Use captured order URLs; the public Verify page accepts full 32-byte order IDs only.
3. Export 1080p, add subtitles if possible, upload to YouTube unlisted or Loom, and replace the `docs/DEMO-SCRIPT.md` link in the README with the playable URL.
