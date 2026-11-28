import assert from 'node:assert/strict';
import { test } from 'node:test';
import { encodeAbiParameters, encodeFunctionData, type Hex } from 'viem';
import { callbackConfigTuple, callbackPayloadAbi, DEPLOYMENTS, TOPICS } from '../contracts.js';
import { decodeRawLog, sseNameFor, type RawLog } from './decode.js';

const ORDER_ID = `0x${'11'.repeat(32)}` as Hex;
const BUYER = '0x1111111111111111111111111111111111111111';
const SELLER = '0x2222222222222222222222222222222222222222';
const RC = DEPLOYMENTS.reactive;
const ESCROW = DEPLOYMENTS.venues[1301].paymentEscrow;
const ASSET_ESCROW = DEPLOYMENTS.venues[1301].assetEscrow;
const PROXY = DEPLOYMENTS.callbackProxies[1301];

function addressTopic(address: string): Hex {
  return `0x${address.slice(2).padStart(64, '0')}` as Hex;
}

function raw(topics: Hex[], data: Hex, address: string = RC): RawLog {
  return {
    address,
    data,
    topics,
    blockNumber: 10,
    blockHash: `0x${'22'.repeat(32)}`,
    transactionHash: `0x${'33'.repeat(32)}`,
    logIndex: 0,
  };
}

test('dual-read: both live Cron10 and future Cron100 decode to a heartbeat', () => {
  const data = encodeAbiParameters([{ type: 'uint256' }], [42n]);
  for (const [topic0, name] of [
    [TOPICS.cron10, 'cron10'],
    [TOPICS.cron100, 'cron100'],
  ] as const) {
    const event = decodeRawLog(raw([topic0], data), 5318007);
    assert.ok(event, `${name} should decode`);
    assert.equal(event.name, name);
    assert.equal(event.fields.number, '42');
    assert.equal(sseNameFor(event), 'heartbeat');
  }
});

test('H3a: asset refund exposes the losing depositor as seller; asset release has none', () => {
  const terminalData = encodeAbiParameters(
    [{ type: 'uint256' }, { type: 'uint64' }],
    [500n, 3n],
  );
  const refunded = decodeRawLog(
    raw(
      [TOPICS.assetRefunded, ORDER_ID, addressTopic(SELLER)],
      terminalData,
      ASSET_ESCROW,
    ),
    1301,
  );
  assert.ok(refunded);
  assert.equal(refunded.name, 'assetRefunded');
  assert.equal(refunded.fields.seller, refunded.fields.depositor);
  assert.equal(String(refunded.fields.seller).toLowerCase(), SELLER.toLowerCase());
  assert.equal(refunded.fields.amount, '500');
  assert.equal(refunded.fields.nonce, 3);
  assert.equal(refunded.fields.role, 'asset');

  const released = decodeRawLog(
    raw(
      [TOPICS.assetReleased, ORDER_ID, addressTopic(BUYER)],
      terminalData,
      ASSET_ESCROW,
    ),
    1301,
  );
  assert.ok(released);
  assert.equal(released.name, 'assetReleased');
  assert.equal(released.fields.seller, undefined);
  assert.equal(String(released.fields.recipient).toLowerCase(), BUYER.toLowerCase());
});

test('M8: CallbackRequest exposes the RC from topic2, not the escrow in topic3', () => {
  const refundAbi = callbackPayloadAbi.filter(
    (item) => item.type === 'function' && item.name === 'refund' && item.inputs.length === 3,
  );
  const payload = encodeFunctionData({
    abi: refundAbi,
    functionName: 'refund',
    args: [RC, ORDER_ID, 2n],
  });
  const config = encodeAbiParameters(callbackConfigTuple, [{
    chainId: 1301n,
    recipient: PROXY,
    gasLimit: 500_000n,
    payload,
  }]);
  const data = encodeAbiParameters(
    [{ type: 'uint8' }, { type: 'bytes' }],
    [1, config],
  );
  const chainIdTopic = `0x${BigInt(1301).toString(16).padStart(64, '0')}` as Hex;
  const event = decodeRawLog(
    raw([TOPICS.callbackRequest, chainIdTopic, addressTopic(RC), addressTopic(ESCROW)], data),
    5318007,
  );
  assert.ok(event);
  assert.equal(event.name, 'callbackRequest');
  assert.equal(String(event.fields.contract).toLowerCase(), RC.toLowerCase());
  assert.equal(String(event.fields.subscriber).toLowerCase(), ESCROW.toLowerCase());
  assert.equal(event.fields.functionName, 'refund');
  assert.equal(event.fields.orderId, ORDER_ID);
  assert.equal(sseNameFor(event), 'callback.requested');
});
