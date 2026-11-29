#!/usr/bin/env node
/**
 * Local four-chain cross-chain relay / user-flow simulator.
 *
 * Sends REAL transactions to four Anvil chains on 127.0.0.1 ONLY (ports 8545-8548).
 * It never contacts a public testnet RPC. The hard guard below rejects any URL
 * whose scheme/host/port/path is not exactly one of the four local endpoints,
 * and every endpoint's eth_chainId is verified before a single tx is sent.
 *
 * Matrix: all 6 ordered routes over base / unichain / sepolia, each running all
 * four scenarios below in BOTH market styles (open seller / named seller) =
 * 48 orders. Route labels look like `base-to-unichain`; full scenario labels
 * like `base-to-unichain:happy-settlement:named-seller` seed the order IDs and
 * appear in the report.
 *
 * Scenarios (the RC requires the two legs of an order to live on DIFFERENT chains):
 *   happy-settlement   - both Locked logs relayed to react(), both release
 *                        callbacks executed, both terminal events relayed back.
 *   race-loser         - two sellers lock asset; winner settles, late loser
 *                        is refunded.
 *   stalled-expiry     - payment only, deadline passed, permissionless expire(),
 *                        refund callback + terminal.
 *   stalled-unresolved - payment only, deadline passed, NO decision.
 *
 * All 48 orders are created first with the 60s contract-minimum duration. Every
 * lock / Locked-log relay and every happy/race flow completes before ONE Lasna
 * time warp; only then are the stalled-expiry orders expired.
 *
 * Usage:
 *   node scripts/local-e2e/relay.mjs [--env <path>] [--api-url <url>] [--no-api]
 *
 * Default env file: scripts/local-e2e/.local-addresses.env (written by
 * deploy-local.sh). RPC URLs are NEVER inherited from the shell: only the env
 * file (or built-in local defaults) can supply them, and they are validated.
 * Report: scripts/local-e2e/.local-flow-report.json
 */

import { createPublicClient, createWalletClient, defineChain, http, isAddress, getAddress,
  parseAbi, encodeFunctionData, keccak256, stringToHex, toEventSelector,
  parseEther, parseUnits } from 'viem';
import { privateKeyToAccount } from 'viem/accounts';
import { readFileSync, writeFileSync, mkdirSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const SCRIPT_DIR = dirname(fileURLToPath(import.meta.url));
const DEFAULT_ENV_FILE = join(SCRIPT_DIR, '.local-addresses.env');
const REPORT_FILE = join(SCRIPT_DIR, '.local-flow-report.json');

// ---------------------------------------------------------------------------
// Local-only guard. These are the ONLY endpoints this script is allowed to use.
// ---------------------------------------------------------------------------
const CHAIN_SPECS = Object.freeze([
  { key: 'lasna', port: 8545, chainId: 5318007, name: 'Reactive Lasna (local)',
    urlEnv: ['REACTIVE_RPC', 'LASNA_RPC', 'REACTIVE_RPC_URL', 'LASNA_RPC_URL'] },
  { key: 'base', port: 8546, chainId: 84532, name: 'Base Sepolia (local)',
    urlEnv: ['BASE_RPC', 'BASE_RPC_URL'] },
  { key: 'unichain', port: 8547, chainId: 1301, name: 'Unichain Sepolia (local)',
    urlEnv: ['UNICHAIN_RPC', 'UNICHAIN_RPC_URL'] },
  { key: 'sepolia', port: 8548, chainId: 11155111, name: 'Ethereum Sepolia (local)',
    urlEnv: ['SEPOLIA_RPC', 'SEPOLIA_RPC_URL'] },
]);
const ALLOWED_PORTS = new Set(CHAIN_SPECS.map((s) => String(s.port)));
const LOCAL_HOST = '127.0.0.1';
const SYSTEM_CONTRACT = '0x8888888888888888888888888888888888888888'; // Lasna system contract (impersonated)
const CALLBACK_PROXIES = Object.freeze({
  84532: '0x476F44b11F5C942c58f4c8E3d0300E5710743585',
  1301: '0x775c9B990ADe401060B78D0e98684eEf8d2466C1',
  11155111: '0xAa14d9Cd0f788Ca23d11805986C1d8bd035D23b4',
});
const ZERO_ADDRESS = '0x0000000000000000000000000000000000000000';
const LEG_STATE = { NONE: 0, LOCKED: 1, RELEASED: 2, REFUNDED: 3 };
const ORDER_DURATION_SECONDS = 60; // RC MIN_DURATION: all matrix orders share this deadline window
const MATRIX_CHAINS = ['base', 'unichain', 'sepolia'];
const SCENARIO_DEFS = Object.freeze([
  { kind: 'happy', suffix: 'happy-settlement' },
  { kind: 'race', suffix: 'race-loser' },
  { kind: 'expiry', suffix: 'stalled-expiry' },
  { kind: 'unresolved', suffix: 'stalled-unresolved' },
]);
// Market style: `open` = address(0) seller in createOrder(); `named` = the
// fixed local seller account. Both styles run every route x scenario, so the
// full matrix is 6 routes x 4 scenarios x 2 styles = 48 orders.
const SELLER_MODES = Object.freeze([
  { key: 'open', suffix: 'open' },
  { key: 'named', suffix: 'named-seller' },
]);

/** Reject everything that is not exactly http://127.0.0.1:8545-8548/. */
function assertLocalRpcUrl(raw, spec) {
  if (typeof raw !== 'string' || raw.length === 0) {
    throw new Error(`[local-only] missing RPC URL for ${spec.key}`);
  }
  let u;
  try { u = new URL(raw); } catch { throw new Error(`[local-only] invalid RPC URL for ${spec.key}: ${raw}`); }
  const errors = [];
  if (u.protocol !== 'http:') errors.push(`scheme must be http (got ${u.protocol})`);
  if (u.hostname !== LOCAL_HOST) errors.push(`host must be ${LOCAL_HOST} (got ${u.hostname})`);
  if (u.port !== String(spec.port)) errors.push(`port must be ${spec.port} (got ${u.port || 'none'})`);
  if (!ALLOWED_PORTS.has(u.port)) errors.push(`port ${u.port} is not one of 8545-8548`);
  if (u.username || u.password) errors.push('credentials are not allowed');
  if (u.pathname !== '' && u.pathname !== '/') errors.push(`path must be / (got ${u.pathname})`);
  if (u.search || u.hash) errors.push('query/fragment are not allowed');
  if (errors.length) throw new Error(`[local-only] refused RPC URL for ${spec.key}: ${raw} (${errors.join('; ')})`);
  return raw.replace(/\/$/, '');
}

// ---------------------------------------------------------------------------
// Env / args
// ---------------------------------------------------------------------------
function parseArgs(argv) {
  const out = { envFile: DEFAULT_ENV_FILE, apiUrl: null, apiCheck: true };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === '--env' && argv[i + 1]) out.envFile = resolve(argv[++i]);
    else if (a === '--api-url' && argv[i + 1]) out.apiUrl = resolveApiUrl(argv[++i]);
    else if (a === '--no-api') out.apiCheck = false;
    else if (a === '--help' || a === '-h') {
      console.log('Usage: relay.mjs [--env <path>] [--api-url <url>] [--no-api]');
      process.exit(0);
    } else throw new Error(`Unknown argument: ${a}`);
  }
  return out;
}

/** The API is a local read service; never let this flag point at a public host. */
function resolveApiUrl(raw) {
  const u = new URL(raw);
  if (u.protocol !== 'http:' || (u.hostname !== LOCAL_HOST && u.hostname !== 'localhost')) {
    throw new Error(`[local-only] --api-url must be http://127.0.0.1 (or localhost), got ${raw}`);
  }
  return raw.replace(/\/$/, '');
}

function readEnvFile(path) {
  const out = {};
  let text;
  try { text = readFileSync(path, 'utf8'); }
  catch (e) { throw new Error(`Cannot read env file ${path}: ${e.message}. Run deploy-local.sh first.`); }
  for (const line of text.split(/\r?\n/)) {
    const trimmed = line.trim();
    if (!trimmed || trimmed.startsWith('#')) continue;
    const eq = trimmed.indexOf('=');
    if (eq < 0) continue;
    let key = trimmed.slice(0, eq).trim();
    // deploy-local.sh writes sourceable `export KEY=value` lines.
    if (key.startsWith('export ')) key = key.slice(7).trim();
    let value = trimmed.slice(eq + 1).trim();
    if ((value.startsWith('"') && value.endsWith('"')) || (value.startsWith("'") && value.endsWith("'"))) {
      value = value.slice(1, -1);
    }
    out[key] = value;
  }
  return out;
}

