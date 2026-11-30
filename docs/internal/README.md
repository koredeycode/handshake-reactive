# Internal engineering notes

These are investigation logs, not the judge-facing pitch. They are kept for reproducibility and to show how issues were found and closed.

- [`LOCAL-E2E-FINDINGS.md`](LOCAL-E2E-FINDINGS.md) — the four-chain local fork simulation: 6 routes × 4 scenarios × 2 market styles = 48 orders and 541 local transactions. Required tx hashes 204/204 present, statuses and leg states 48/48 consistent, zero protocol violations. Earlier findings F2/F3/F8/F10 were root-caused and fixed on `main` (see F13/F14 in the same file).
- [`AUDIT-REMEDIATION.md`](AUDIT-REMEDIATION.md) — the audit finding → fix → verification record for PR #48, including items that apply to the future Cron100 cutover.

Judge-facing docs are one level up in [`docs/`](../README.md): deployment, latency, design, platform, markets, Sourcify and tooling.
