/**
 * Public entry point for the cached-order SSE fold. The implementation lives
 * in `orderFoldCore`, which has no React/Vite imports so it can be exercised
 * directly by `node:test` (see `ui/tests/orderFold.test.ts`).
 */
export { deriveApiStatus, notificationFromSse, patchApiOrder } from './orderFoldCore'