function maybeAddress(env, names) {
  for (const n of names) {
    const v = env[n];
    if (typeof v === 'string' && v.trim()) {
      if (!isAddress(v.trim())) throw new Error(`${n} is not a valid address: ${v}`);
      return getAddress(v.trim());
    }
  }
  return undefined;
}
function pick(env, names, label) {
  const found = maybeAddress(env, names);
  if (!found) throw new Error(`Missing required address ${label} (looked for: ${names.join(', ')})`);
  return found;
}

/** Deploy-local.sh only publishes the four tokens actually used by these flows;
 *  unused legs get ZERO_ADDRESS and are never minted/locked. */
const TOKEN_ALIASES = {
  base: {
    payment: ['PAYMENT_TOKEN_ADDRESS', 'BASE_PAYMENT_TOKEN_ADDRESS', 'TESTUSD_ADDRESS', 'BASE_TESTUSD_ADDRESS'],
    // A nonzero address is required by createOrder() even for an unused leg;
    // deploy-local.sh's ASSET_TOKEN_ADDRESS is the Unichain asset token and is
    // safe as metadata for the never-locked Base asset leg.
    asset: ['BASE_ASSET_TOKEN_ADDRESS', 'BASE_TESTASSET_ADDRESS', 'ASSET_TOKEN_ADDRESS', 'TESTASSET_ADDRESS'],
  },
  unichain: {
    payment: ['UNICHAIN_PAYMENT_TOKEN_ADDRESS', 'UNICHAIN_TESTUSD_ADDRESS', 'PAYMENT_TOKEN_ADDRESS'],
    // deploy-local.sh's ASSET_TOKEN_ADDRESS is the Unichain asset token.
    asset: ['UNICHAIN_ASSET_TOKEN_ADDRESS', 'ASSET_TOKEN_ADDRESS', 'UNICHAIN_TESTASSET_ADDRESS'],
  },
  sepolia: {
    payment: ['SEPOLIA_PAYMENT_TOKEN_ADDRESS', 'SEPOLIA_TESTUSD_ADDRESS'],
    asset: ['SEPOLIA_ASSET_TOKEN_ADDRESS', 'SEPOLIA_TESTASSET_ADDRESS'],
  },
};

// ---------------------------------------------------------------------------
// ABIs (declared locally; no network calls to discover them)
// ---------------------------------------------------------------------------
const LOG_RECORD_COMPONENTS = [
  { name: 'chainId', type: 'uint256' }, { name: 'contractAddress', type: 'address' },
  { name: 'topic0', type: 'uint256' }, { name: 'topic1', type: 'uint256' },
  { name: 'topic2', type: 'uint256' }, { name: 'topic3', type: 'uint256' },
  { name: 'data', type: 'bytes' }, { name: 'blockNumber', type: 'uint256' },
  { name: 'opCode', type: 'uint256' }, { name: 'blockHash', type: 'uint256' },
  { name: 'txHash', type: 'uint256' }, { name: 'logIndex', type: 'uint256' },
];
const reactAbi = [{
  type: 'function', name: 'react', stateMutability: 'nonpayable',
  inputs: [{ name: 'log_', type: 'tuple', components: LOG_RECORD_COMPONENTS }], outputs: [],
}];

/** The 23-field Order tuple with its nested Venue tuple, declared explicitly. */
const orderGetter = {
  type: 'function', name: 'getOrder', stateMutability: 'view',
  inputs: [{ name: 'orderId_', type: 'bytes32' }],
  outputs: [{
    name: '', type: 'tuple', components: [
      { name: 'buyer', type: 'address' }, { name: 'seller', type: 'address' },
      { name: 'paymentToken', type: 'address' }, { name: 'paymentAmount', type: 'uint256' },
      { name: 'assetToken', type: 'address' }, { name: 'assetAmount', type: 'uint256' },
      { name: 'deadline', type: 'uint256' }, { name: 'paymentSeen', type: 'bool' },
      { name: 'assetSeen', type: 'bool' }, { name: 'settleRequested', type: 'bool' },
      { name: 'refundRequested', type: 'bool' }, { name: 'paymentClosed', type: 'bool' },
      { name: 'assetClosed', type: 'bool' }, { name: 'paymentRefundRequested', type: 'bool' },
      { name: 'assetRefundRequested', type: 'bool' }, { name: 'invalid', type: 'bool' },
      { name: 'nonce', type: 'uint64' }, { name: 'lastActionTimestamp', type: 'uint256' },
      { name: 'winner', type: 'address' }, { name: 'assetLockCount', type: 'uint256' },
      { name: 'paymentRequestNonce', type: 'uint64' }, { name: 'assetRequestNonce', type: 'uint64' },
      { name: 'venue', type: 'tuple', components: [
        { name: 'paymentChainId', type: 'uint256' }, { name: 'paymentEscrow', type: 'address' },
        { name: 'assetChainId', type: 'uint256' }, { name: 'assetEscrow', type: 'address' },
      ] },
    ],
  }],
};
const reactiveAbi = [
  ...parseAbi([
    'function setVenue(uint256 chainId_, address paymentEscrow_, address assetEscrow_)',
    'function venue(uint256 chainId_) view returns (address paymentEscrow_, address assetEscrow_, bool registered_)',
    'function owner() view returns (address)',
    'function createOrder(bytes32 orderId_, address seller_, address paymentToken_, uint256 paymentAmount_, uint256 paymentChainId_, address paymentEscrow_, address assetToken_, uint256 assetAmount_, uint256 assetChainId_, address assetEscrow_, uint256 durationSeconds_)',
    'function termsHash(bytes32 orderId_) view returns (bytes32)',
    'function isClosed(bytes32 orderId_) view returns (bool)',
    'function coverDebt()',
    'function expire(bytes32 orderId_)',
    'event OrderStateChanged(bytes32 indexed orderId, string stage, uint64 nonce)',
  ]),
  orderGetter,
];

const LEG_COMPONENTS = [
  { name: 'depositor', type: 'address' }, { name: 'counterparty', type: 'address' },
  { name: 'token', type: 'address' }, { name: 'amount', type: 'uint256' },
  { name: 'termsHash', type: 'bytes32' }, { name: 'deadline', type: 'uint256' },
  { name: 'state', type: 'uint8' }, { name: 'nonce', type: 'uint64' },
];
const paymentLegGetter = {
  type: 'function', name: 'getLeg', stateMutability: 'view',
  inputs: [{ name: 'orderId_', type: 'bytes32' }],
  outputs: [{ name: '', type: 'tuple', components: LEG_COMPONENTS }],
};
const assetLegGetter = {
  ...paymentLegGetter,
  inputs: [{ name: 'orderId_', type: 'bytes32' }, { name: 'seller_', type: 'address' }],
};
const escrowReadAbi = parseAbi([
  'function _SERVICE_PROVIDER() view returns (address)',
  'function _CALLBACK_SENDER() view returns (address)',
]);
const escrowLockAbi = parseAbi([
  'function lock(bytes32 orderId_, address token_, uint256 amount_, address counterparty_, bytes32 termsHash_, uint256 deadline_)',
]);
const paymentEscrowAbi = [
  ...parseAbi([
    'event PaymentLocked(bytes32 indexed orderId, address indexed depositor, address indexed counterparty, address token, uint256 amount, bytes32 termsHash, uint256 deadline)',
    'event PaymentReleased(bytes32 indexed orderId, address indexed recipient, uint256 amount, uint64 nonce)',
    'event PaymentRefunded(bytes32 indexed orderId, address indexed depositor, uint256 amount, uint64 nonce)',
  ]),
  ...escrowReadAbi, ...escrowLockAbi, paymentLegGetter,
];
const assetEscrowAbi = [
  ...parseAbi([
    'event AssetLocked(bytes32 indexed orderId, address indexed depositor, address indexed counterparty, address token, uint256 amount, bytes32 termsHash, uint256 deadline)',
    'event AssetReleased(bytes32 indexed orderId, address indexed recipient, uint256 amount, uint64 nonce)',
    'event AssetRefunded(bytes32 indexed orderId, address indexed depositor, uint256 amount, uint64 nonce)',
  ]),
  ...escrowReadAbi, ...escrowLockAbi, assetLegGetter,
];

