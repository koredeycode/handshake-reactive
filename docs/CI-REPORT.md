# CI / Vercel status

**Current status: green.** GitHub Actions runs contracts, API and UI checks on every push and PR; Vercel builds the UI from `main` using the pinned build commands in [`vercel.json`](../vercel.json). The canonical production URL is **https://handshake-reactive.vercel.app** and it serves the current build. The public API is **https://handshake-reactive-api.fly.dev** (`/live` reports `ok: true`).

Verified 2026-11-30 against the live production URL:

| Page | Desktop | 390 px mobile |
|---|---|---|
| `/` | 200, no page errors | 200, no page errors |
| `/new` | 200 | 200 |
| `/faucet` | 200 | 200 |
| `/orders` | 200 | 200 |
| `/verify` | 200 | 200 |
| `/my-orders` | 200 | 200 |

The UI calls the hosted API directly (`/tokens`, `/orders`, `/stream` were observed on page load), not only public RPC fallbacks. GitHub Actions workflows: [`.github/workflows/ci.yml`](../.github/workflows/ci.yml) and [`deploy-api.yml`](../.github/workflows/deploy-api.yml). Vercel preview deployments are produced for every PR.

## History (resolved)

On 2026-11-26, ten Vercel Git builds failed with `vite: command not found` because the project's root directory was `.` while `vite` lives in `ui/package.json`. The fix is pinned in `vercel.json`:

```json
{
  "framework": "vite",
  "installCommand": "npm ci --prefix ui",
  "buildCommand": "npm run build --prefix ui",
  "outputDirectory": "ui/dist",
  "rewrites": [{ "source": "/(.*)", "destination": "/index.html" }]
}
```

The old failure log and alias inventory were removed from the docs; they no longer describe the live system. [VERCEL.md](VERCEL.md) retains the deploy/alias procedure for operators.