// Distinct ABIs avoid ambiguous overload resolution when encoding callbacks.
const paymentReleaseAbi = parseAbi([
  'function release(address reactive_, bytes32 orderId_, address recipient_, uint256 amount_, uint64 nonce_)',
]);
const assetReleaseAbi = parseAbi([
  'function release(address reactive_, bytes32 orderId_, address seller_, address recipient_, uint256 amount_, uint64 nonce_)',
]);
const paymentRefundAbi = parseAbi([
  'function refund(address reactive_, bytes32 orderId_, uint64 nonce_)',
]);
const assetRefundAbi = parseAbi([
  'function refund(address reactive_, bytes32 orderId_, address seller_, uint64 nonce_)',
]);
const proxyAbi = parseAbi(['function forward(address target_, bytes data_)']);
const tokenAbi = parseAbi([
  'function mint(address to_, uint256 amount_)',
  'function approve(address spender_, uint256 amount_) returns (bool)',
  'function balanceOf(address account_) view returns (uint256)',
]);
/** Minimal ERC-20 metadata ABI: decimals()(uint8), read only from local chains. */
const erc20MetadataAbi = parseAbi([
  'function decimals() view returns (uint8)',
]);

const TOPICS = {
  paymentLocked: toEventSelector('PaymentLocked(bytes32,address,address,address,uint256,bytes32,uint256)'),
  assetLocked: toEventSelector('AssetLocked(bytes32,address,address,address,uint256,bytes32,uint256)'),
  paymentReleased: toEventSelector('PaymentReleased(bytes32,address,uint256,uint64)'),
  assetReleased: toEventSelector('AssetReleased(bytes32,address,uint256,uint64)'),
  paymentRefunded: toEventSelector('PaymentRefunded(bytes32,address,uint256,uint64)'),
  assetRefunded: toEventSelector('AssetRefunded(bytes32,address,uint256,uint64)'),
  orderStateChanged: toEventSelector('OrderStateChanged(bytes32,string,uint64)'),
};

// ---------------------------------------------------------------------------
// Generic helpers
// ---------------------------------------------------------------------------
function assert(condition, message) {
  if (!condition) throw new Error(`ASSERTION FAILED: ${message}`);
}
function log(event, data = {}) {
  console.log(JSON.stringify({ event, ...data }));
}
function makeOrderId(runTag, scenario) {
  return keccak256(stringToHex(`handshake-local-e2e:${runTag}:${scenario}`));
}
function logToRecord(entry, chainId, opCode) {
  const topics = entry.topics ?? [];
  const uint = (v) => BigInt(v ?? '0x0');
  return {
    chainId: BigInt(chainId), contractAddress: getAddress(entry.address),
    topic0: uint(topics[0]), topic1: uint(topics[1]), topic2: uint(topics[2]), topic3: uint(topics[3]),
    data: entry.data ?? '0x',
    blockNumber: BigInt(entry.blockNumber ?? 0), opCode: BigInt(opCode),
    blockHash: uint(entry.blockHash), txHash: uint(entry.transactionHash),
    logIndex: BigInt(entry.logIndex ?? 0),
  };
}
function findLog(receipt, address, topic0) {
  const found = (receipt.logs ?? []).find(
    (l) => l.address.toLowerCase() === address.toLowerCase()
      && (l.topics?.[0] ?? '').toLowerCase() === topic0.toLowerCase(),
  );
  if (!found) throw new Error(`No log ${topic0} from ${address} in tx ${receipt.transactionHash}`);
  return found;
}
function stagesFromReceipt(receipt) {
  return (receipt.logs ?? [])
    .filter((l) => (l.topics?.[0] ?? '').toLowerCase() === TOPICS.orderStateChanged.toLowerCase())
    .map((l) => {
      try {
        // data = abi.encode(string stage, uint64 nonce): dynamic head offset,
        // static nonce, then length + UTF-8 bytes.
        const data = l.data.slice(2);
        const offset = Number(BigInt(`0x${data.slice(0, 64)}`));
        const len = Number(BigInt(`0x${data.slice(offset * 2, offset * 2 + 64)}`));
        return Buffer.from(data.slice(offset * 2 + 64, offset * 2 + 64 + len * 2), 'hex').toString('utf8');
      } catch { return 'unknown'; }
    });
}
/** viem returns named tuple components as objects; normalise to positional arrays. */
function orderArray(o) {
  if (Array.isArray(o)) return o;
  return [o.buyer, o.seller, o.paymentToken, o.paymentAmount, o.assetToken, o.assetAmount,
    o.deadline, o.paymentSeen, o.assetSeen, o.settleRequested, o.refundRequested,
    o.paymentClosed, o.assetClosed, o.paymentRefundRequested, o.assetRefundRequested,
    o.invalid, o.nonce, o.lastActionTimestamp, o.winner, o.assetLockCount,
    o.paymentRequestNonce, o.assetRequestNonce, o.venue];
}
function legArray(l) {
  if (Array.isArray(l)) return l;
  return [l.depositor, l.counterparty, l.token, l.amount, l.termsHash, l.deadline, l.state, l.nonce];
}
function toHexValue(v) { return `0x${v.toString(16)}`; }

// ---------------------------------------------------------------------------
// Local chain context + transaction plumbing
// ---------------------------------------------------------------------------
function buildChainContext(envFileEnv) {
  const ctx = { chains: {}, guard: [] };
  for (const spec of CHAIN_SPECS) {
    // RPC URLs come ONLY from the local env file or the hard-coded local default.
    // Shell env is deliberately ignored, so an inherited public RPC is unreachable.
    let raw = null;
    for (const name of spec.urlEnv) if (envFileEnv[name]) { raw = envFileEnv[name]; break; }
    if (!raw) raw = `http://${LOCAL_HOST}:${spec.port}/`;
    const url = assertLocalRpcUrl(raw, spec);
    const chain = defineChain({
      id: spec.chainId, name: spec.name,
      nativeCurrency: { name: 'Ether', symbol: 'ETH', decimals: 18 },
      rpcUrls: { default: { http: [url] } },
    });
    const transport = http(url);
    ctx.chains[spec.key] = { spec, url, chain, transport, publicClient: createPublicClient({ chain, transport }) };
    ctx.guard.push({ key: spec.key, url, expectedChainId: spec.chainId });
  }
  return ctx;
}

async function verifyChains(ctx) {
  for (const key of Object.keys(ctx.chains)) {
    const c = ctx.chains[key];
    let actual;
    try { actual = Number(await c.publicClient.request({ method: 'eth_chainId' })); }
    catch (e) { throw new Error(`[local-only] ${c.url} is unreachable: ${e.message}`); }
    if (actual !== c.spec.chainId) {
      throw new Error(`[local-only] chain id mismatch at ${c.url}: expected ${c.spec.chainId}, got ${actual}`);
    }
    c.guardVerified = true;
  }
  log('local-only-guard', {
    detail: 'all RPC endpoints are http://127.0.0.1:8545-8548 and chain ids match',
    chains: ctx.guard,
  });
}

async function rawRequest(ctx, key, method, params = []) {
  return ctx.chains[key].publicClient.request({ method, params });
}
async function fund(ctx, key, address) {
  const value = toHexValue(parseEther('100'));
  for (const method of ['anvil_setBalance', 'hardhat_setBalance']) {
    try { await rawRequest(ctx, key, method, [address, value]); return; } catch { /* next */ }
  }
  throw new Error(`Cannot fund ${address} on local chain ${key}`);
}
async function impersonate(ctx, key, address) {
  await rawRequest(ctx, key, 'anvil_impersonateAccount', [address]);
  await fund(ctx, key, address);
  ctx.impersonations.push({ key, address });
}
async function stopImpersonations(ctx) {
  for (const { key, address } of ctx.impersonations.reverse()) {
    try { await rawRequest(ctx, key, 'anvil_stopImpersonatingAccount', [address]); } catch { /* best effort */ }
  }
  ctx.impersonations.length = 0;
}
function wallet(ctx, key, account) {
  return createWalletClient({ account, chain: ctx.chains[key].chain, transport: ctx.chains[key].transport });
}
function rpcAccount(address) { return { address: getAddress(address), type: 'json-rpc' }; }
async function send(ctx, key, fromAccount, to, data, label, value = 0n) {
  const hash = await wallet(ctx, key, fromAccount).sendTransaction({ to, data, value });
  const receipt = await ctx.chains[key].publicClient.waitForTransactionReceipt({ hash });
  if (receipt.status !== 'success') throw new Error(`Tx reverted (${label}): ${hash}`);
  ctx.txCount += 1;
  return { hash, receipt, label };
}
async function read(ctx, key, address, abi, functionName, args = []) {
  return ctx.chains[key].publicClient.readContract({ address, abi, functionName, args });
}
/** Harmless on a mock system contract (debt == 0); protects against a real-ish
 *  local system contract that charges the RC for callback requests. */
async function bestEffortCoverDebt(ctx) {
  try {
    // Simulate first: a mock system contract with zero debt makes this a no-op,
    // and we do not want to post a needless reverting tx on the local chain.
    await ctx.chains.lasna.publicClient.simulateContract({
      account: ctx.accounts.relayer, address: ctx.rcAddress, abi: reactiveAbi, functionName: 'coverDebt',
    });
    await send(ctx, 'lasna', ctx.accounts.relayer, ctx.rcAddress,
      encodeFunctionData({ abi: reactiveAbi, functionName: 'coverDebt' }),
      'coverDebt');
  } catch (e) {
    log('cover-debt-skipped', { reason: e.message });
  }
}
async function warpLasna(ctx, seconds) {
  await rawRequest(ctx, 'lasna', 'anvil_increaseTime', [seconds]);
  try { await rawRequest(ctx, 'lasna', 'anvil_mine', []); }
  catch { await rawRequest(ctx, 'lasna', 'evm_mine', []); }
  const block = await ctx.chains.lasna.publicClient.getBlock({ blockTag: 'latest' });
  log('time-warp', { chain: 'lasna', seconds, blockTimestamp: String(block.timestamp) });
}

/** A leg descriptor: which local chain hosts it, which escrow and token it uses. */
function legFor(ctx, chainKey, role) {
  const c = ctx.chainConfig[chainKey];
  return {
    chainKey, role, chainId: c.chainId,
    escrow: role === 'payment' ? c.paymentEscrow : c.assetEscrow,
    token: ctx.tokens[chainKey][role],
    proxy: c.proxy,
  };
}

/** Read a leg token's REAL on-chain decimals once per (chainKey, address).
 *  The cache lives on ctx and is keyed by chain + lowercased address, so all 24
 *  orders share a single decimals() RPC read per token. */
async function decimalsForLeg(ctx, leg) {
  if (!ctx.decimalsCache) ctx.decimalsCache = new Map();
  const cacheKey = `${leg.chainKey}:${leg.token.toLowerCase()}`;
  if (!ctx.decimalsCache.has(cacheKey)) {
    const raw = await read(ctx, leg.chainKey, leg.token, erc20MetadataAbi, 'decimals');
    const decimals = Number(raw);
    if (!Number.isInteger(decimals) || decimals < 0 || decimals > 255) {
      throw new Error(`Invalid decimals() from token ${leg.token} on ${leg.chainKey}: ${raw}`);
    }
    ctx.decimalsCache.set(cacheKey, decimals);
  }
  return ctx.decimalsCache.get(cacheKey);
}

/** Authoritative amount conversion. createOrder's embedded amount, the escrow
 *  lock amount, and the release callback amount must all come from here so the
 *  same leg always resolves to the identical base-unit value (the escrows
 *  revert WrongAmount if the callback amount != leg.amount). */
async function amountForLeg(ctx, leg, humanAmount) {
  return parseUnits(String(humanAmount), await decimalsForLeg(ctx, leg));
}

/** All 6 ordered (payment -> asset) routes over the three matrix chains. */
function buildRoutes() {
  const routes = [];
  for (const paymentKey of MATRIX_CHAINS) {
    for (const assetKey of MATRIX_CHAINS) {
      if (paymentKey === assetKey) continue; // the RC requires two different chains
      const label = `${paymentKey}-to-${assetKey}`;
      routes.push({
        label, paymentKey, assetKey,
        paymentChainId: CHAIN_SPECS.find((s) => s.key === paymentKey).chainId,
        assetChainId: CHAIN_SPECS.find((s) => s.key === assetKey).chainId,
        scenarioLabels: SCENARIO_DEFS.flatMap((d) =>
          SELLER_MODES.map((m) => `${label}:${d.suffix}:${m.suffix}`)),
      });
    }
  }
  return routes;
}

// ---------------------------------------------------------------------------
// Flow steps
// ---------------------------------------------------------------------------
async function ensureVenues(ctx) {
  const registered = [];
  const owner = await read(ctx, 'lasna', ctx.rcAddress, reactiveAbi, 'owner');
  for (const c of ctx.venues) {
    const v = await read(ctx, 'lasna', ctx.rcAddress, reactiveAbi, 'venue', [BigInt(c.chainId)]);
    if (v[2]) { registered.push({ chainId: c.chainId, action: 'already-registered' }); continue; }
    if (!owner || owner === ZERO_ADDRESS) throw new Error('RC owner unavailable; cannot register venues');
    await impersonate(ctx, 'lasna', owner);
    const { hash } = await send(ctx, 'lasna', rpcAccount(owner), ctx.rcAddress,
      encodeFunctionData({ abi: reactiveAbi, functionName: 'setVenue',
        args: [BigInt(c.chainId), c.paymentEscrow, c.assetEscrow] }),
      `setVenue(${c.chainId})`);
    registered.push({ chainId: c.chainId, action: 'registered', txHash: hash });
  }
  log('venues-ready', { registered });
  return registered;
}

async function orderSpec(ctx, scenario, paymentKey, assetKey, seller, durationSeconds) {
  const p = legFor(ctx, paymentKey, 'payment');
  const a = legFor(ctx, assetKey, 'asset');
  const orderId = makeOrderId(ctx.runTag, scenario);
  // 100 whole payment tokens and 10 whole asset tokens, in each token's own
  // base units. Reused verbatim by the locks and release callbacks below.
  const paymentAmount = await amountForLeg(ctx, p, '100');
  const assetAmount = await amountForLeg(ctx, a, '10');
  const data = encodeFunctionData({ abi: reactiveAbi, functionName: 'createOrder', args: [
    orderId, seller,
    p.token, paymentAmount, BigInt(p.chainId), p.escrow,
    a.token, assetAmount, BigInt(a.chainId), a.escrow,
    BigInt(durationSeconds),
  ] });
  // Named-seller orders require the payment lock's counterparty to be the
  // seller; open orders use address(0) as the escrow's open marker. See
  // HandshakeReactive.sol partiesMatch in _onLegLocked().
  const paymentCounterparty = seller === ZERO_ADDRESS ? ZERO_ADDRESS : seller;
  return {
    orderId, paymentLeg: p, assetLeg: a, data, paymentAmount, assetAmount,
    seller, paymentCounterparty,
  };
}

async function createOrder(ctx, spec, label, txHashes) {
  // The order's buyer is msg.sender at createOrder(); the same local buyer
  // account then locks the payment leg, so partiesMatch succeeds in react().
  const { hash, receipt } = await send(ctx, 'lasna', ctx.accounts.buyer, ctx.rcAddress, spec.data, label);
  txHashes[`${label}:createOrder`] = hash;
  const order = orderArray(await read(ctx, 'lasna', ctx.rcAddress, reactiveAbi, 'getOrder', [spec.orderId]));
  log('order-created', {
    label, orderId: spec.orderId,
    paymentChainId: spec.paymentLeg.chainId, assetChainId: spec.assetLeg.chainId,
    txHash: hash, stages: stagesFromReceipt(receipt), deadline: String(order[6]),
  });
  return {
    ...order, orderId: spec.orderId,
    paymentLeg: spec.paymentLeg, assetLeg: spec.assetLeg,
  };
}

async function mintApproveLock(ctx, { leg, orderId, amount, counterparty, depositor, termsHash, deadline }, txHashes, prefix) {
  const escrow = leg.escrow;
  const mintHash = await send(ctx, leg.chainKey, ctx.accounts.relayer, leg.token,
    encodeFunctionData({ abi: tokenAbi, functionName: 'mint', args: [depositor.address, amount] }),
    `${prefix}:mint`).then((r) => r.hash);
  txHashes[`${prefix}:mint`] = mintHash;
  const approveHash = await send(ctx, leg.chainKey, depositor, leg.token,
    encodeFunctionData({ abi: tokenAbi, functionName: 'approve', args: [escrow, amount] }),
    `${prefix}:approve`).then((r) => r.hash);
  txHashes[`${prefix}:approve`] = approveHash;
  const { hash, receipt } = await send(ctx, leg.chainKey, depositor, escrow,
    encodeFunctionData({ abi: escrowLockAbi, functionName: 'lock',
      args: [orderId, leg.token, amount, counterparty, termsHash, deadline] }),
    `${prefix}:lock`);
  txHashes[`${prefix}:lock`] = hash;
  const topic0 = leg.role === 'payment' ? TOPICS.paymentLocked : TOPICS.assetLocked;
  const lockLog = findLog(receipt, escrow, topic0);
  log('leg-locked', { prefix, chainId: leg.chainId, escrow, txHash: hash,
    depositor: depositor.address, amount: String(amount) });
  return { txHash: hash, log: lockLog };
}

async function react(ctx, record, label, txHashes) {
  await impersonate(ctx, 'lasna', SYSTEM_CONTRACT);
  const { hash, receipt } = await send(ctx, 'lasna', rpcAccount(SYSTEM_CONTRACT), ctx.rcAddress,
    encodeFunctionData({ abi: reactAbi, functionName: 'react', args: [record] }), label);
  txHashes[label] = hash;
  const stages = stagesFromReceipt(receipt);
  log('react', { label, txHash: hash, opCode: String(record.opCode),
    sourceChainId: String(record.chainId), stages });
  return { hash, stages };
}

async function callbackAuth(ctx, leg) {
  let provider = leg.proxy;
  let sender = ctx.rcAddress;
  const abi = leg.role === 'payment' ? paymentEscrowAbi : assetEscrowAbi;
  try {
    const p = await read(ctx, leg.chainKey, leg.escrow, abi, '_SERVICE_PROVIDER');
    if (p && p !== ZERO_ADDRESS) provider = getAddress(p);
  } catch { /* pinned proxy */ }
  try {
    const s = await read(ctx, leg.chainKey, leg.escrow, abi, '_CALLBACK_SENDER');
    if (s && s !== ZERO_ADDRESS) sender = getAddress(s);
  } catch { /* RC address from env */ }
  return { provider, sender };
}

async function executeCallback(ctx, { leg, kind, args, nonce }, txHashes, label) {
  const { provider, sender } = await callbackAuth(ctx, leg);
  await impersonate(ctx, leg.chainKey, provider);
  let abi, functionName, callArgs;
  if (kind === 'release' && leg.role === 'payment') {
    abi = paymentReleaseAbi; functionName = 'release';
    callArgs = [sender, args.orderId, args.recipient, args.amount, nonce];
  } else if (kind === 'release' && leg.role === 'asset') {
    abi = assetReleaseAbi; functionName = 'release';
    callArgs = [sender, args.orderId, args.seller, args.recipient, args.amount, nonce];
  } else if (kind === 'refund' && leg.role === 'payment') {
    abi = paymentRefundAbi; functionName = 'refund';
    callArgs = [sender, args.orderId, nonce];
  } else {
    abi = assetRefundAbi; functionName = 'refund';
    callArgs = [sender, args.orderId, args.seller, nonce];
  }
  const data = encodeFunctionData({ abi, functionName, args: callArgs });
  let result;
  try {
    result = await send(ctx, leg.chainKey, rpcAccount(provider), leg.escrow, data, label);
  } catch (directErr) {
    log('callback-direct-failed', { label, reason: directErr.message });
    result = await send(ctx, leg.chainKey, ctx.accounts.relayer, provider,
      encodeFunctionData({ abi: proxyAbi, functionName: 'forward', args: [leg.escrow, data] }),
      `${label}:via-forward`);
  }
  txHashes[label] = result.hash;
  const topic0 = leg.role === 'payment'
    ? (kind === 'release' ? TOPICS.paymentReleased : TOPICS.paymentRefunded)
    : (kind === 'release' ? TOPICS.assetReleased : TOPICS.assetRefunded);
  const terminalLog = findLog(result.receipt, leg.escrow, topic0);
  log('callback-executed', { label, chainId: leg.chainId, escrow: leg.escrow,
    from: provider, txHash: result.hash, nonce: String(nonce) });
  return { hash: result.hash, log: terminalLog };
}

async function getOrder(ctx, orderId) {
  return orderArray(await read(ctx, 'lasna', ctx.rcAddress, reactiveAbi, 'getOrder', [orderId]));
}
function nonceOf(order) { return BigInt(order[16]); }
async function getLeg(ctx, leg, orderId, seller) {
  const abi = leg.role === 'payment' ? paymentEscrowAbi : assetEscrowAbi;
  return legArray(await read(ctx, leg.chainKey, leg.escrow, abi, 'getLeg',
    leg.role === 'payment' ? [orderId] : [orderId, seller]));
}

// ---------------------------------------------------------------------------
// Scenarios
// ---------------------------------------------------------------------------
async function scenarioHappy(ctx, {
  label, paymentKey, assetKey,
  spec: presetSpec, order: presetOrder, txHashes: presetTxHashes, assertions: presetAssertions,
}) {
  const spec = presetSpec ?? (await orderSpec(ctx, label, paymentKey, assetKey, ZERO_ADDRESS, ORDER_DURATION_SECONDS));
  const txHashes = presetTxHashes ?? {};
  const assertions = presetAssertions ?? [];
  const order = presetOrder ?? await createOrder(ctx, spec, label, txHashes);
  const pLeg = spec.paymentLeg;
  const aLeg = spec.assetLeg;
  const buyer = ctx.accounts.buyer;
  const seller = ctx.accounts.seller;
  const termsHash = await read(ctx, 'lasna', ctx.rcAddress, reactiveAbi, 'termsHash', [spec.orderId]);
  // Sequential so the decimals cache is populated before the next lookup:
  // exactly one decimals() RPC read per (chain, token) across the whole run.
  const pAmount = await amountForLeg(ctx, pLeg, '100');
  const aAmount = await amountForLeg(ctx, aLeg, '10');
  const paymentDecimals = await decimalsForLeg(ctx, pLeg);
  const assetDecimals = await decimalsForLeg(ctx, aLeg);

  const pLock = await mintApproveLock(ctx, {
    leg: pLeg, orderId: spec.orderId, amount: pAmount,
    counterparty: spec.paymentCounterparty, depositor: buyer, termsHash, deadline: order[6],
  }, txHashes, `${label}:payment`);
  const aLock = await mintApproveLock(ctx, {
    leg: aLeg, orderId: spec.orderId, amount: aAmount,
    counterparty: buyer.address, depositor: seller, termsHash, deadline: order[6],
  }, txHashes, `${label}:asset-winner`);

  await react(ctx, logToRecord(pLock.log, pLeg.chainId, 4), `${label}:react-payment-locked`, txHashes);
  const afterPayment = await getOrder(ctx, spec.orderId);
  assert(afterPayment[7] === true, 'paymentSeen after payment lock relay');
  await react(ctx, logToRecord(aLock.log, aLeg.chainId, 4), `${label}:react-asset-locked`, txHashes);
  const afterBoth = await getOrder(ctx, spec.orderId);
  assert(afterBoth[7] === true && afterBoth[8] === true, 'both legs seen');
  assert(afterBoth[9] === true, 'settleRequested after both legs seen');
  assert(afterBoth[18].toLowerCase() === seller.address.toLowerCase(), 'winner is first asset lock');
  assertions.push('both legs seen; settleRequested; winner set');

  const nonce = nonceOf(afterBoth);
  const pCb = await executeCallback(ctx, {
    leg: pLeg, kind: 'release', nonce,
    args: { orderId: spec.orderId, recipient: seller.address, amount: pAmount },
  }, txHashes, `${label}:callback-payment-release`);
  const aCb = await executeCallback(ctx, {
    leg: aLeg, kind: 'release', nonce,
    args: { orderId: spec.orderId, seller: seller.address, recipient: buyer.address, amount: aAmount },
  }, txHashes, `${label}:callback-asset-release`);

  assert(Number((await getLeg(ctx, pLeg, spec.orderId))[6]) === LEG_STATE.RELEASED, 'payment leg RELEASED');
  assert(Number((await getLeg(ctx, aLeg, spec.orderId, seller.address))[6]) === LEG_STATE.RELEASED,
    'asset leg RELEASED');
  assertions.push('both escrow legs RELEASED');

  await react(ctx, logToRecord(pCb.log, pLeg.chainId, 3), `${label}:react-payment-released`, txHashes);
  await react(ctx, logToRecord(aCb.log, aLeg.chainId, 3), `${label}:react-asset-released`, txHashes);
  const closed = await getOrder(ctx, spec.orderId);
  assert(closed[11] === true && closed[12] === true, 'paymentClosed and assetClosed on RC');
  assert(await read(ctx, 'lasna', ctx.rcAddress, reactiveAbi, 'isClosed', [spec.orderId]) === true,
    'RC isClosed(orderId) === true');
  assertions.push('RC reports both legs closed (status settles via API later)');

  return {
    scenario: label, orderId: spec.orderId,
    sellerMode: spec.seller === ZERO_ADDRESS ? 'open' : 'named-seller', seller: spec.seller,
    paymentChainId: pLeg.chainId, assetChainId: aLeg.chainId,
    paymentTokenAddress: pLeg.token, assetTokenAddress: aLeg.token,
    expectedApiStatus: 'settled', txHashes, assertions,
    winner: seller.address, nonce: String(nonce),
    amounts: {
      paymentBaseUnits: String(pAmount), assetBaseUnits: String(aAmount),
      paymentDecimals, assetDecimals,
    },
  };
}

async function scenarioRaceLoser(ctx, {
  label, paymentKey, assetKey,
  spec: presetSpec, order: presetOrder, txHashes: presetTxHashes, assertions: presetAssertions,
}) {
  const spec = presetSpec ?? (await orderSpec(ctx, label, paymentKey, assetKey, ZERO_ADDRESS, ORDER_DURATION_SECONDS));
  const txHashes = presetTxHashes ?? {};
  const assertions = presetAssertions ?? [];
  const order = presetOrder ?? await createOrder(ctx, spec, label, txHashes);
  const pLeg = spec.paymentLeg;
  const aLeg = spec.assetLeg;
  const buyer = ctx.accounts.buyer;
  const winner = ctx.accounts.seller;
  const loser = ctx.accounts.loser;
  const termsHash = await read(ctx, 'lasna', ctx.rcAddress, reactiveAbi, 'termsHash', [spec.orderId]);
  // Sequential so the decimals cache is populated before the next lookup:
  // exactly one decimals() RPC read per (chain, token) across the whole run.
  const pAmount = await amountForLeg(ctx, pLeg, '100');
  const aAmount = await amountForLeg(ctx, aLeg, '10');
  const paymentDecimals = await decimalsForLeg(ctx, pLeg);
  const assetDecimals = await decimalsForLeg(ctx, aLeg);

  const pLock = await mintApproveLock(ctx, {
    leg: pLeg, orderId: spec.orderId, amount: pAmount,
    counterparty: spec.paymentCounterparty, depositor: buyer, termsHash, deadline: order[6],
  }, txHashes, `${label}:payment`);
  const wLock = await mintApproveLock(ctx, {
    leg: aLeg, orderId: spec.orderId, amount: aAmount,
    counterparty: buyer.address, depositor: winner, termsHash, deadline: order[6],
  }, txHashes, `${label}:asset-winner`);
  const lLock = await mintApproveLock(ctx, {
    leg: aLeg, orderId: spec.orderId, amount: aAmount,
    counterparty: buyer.address, depositor: loser, termsHash, deadline: order[6],
  }, txHashes, `${label}:asset-loser`);

  await react(ctx, logToRecord(pLock.log, pLeg.chainId, 4), `${label}:react-payment-locked`, txHashes);
  await react(ctx, logToRecord(wLock.log, aLeg.chainId, 4), `${label}:react-winner-locked`, txHashes);
  const settled = await getOrder(ctx, spec.orderId);
  assert(settled[9] === true, 'settleRequested after winner lock');
  assert(settled[18].toLowerCase() === winner.address.toLowerCase(), 'winner is first asset lock');
  const settleNonce = nonceOf(settled);

  // Late loser log: the RC must refund the loser without disturbing settlement.
  await react(ctx, logToRecord(lLock.log, aLeg.chainId, 4), `${label}:react-loser-locked`, txHashes);
  const afterLoser = await getOrder(ctx, spec.orderId);
  assert(afterLoser[9] === true, 'settleRequested survives late loser lock');
  assert(afterLoser[18].toLowerCase() === winner.address.toLowerCase(), 'winner unchanged');
  assert(nonceOf(afterLoser) > settleNonce, 'nonce bumped by loser refund');
  assertions.push('late race loser refund requested without touching winner settlement');

  const pCb = await executeCallback(ctx, {
    leg: pLeg, kind: 'release', nonce: settleNonce,
    args: { orderId: spec.orderId, recipient: winner.address, amount: pAmount },
  }, txHashes, `${label}:callback-payment-release`);
  const wCb = await executeCallback(ctx, {
    leg: aLeg, kind: 'release', nonce: settleNonce,
    args: { orderId: spec.orderId, seller: winner.address, recipient: buyer.address, amount: aAmount },
  }, txHashes, `${label}:callback-winner-release`);
  const lCb = await executeCallback(ctx, {
    leg: aLeg, kind: 'refund', nonce: nonceOf(afterLoser),
    args: { orderId: spec.orderId, seller: loser.address },
  }, txHashes, `${label}:callback-loser-refund`);

  assert(Number((await getLeg(ctx, aLeg, spec.orderId, winner.address))[6]) === LEG_STATE.RELEASED,
    'winner asset leg RELEASED');
  assert(Number((await getLeg(ctx, aLeg, spec.orderId, loser.address))[6]) === LEG_STATE.REFUNDED,
    'loser asset leg REFUNDED');
  assertions.push('winner RELEASED, loser REFUNDED on asset escrow');

  await react(ctx, logToRecord(pCb.log, pLeg.chainId, 3), `${label}:react-payment-released`, txHashes);
  await react(ctx, logToRecord(wCb.log, aLeg.chainId, 3), `${label}:react-winner-released`, txHashes);
  await react(ctx, logToRecord(lCb.log, aLeg.chainId, 3), `${label}:react-loser-refunded`, txHashes);
  const closed = await getOrder(ctx, spec.orderId);
  assert(closed[11] === true && closed[12] === true, 'both RC legs closed after race');
  assert(await read(ctx, 'lasna', ctx.rcAddress, reactiveAbi, 'isClosed', [spec.orderId]) === true,
    'RC isClosed(orderId) === true after race');
  assertions.push('winner settlement intact; both RC legs closed');

  return {
    scenario: label, orderId: spec.orderId,
    sellerMode: spec.seller === ZERO_ADDRESS ? 'open' : 'named-seller', seller: spec.seller,
    paymentChainId: pLeg.chainId, assetChainId: aLeg.chainId,
    paymentTokenAddress: pLeg.token, assetTokenAddress: aLeg.token,
    expectedApiStatus: 'settled', txHashes, assertions,
    winner: winner.address, loser: loser.address, nonce: String(settleNonce),
    amounts: {
      paymentBaseUnits: String(pAmount), assetBaseUnits: String(aAmount),
      paymentDecimals, assetDecimals,
    },
  };
}

async function scenarioStalledExpiry(ctx, {
  label, paymentKey, assetKey,
  spec: presetSpec, order: presetOrder, txHashes: presetTxHashes, assertions: presetAssertions,
}, phase = 'all') {
  const spec = presetSpec ?? (await orderSpec(ctx, label, paymentKey, assetKey, ZERO_ADDRESS, ORDER_DURATION_SECONDS));
  const txHashes = presetTxHashes ?? {};
  const assertions = presetAssertions ?? [];
  const order = presetOrder ?? await createOrder(ctx, spec, label, txHashes);
  const pLeg = spec.paymentLeg;
  const aLeg = spec.assetLeg;
  // Sequential so the decimals cache is populated before the next lookup:
  // exactly one decimals() RPC read per (chain, token) across the whole run.
  const pAmount = await amountForLeg(ctx, pLeg, '100');
  const aAmount = await amountForLeg(ctx, aLeg, '10');
  const paymentDecimals = await decimalsForLeg(ctx, pLeg);
  const assetDecimals = await decimalsForLeg(ctx, aLeg);

  if (phase !== 'finish') {
    // Payment lock + Locked-log relay must land before the shared 30s deadline.
    const termsHash = await read(ctx, 'lasna', ctx.rcAddress, reactiveAbi, 'termsHash', [spec.orderId]);
    const pLock = await mintApproveLock(ctx, {
      leg: pLeg, orderId: spec.orderId, amount: pAmount,
      counterparty: spec.paymentCounterparty, depositor: ctx.accounts.buyer, termsHash, deadline: order[6],
    }, txHashes, `${label}:payment`);
    await react(ctx, logToRecord(pLock.log, pLeg.chainId, 4), `${label}:react-payment-locked`, txHashes);
    const seen = await getOrder(ctx, spec.orderId);
    assert(seen[7] === true && seen[8] === false, 'payment seen, no seller');
    assertions.push('payment leg seen with no asset lock');
  }
  if (phase === 'prepare') {
    return { prepared: true, label, orderId: spec.orderId, txHashes, assertions };
  }

  // main() performs the ONE warpLasna(400) before calling this finish phase:
  // expire() requires the deadline to have passed on the Lasna chain.
  const expireHash = await send(ctx, 'lasna', ctx.accounts.relayer, ctx.rcAddress,
    encodeFunctionData({ abi: reactiveAbi, functionName: 'expire', args: [spec.orderId] }),
    `${label}:expire`).then((r) => r.hash);
  txHashes[`${label}:expire`] = expireHash;
  const expired = await getOrder(ctx, spec.orderId);
  assert(expired[10] === true, 'refundRequested after expire()');
  assert(expired[9] === false, 'settleRequested never true');
  assertions.push('permissionless expire() set refundRequested without settlement');

  const nonce = nonceOf(expired);
  const pCb = await executeCallback(ctx, {
    leg: pLeg, kind: 'refund', nonce, args: { orderId: spec.orderId },
  }, txHashes, `${label}:callback-payment-refund`);
  assert(Number((await getLeg(ctx, pLeg, spec.orderId))[6]) === LEG_STATE.REFUNDED,
    'payment leg REFUNDED after refund callback');
  assertions.push('payment escrow leg REFUNDED');

  await react(ctx, logToRecord(pCb.log, pLeg.chainId, 3), `${label}:react-payment-refunded`, txHashes);
  const closed = await getOrder(ctx, spec.orderId);
  assert(closed[11] === true, 'paymentClosed on RC after refund terminal');
  assert(closed[9] === false, 'settleRequested still false');
  assertions.push('paymentClosed on RC; terminal refund relayed');

  return {
    scenario: label, orderId: spec.orderId,
    sellerMode: spec.seller === ZERO_ADDRESS ? 'open' : 'named-seller', seller: spec.seller,
    paymentChainId: pLeg.chainId, assetChainId: aLeg.chainId,
    paymentTokenAddress: pLeg.token, assetTokenAddress: aLeg.token,
    expectedApiStatus: 'refunded', txHashes, assertions, nonce: String(nonce),
    amounts: {
      paymentBaseUnits: String(pAmount), assetBaseUnits: String(aAmount),
      paymentDecimals, assetDecimals,
    },
  };
}

async function scenarioStalledUnresolved(ctx, {
  label, paymentKey, assetKey,
  spec: presetSpec, order: presetOrder, txHashes: presetTxHashes, assertions: presetAssertions,
}) {
  const spec = presetSpec ?? (await orderSpec(ctx, label, paymentKey, assetKey, ZERO_ADDRESS, ORDER_DURATION_SECONDS));
  const txHashes = presetTxHashes ?? {};
  const assertions = presetAssertions ?? [];
  const order = presetOrder ?? await createOrder(ctx, spec, label, txHashes);
  const pLeg = spec.paymentLeg;
  const aLeg = spec.assetLeg;
  const termsHash = await read(ctx, 'lasna', ctx.rcAddress, reactiveAbi, 'termsHash', [spec.orderId]);
  // Sequential so the decimals cache is populated before the next lookup:
  // exactly one decimals() RPC read per (chain, token) across the whole run.
  const pAmount = await amountForLeg(ctx, pLeg, '100');
  const aAmount = await amountForLeg(ctx, aLeg, '10');
  const paymentDecimals = await decimalsForLeg(ctx, pLeg);
  const assetDecimals = await decimalsForLeg(ctx, aLeg);
  const pLock = await mintApproveLock(ctx, {
    leg: pLeg, orderId: spec.orderId, amount: pAmount,
    counterparty: spec.paymentCounterparty, depositor: ctx.accounts.buyer, termsHash, deadline: order[6],
  }, txHashes, `${label}:payment`);
  await react(ctx, logToRecord(pLock.log, pLeg.chainId, 4), `${label}:react-payment-locked`, txHashes);
  // No decision: main() warps Lasna once after all orders exist, but this order
  // deliberately never calls expire()/refund, so the UI should derive STALLED.
  assertions.push('payment seen, deadline passed, no decision — UI should derive STALLED');
  return {
    scenario: label, orderId: spec.orderId,
    sellerMode: spec.seller === ZERO_ADDRESS ? 'open' : 'named-seller', seller: spec.seller,
    paymentChainId: pLeg.chainId, assetChainId: aLeg.chainId,
    paymentTokenAddress: pLeg.token, assetTokenAddress: aLeg.token,
    expectedApiStatus: 'awaitingLock', txHashes, assertions, nonce: '0',
    amounts: {
      paymentBaseUnits: String(pAmount), assetBaseUnits: String(aAmount),
      paymentDecimals, assetDecimals,
    },
  };
}

// ---------------------------------------------------------------------------
// Optional API verification (best effort; the API/indexer runs separately)
// ---------------------------------------------------------------------------
async function checkApi(ctx, scenarios) {
  if (!ctx.apiUrl) return { enabled: false };
  const results = [];
  const byId = new Map(scenarios.map((s) => [s.orderId, s]));
  for (const s of scenarios) {
    let found = null;
    for (let attempt = 0; attempt < 10 && !found; attempt++) {
      try {
        const res = await fetch(`${ctx.apiUrl}/orders/${s.orderId}`);
        if (res.ok) found = await res.json();
      } catch { /* API not up yet */ }
      if (!found) await new Promise((r) => setTimeout(r, 1000));
    }
    results.push({
      scenario: s.scenario, orderId: s.orderId,
      sellerMode: byId.get(s.orderId)?.sellerMode ?? null,
      expectedStatus: s.expectedApiStatus,
      found: Boolean(found),
      status: found?.status ?? null,
      legs: (found?.legs ?? []).map((l) => ({ state: l.state, chainId: l.chainId })),
      matches: found ? found.status === s.expectedApiStatus : null,
    });
  }
  return { enabled: true, url: ctx.apiUrl, results };
}

// ---------------------------------------------------------------------------
// Main
// ---------------------------------------------------------------------------
async function main() {
  const args = parseArgs(process.argv.slice(2));
  const fileEnv = readEnvFile(args.envFile);
  const ctx = buildChainContext(fileEnv);
  ctx.runTag = fileEnv.LOCAL_E2E_RUN_ID ?? process.env.LOCAL_E2E_RUN_ID ?? `${Date.now()}`;
  ctx.apiUrl = args.apiUrl ?? (fileEnv.API_URL ? resolveApiUrl(fileEnv.API_URL) : null);
  ctx.apiCheck = args.apiCheck;
  ctx.impersonations = [];
  ctx.txCount = 0;

  const env = { ...process.env, ...fileEnv };
  ctx.rcAddress = pick(env, ['RC_ADDRESS', 'REACTIVE_ADDRESS'], 'RC address');
  const Z = (a) => getAddress(a);
  ctx.venues = [
    {
      key: 'base', chainId: 84532,
      paymentEscrow: pick(env, ['PAYMENT_ESCROW_ADDRESS', 'BASE_PAYMENT_ESCROW_ADDRESS'], 'Base payment escrow'),
      assetEscrow: pick(env, ['ASSET_ESCROW_ADDRESS', 'BASE_ASSET_ESCROW_ADDRESS'], 'Base asset escrow'),
    },
    {
      key: 'unichain', chainId: 1301,
      paymentEscrow: pick(env, ['UNICHAIN_PAYMENT_ESCROW_ADDRESS'], 'Unichain payment escrow'),
      assetEscrow: pick(env, ['UNICHAIN_ASSET_ESCROW_ADDRESS'], 'Unichain asset escrow'),
    },
    {
      key: 'sepolia', chainId: 11155111,
      paymentEscrow: pick(env, ['SEPOLIA_PAYMENT_ESCROW_ADDRESS'], 'Sepolia payment escrow'),
      assetEscrow: pick(env, ['SEPOLIA_ASSET_ESCROW_ADDRESS'], 'Sepolia asset escrow'),
    },
  ];
  ctx.tokens = {};
  for (const chainKey of Object.keys(TOKEN_ALIASES)) {
    ctx.tokens[chainKey] = {};
    for (const role of ['payment', 'asset']) {
      ctx.tokens[chainKey][role] = maybeAddress(env, TOKEN_ALIASES[chainKey][role]) ?? ZERO_ADDRESS;
    }
  }
  // The 24-order matrix can lock any (chain, role) slot: every chain can be the
  // payment leg and every chain can be the asset leg. Require a nonzero alias
  // for all six slots (unset legs still need nonzero metadata for createOrder()).
  for (const chainKey of MATRIX_CHAINS) {
    for (const role of ['payment', 'asset']) {
      if (ctx.tokens[chainKey][role] === ZERO_ADDRESS) {
        throw new Error(`Missing required token address for ${chainKey}/${role} in ${args.envFile}`);
      }
    }
  }
  // The RC's escrow registry is keyed by address alone: one physical address
  // cannot serve two (chain, role) slots. Fail with a clear message rather than
  // a cryptic InvalidVenue revert if the deploy step reused an address.
  const escrowSlots = new Map();
  for (const v of ctx.venues) {
    for (const [role, addr] of [['payment', v.paymentEscrow], ['asset', v.assetEscrow]]) {
      if (escrowSlots.has(addr)) {
        throw new Error(`Escrow address ${addr} is reused by ${v.key}/${role} and ${escrowSlots.get(addr)}; `
          + 'the RC registry requires six distinct escrow addresses. Fix deploy-local.sh.');
      }
      escrowSlots.set(addr, `${v.key}/${role}`);
    }
  }
  ctx.chainConfig = {};
  for (const v of ctx.venues) {
    v.proxy = CALLBACK_PROXIES[v.chainId];
    v.paymentEscrow = Z(v.paymentEscrow); v.assetEscrow = Z(v.assetEscrow);
    ctx.chainConfig[v.key] = v;
  }
  // Amounts are no longer pre-computed with hard-coded decimals: amountForLeg()
  // is authoritative and converts 100 payment / 10 asset human tokens using
  // each token's real decimals() read on its own local chain (cached per token).
  // Fixed, well-known Anvil dev keys. All are funded via anvil_setBalance, so
  // these flows do not depend on the keystore or on any live wallet.
  ctx.accounts = {
    buyer: privateKeyToAccount('0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80'),
    seller: privateKeyToAccount('0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d'),
    loser: privateKeyToAccount('0x5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a'),
    relayer: privateKeyToAccount(keccak256(stringToHex('handshake-local-e2e-relayer'))),
  };

  const routes = buildRoutes();
  const report = {
    generatedAt: new Date().toISOString(),
    localOnlyGuard: {
      rule: 'http://127.0.0.1 only; ports 8545-8548 only; eth_chainId verified before any tx',
      chainIds: Object.fromEntries(CHAIN_SPECS.map((s) => [s.key, s.chainId])),
    },
    runId: ctx.runTag,
    matrix: {
      routes: routes.length, scenarios: SCENARIO_DEFS.length,
      sellerModes: SELLER_MODES.map((m) => m.key),
      orders: routes.length * SCENARIO_DEFS.length * SELLER_MODES.length,
    },
    rcAddress: ctx.rcAddress,
    accounts: Object.fromEntries(Object.entries(ctx.accounts).map(([k, a]) => [k, a.address])),
    routes: routes.map((r) => ({
      label: r.label,
      from: r.paymentKey, fromChainId: r.paymentChainId,
      to: r.assetKey, toChainId: r.assetChainId,
      paymentChainId: r.paymentChainId, assetChainId: r.assetChainId,
      scenarioLabels: [...r.scenarioLabels],
    })),
    tokenProvenance: {
      source: 'TOKEN_ALIASES',
      detail: 'Payment and asset token addresses are resolved per chain and role from TOKEN_ALIASES. '
        + 'Asset legs are chain-local assets selected per chain/role, NOT bridged representations. '
        + 'Where no chain-local token alias exists, the alias may resolve to an address deployed on a '
        + 'different local chain; that is valid order metadata but such a leg cannot be locked on '
        + 'that chain (see the run caveat).',
    },
    scenarios: [],
  };

  try {
    await verifyChains(ctx);
    for (const key of Object.keys(ctx.chains)) {
      for (const account of Object.values(ctx.accounts)) await fund(ctx, key, account.address);
    }
    report.venues = await ensureVenues(ctx);
    await bestEffortCoverDebt(ctx);

    // One job per (route, scenario, market style) = 6 routes x 4 scenarios x
    // 2 styles = 48 orders. Open orders use seller=address(0); named orders use
    // the fixed local seller account. Every spec is built from the full label
    // (including the style) so all 48 order IDs are unique.
    const jobs = [];
    for (const route of routes) {
      for (const def of SCENARIO_DEFS) {
        for (const mode of SELLER_MODES) {
          const label = `${route.label}:${def.suffix}:${mode.suffix}`;
          const seller = mode.key === 'named' ? ctx.accounts.seller.address : ZERO_ADDRESS;
          jobs.push({
            kind: def.kind, label, route: route.label, sellerMode: mode.key,
            paymentKey: route.paymentKey, assetKey: route.assetKey,
            spec: await orderSpec(ctx, label, route.paymentKey, route.assetKey, seller, ORDER_DURATION_SECONDS),
            txHashes: {}, assertions: [], order: null, result: null,
          });
        }
      }
    }
    log('matrix-ready', {
      routes: routes.length, orders: jobs.length,
      scenarios: SCENARIO_DEFS.length, sellerModes: SELLER_MODES.map((m) => m.key),
      durationSeconds: ORDER_DURATION_SECONDS,
    });

    // Phase A: create ALL orders first so their 30s deadlines are aligned and
    // pass together in both chain time and wall-clock time.
    for (const job of jobs) {
      job.order = await createOrder(ctx, job.spec, job.label, job.txHashes);
    }

    // Phase B: finish every flow that must settle before the deadline - happy
    // and race end-to-end, plus the payment-only preparation of both stalled
    // cases (their Locked logs must also be relayed before the deadline).
    for (const job of jobs) {
      if (job.kind === 'happy') job.result = await scenarioHappy(ctx, job);
      else if (job.kind === 'race') job.result = await scenarioRaceLoser(ctx, job);
      else if (job.kind === 'expiry') await scenarioStalledExpiry(ctx, job, 'prepare');
      else if (job.kind === 'unresolved') job.result = await scenarioStalledUnresolved(ctx, job);
      else throw new Error(`Unknown scenario kind: ${job.kind}`);
    }

    // Phase C: the ONLY Lasna warp. All orders exist and all happy/race flows
    // are processed; expire() below needs the deadline passed on-chain.
    await warpLasna(ctx, 400);

    // Phase D: finish only the stalled-expiry cases. Stalled-unresolved stays
    // undecided on purpose (API awaitingLock / UI WAITING_FOR_EXPIRY).
    for (const job of jobs) {
      if (job.kind === 'expiry') job.result = await scenarioStalledExpiry(ctx, job, 'finish');
    }

    const scenarios = jobs.map((job) => {
      if (!job.result) throw new Error(`Missing result for ${job.label}`);
      return job.result;
    });
    report.scenarios = scenarios;
    report.orderIds = scenarios.map((s) => s.orderId);
    report.apiVerification = ctx.apiCheck ? await checkApi(ctx, scenarios) : { enabled: false };
    report.ok = true;
    report.transactionCount = ctx.txCount;
    console.log(JSON.stringify(report, null, 2));
  } catch (e) {
    report.ok = false;
    report.error = e?.message ?? String(e);
    report.transactionCount = ctx.txCount;
    console.error(`[relay] FAILED: ${report.error}`);
    console.log(JSON.stringify(report, null, 2));
    process.exitCode = 1;
  } finally {
    await stopImpersonations(ctx);
    mkdirSync(dirname(REPORT_FILE), { recursive: true });
    writeFileSync(REPORT_FILE, `${JSON.stringify(report, null, 2)}\n`);
    console.error(`[relay] report written to ${REPORT_FILE}`);
  }
}

await main();
