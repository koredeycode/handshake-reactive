import assert from 'node:assert/strict';
import { test } from 'node:test';
import type { OutboxDraft } from '../src/lib/events.js';
import type { DecodedEvent } from '../src/indexer/decode.js';
import {
  emptyOrderState,
  foldEvent,
  stateFromRow,
  type FoldOrderState,
  type NotificationDraft,
} from '../src/indexer/fold.js';

const ORDER = `0x${'ab'.repeat(32)}`;
const BUYER = `0x${'11'.repeat(20)}`;
const SELLER_A = `0x${'22'.repeat(20)}`;
const SELLER_B = `0x${'33'.repeat(20)}`;
const ZERO = `0x${'00'.repeat(20)}`;
const PAYMENT_TOKEN = `0x${'44'.repeat(20)}`;
const ASSET_TOKEN = `0x${'55'.repeat(20)}`;
const TERMS = `0x${'66'.repeat(32)}`;
const DEADLINE = '2000000000';

let seq = 0;
function raw(name: string, fields: Record<string, unknown> = {}): DecodedEvent {
  seq += 1;
  const hash = `0x${seq.toString(16).padStart(64, '0')}`;
  return {
    name,
    chainId: 84532,
    txHash: hash,
    logIndex: seq,
    blockNumber: seq,
    blockHash: `0x${(seq + 1000).toString(16).padStart(64, '0')}`,
    address: ZERO,
    removed: false,
    orderId: ORDER,
    fields: { ...fields },
  };
}

const stage = (name: string, nonce: number) => raw('orderStateChanged', { stage: name, nonce });
const paymentLock = (counterparty = ZERO) => raw('paymentLocked', {
  depositor: BUYER, counterparty, token: PAYMENT_TOKEN,
  amount: '100', termsHash: TERMS, deadline: DEADLINE, role: 'payment',
});
const assetLock = (seller: string) => raw('assetLocked', {
  depositor: seller, counterparty: BUYER, token: ASSET_TOKEN,
  amount: '1', termsHash: TERMS, deadline: DEADLINE, role: 'asset',
});
const paymentRefund = (nonce: number) => raw('paymentRefunded', {
  depositor: BUYER, amount: '100', nonce, role: 'payment',
});
const assetRefund = (seller: string, nonce: number) => raw('assetRefunded', {
  depositor: seller, amount: '1', nonce, role: 'asset',
});
const paymentRelease = (recipient: string, nonce: number) => raw('paymentReleased', {
  recipient, amount: '100', nonce, role: 'payment',
});
const assetRelease = (recipient: string, nonce: number) => raw('assetReleased', {
  recipient, amount: '1', nonce, role: 'asset',
});
const callback = (functionName: string, args: unknown[]) => raw('callbackRequest', {
  functionName, args, chainId: 84532, recipient: BUYER,
});

function foldAll(events: DecodedEvent[], initial: FoldOrderState = emptyOrderState(ORDER)) {
  let state = initial;
  const drafts: OutboxDraft[] = [];
  const notifications: NotificationDraft[] = [];
  const violations: string[] = [];
  for (const event of events) {
    const result = foldEvent(state, event);
    state = result.state;
    drafts.push(...result.drafts);
    notifications.push(...result.notifications);
    if (result.violation) violations.push(result.violation);
  }
  return { state, drafts, notifications, violations };
}

const refundFrames = (drafts: OutboxDraft[]) => drafts.filter((draft) => draft.type === 'order.refunded');
const settledFrames = (drafts: OutboxDraft[]) => drafts.filter((draft) => draft.type === 'order.settled');
const refundNotifications = (notifications: NotificationDraft[]) =>
  notifications.filter((notification) => notification.kind === 'refunded');
const settledNotifications = (notifications: NotificationDraft[]) =>
  notifications.filter((notification) => notification.kind === 'settled');
const legOf = (state: FoldOrderState, role: 'payment' | 'asset', seller?: string) =>
  state.legs.find((leg) => leg.role === role && (!seller || leg.seller === seller));

test('H1: payment-only expiry refund is terminal and emits order.refunded', () => {
  const { state, drafts, notifications } = foldAll([
    stage('CREATED', 0),
    paymentLock(),
    stage('REFUND_REQUESTED', 2),
    paymentRefund(2),
  ]);

  assert.equal(state.status, 'refunded');
  assert.equal(state.refundRequested, true);
  assert.equal(state.paymentClosed, true);
  assert.equal(state.assetClosed, false, 'no asset leg was ever seen');
  assert.ok(state.refundedAt, 'refundedAt must be set');
  assert.equal(refundFrames(drafts).length, 1);
  assert.equal(refundFrames(drafts)[0]?.payload.reason, 'expired');
  assert.ok(notifications.some((n) => n.kind === 'refunded' && n.wallet === BUYER));
  assert.equal(legOf(state, 'payment')?.state, 'refunded');
});

test('H1: asset-only refund is terminal', () => {
  const { state, drafts } = foldAll([
    stage('CREATED', 0),
    assetLock(SELLER_A),
    stage('EXPIRED', 2),
    assetRefund(SELLER_A, 2),
  ]);

  assert.equal(state.status, 'refunded');
  assert.equal(state.assetClosed, true);
  assert.equal(state.paymentClosed, false, 'no payment leg was ever seen');
  assert.ok(state.refundedAt);
  assert.equal(refundFrames(drafts).length, 1);
  assert.equal(legOf(state, 'asset', SELLER_A)?.state, 'refunded');
});

test('H1: empty expire() refund is terminal', () => {
  const { state, drafts } = foldAll([
    stage('CREATED', 0),
    stage('EXPIRED', 1),
  ]);

  assert.equal(state.status, 'refunded');
  assert.equal(state.paymentSeen, false);
  assert.equal(state.assetSeen, false);
  assert.ok(state.refundedAt);
  assert.equal(refundFrames(drafts).length, 1);
});

test('H1: cancelled order with a late payment refund', () => {
  const { state, drafts } = foldAll([
    stage('CREATED', 0),
    stage('CANCELLED', 1),
    paymentLock(),
    stage('PAYMENT_SEEN', 2),
    stage('REFUND_REQUESTED', 3),
    paymentRefund(3),
    stage('PAYMENT_CLOSED', 3),
  ]);

  assert.equal(state.status, 'refunded');
  assert.equal(state.refundReason, 'cancelled', 'the persisted cause must not be replaced');
  assert.equal(state.paymentClosed, true);
  assert.equal(state.assetClosed, false);
  assert.ok(state.refundedAt);
  assert.equal(refundFrames(drafts).length, 1, 'terminal event is published exactly once');
  assert.equal(refundFrames(drafts)[0]?.payload.reason, 'cancelled');
  assert.equal(legOf(state, 'payment')?.state, 'refunded');
  assert.equal(state.refundTxHashes.length, 1);
});

test('H3b/H3c: two-seller race keeps the open-order seller zero, sets the first winner, and refunds the loser leg', () => {
  const { state, violations } = foldAll([
    stage('CREATED', 0),
    paymentLock(),
    assetLock(SELLER_A),
    assetLock(SELLER_B),
    stage('RACE_LOSER_REFUND', 3),
    assetRefund(SELLER_B, 3),
  ]);

  assert.equal(state.seller, undefined, 'an asset lock must not overwrite the on-chain seller');
  assert.equal(state.winner, SELLER_A, 'first accepted asset lock wins');
  assert.equal(state.assetLockCount, 2);
  assert.equal(legOf(state, 'asset', SELLER_A)?.state, 'locked', 'winner leg must stay untouched');
  assert.equal(legOf(state, 'asset', SELLER_B)?.state, 'refunded', 'failed seller is the depositor');
  assert.equal(state.refundRequested, false, 'a leg-level race refund is not an order decision');
  assert.equal(state.refundReason, 'race_loser');
  assert.equal(state.protocolViolation, undefined);
  assert.equal(violations.length, 0);
});

test('H3f: a non-winner asset refund after settlement is an expected race loser', () => {
  const { state, drafts, violations } = foldAll([
    stage('CREATED', 0),
    paymentLock(),
    assetLock(SELLER_A),
    assetLock(SELLER_B),
    stage('SETTLE_REQUESTED', 2),
    paymentRelease(BUYER, 2),
    assetRelease(BUYER, 2),
    assetRefund(SELLER_B, 3),
  ]);

  assert.equal(state.status, 'settled');
  assert.equal(state.protocolViolation, undefined);
  assert.equal(violations.length, 0);
  assert.equal(state.refundRequested, false);
  assert.equal(state.assetClosed, true, 'winner closure flags are unchanged');
  assert.equal(state.seller, undefined);
  assert.equal(state.winner, SELLER_A);
  assert.equal(legOf(state, 'asset', SELLER_A)?.state, 'released');
  assert.equal(legOf(state, 'asset', SELLER_B)?.state, 'refunded');
  assert.equal(state.refundTxHashes.length, 1);
  const refunds = drafts.filter((draft) => draft.type === 'terminal.refund');
  assert.equal(refunds.length, 1, 'the leg-level refund event is recorded');
  assert.equal(refunds[0]?.payload.raceLoser, true);
  assert.equal(refundFrames(drafts).length, 0, 'no order-level refund frame');
});

test('H3f: a refund of the winning asset leg after settlement is a violation', () => {
  const { state, violations } = foldAll([
    stage('CREATED', 0),
    paymentLock(),
    assetLock(SELLER_A),
    callback('release', [ZERO, ORDER, SELLER_A, BUYER, '1', '2']),
    stage('SETTLE_REQUESTED', 2),
    assetRelease(BUYER, 2),
    assetRefund(SELLER_A, 3),
  ]);

  assert.equal(violations.length, 1);
  assert.match(state.protocolViolation ?? '', /refund after SETTLE_REQUESTED/);
  assert.equal(legOf(state, 'asset', SELLER_A)?.state, 'released', 'violation does not corrupt the leg');
});

test('H3g: race loser refunded before settlement does not close the winner asset leg', () => {
  const events = [
    stage('CREATED', 0),
    paymentLock(),
    assetLock(SELLER_A), // winner
    assetLock(SELLER_B), // race loser
    stage('RACE_LOSER_REFUND', 3),
    assetRefund(SELLER_B, 3),
    stage('SETTLE_REQUESTED', 4),
    paymentRelease(SELLER_A, 4), // payment only; winner asset release not yet seen
  ];

  const before = foldAll(events);
  assert.equal(before.state.assetClosed, false, 'the loser refund must not close the winner asset leg');
  assert.equal(before.state.paymentClosed, true);
  assert.equal(legOf(before.state, 'asset', SELLER_A)?.state, 'locked', 'winner leg stays locked');
  assert.equal(legOf(before.state, 'asset', SELLER_B)?.state, 'refunded', 'loser leg is refunded');
  assert.equal(before.state.status, 'settling', 'payment alone must not settle while the winner asset is locked');
  assert.equal(settledFrames(before.drafts).length, 0, 'no premature order.settled draft');
  assert.equal(refundFrames(before.drafts).length, 0, 'no order-level refund for a leg-level race refund');
  assert.equal(before.state.refundRequested, false);
  assert.equal(before.state.protocolViolation, undefined);
  assert.equal(before.violations.length, 0);
  const loserRefund = before.drafts.find((draft) =>
    draft.type === 'terminal.refund' && draft.payload.leg === 'asset');
  assert.equal(loserRefund?.payload.raceLoser, true);

  const after = foldAll([...events, assetRelease(BUYER, 4)]);
  assert.equal(after.state.assetClosed, true, 'only the winner asset release closes the asset leg');
  assert.equal(after.state.status, 'settled');
  assert.equal(settledFrames(after.drafts).length, 1, 'exactly one order.settled after the winner asset release');
  assert.equal(legOf(after.state, 'asset', SELLER_A)?.state, 'released');
  assert.equal(after.violations.length, 0);
});

test('NAMED settlement: the payment leg pays the seller and settles exactly once', () => {
  const { state, drafts, notifications, violations } = foldAll([
    stage('CREATED', 0),
    paymentLock(SELLER_A),
    assetLock(SELLER_A),
    stage('SETTLE_REQUESTED', 2),
    paymentRelease(SELLER_A, 2),
    assetRelease(BUYER, 2),
    stage('PAYMENT_CLOSED', 2),
    stage('ASSET_CLOSED', 2),
  ]);

  assert.equal(state.seller, SELLER_A);
  assert.equal(state.paymentClosed, true);
  assert.equal(state.assetClosed, true);
  assert.equal(state.status, 'settled');
  assert.ok(state.settledAt, 'settledAt must be set');
  assert.equal(legOf(state, 'payment')?.state, 'released', 'seller recipient closes the payment leg');
  assert.equal(legOf(state, 'payment')?.nonce, 2);
  const assetLeg = legOf(state, 'asset', SELLER_A);
  assert.equal(assetLeg?.state, 'released');
  assert.equal(assetLeg?.counterparty, BUYER, 'the asset leg still pays the buyer');
  assert.equal(settledFrames(drafts).length, 1, 'exactly one order.settled frame');
  assert.equal(settledFrames(drafts)[0]?.payload.settledAt, state.settledAt);
  const notes = settledNotifications(notifications);
  assert.equal(notes.filter((note) => note.wallet === BUYER).length, 1, 'one notification for the buyer');
  assert.equal(notes.filter((note) => note.wallet === SELLER_A).length, 1, 'one for the seller');
  assert.equal(notes.length, 2, 'no duplicate settlement notifications');
  assert.equal(violations.length, 0);
});

test('OPEN-ORDER settlement: payment pays the winner and PAYMENT_CLOSED finalises once', () => {
  const { state, drafts, notifications, violations } = foldAll([
    stage('CREATED', 0),
    paymentLock(),
    assetLock(SELLER_A),
    assetLock(SELLER_B),
    stage('RACE_LOSER_REFUND', 3),
    assetRefund(SELLER_B, 3),
    stage('SETTLE_REQUESTED', 4),
    stage('ASSET_CLOSED', 4),
    stage('PAYMENT_CLOSED', 4),
    paymentRelease(SELLER_A, 4),
    assetRelease(BUYER, 4),
  ]);

  assert.equal(state.seller, undefined, 'an open order keeps the on-chain seller zero');
  assert.equal(state.winner, SELLER_A);
  assert.equal(state.paymentClosed, true);
  assert.equal(state.assetClosed, true);
  assert.equal(state.status, 'settled');
  assert.ok(state.settledAt, 'PAYMENT_CLOSED finalises settlement');
  assert.equal(legOf(state, 'payment')?.state, 'released', 'winner recipient closes the payment leg');
  assert.equal(legOf(state, 'payment')?.nonce, 4);
  const assetLeg = legOf(state, 'asset', SELLER_A);
  assert.equal(assetLeg?.state, 'released');
  assert.equal(assetLeg?.counterparty, BUYER, 'the asset leg still pays the buyer');
  assert.equal(legOf(state, 'asset', SELLER_B)?.state, 'refunded', 'the race loser stays refunded');
  assert.equal(settledFrames(drafts).length, 1, 'later releases must not re-emit settlement');
  const notes = settledNotifications(notifications);
  assert.equal(notes.filter((note) => note.wallet === BUYER).length, 1, 'one notification for the buyer');
  assert.equal(notes.filter((note) => note.wallet === SELLER_A).length, 1, 'one for the winner');
  assert.equal(notes.length, 2, 'no duplicate settlement notifications');
  assert.equal(refundFrames(drafts).length, 0, 'race loser is not an order refund');
  assert.equal(violations.length, 0);
});

test('M8: refund callbacks never settle; release nonces use a floor and accept retries', () => {
  const refundCallback = foldAll([
    stage('CREATED', 0),
    paymentLock(),
    callback('refund', [ZERO, ORDER, '2']),
    stage('REFUND_REQUESTED', 2),
    paymentRefund(2),
  ]);
  assert.equal(refundCallback.state.settleRequested, false, 'a refund callback is not settlement intent');
  assert.equal(refundCallback.state.paymentRequestNonce, 0, 'a refund callback seeds no floor');
  assert.equal(refundCallback.state.status, 'refunded');
  assert.equal(refundCallback.violations.length, 0);

  const prefix = [
    stage('CREATED', 0),
    paymentLock(),
    assetLock(SELLER_A),
    callback('release', [ZERO, ORDER, BUYER, '100', '2']),
    callback('release', [ZERO, ORDER, SELLER_A, BUYER, '1', '2']),
    stage('SETTLE_REQUESTED', 3),
    stage('PAYMENT_CLOSED', 3),
    stage('ASSET_CLOSED', 3),
  ];
  const settled = foldAll([...prefix, paymentRelease(BUYER, 3), assetRelease(BUYER, 3)]);
  assert.equal(settled.state.paymentRequestNonce, 2, 'first request nonce is the floor');
  assert.equal(settled.state.assetRequestNonce, 2);
  assert.equal(settled.state.status, 'settled');
  assert.equal(settled.violations.length, 0);
  assert.equal(legOf(settled.state, 'payment')?.nonce, 3, 'higher retry nonce is accepted');
  assert.equal(legOf(settled.state, 'asset', SELLER_A)?.nonce, 3);
  assert.equal(legOf(settled.state, 'asset', SELLER_A)?.state, 'released');

  const stale = foldAll([...prefix, paymentRelease(BUYER, 1)]);
  assert.equal(legOf(stale.state, 'payment')?.state, 'locked', 'nonce below the floor is stale');
  const releaseFrame = stale.drafts.find((draft) =>
    draft.type === 'terminal.release' && draft.payload.leg === 'payment');
  assert.equal(releaseFrame?.payload.staleNonce, true);
});

type Row = Parameters<typeof stateFromRow>[0];
function legacyRow(overrides: Partial<Row> = {}): Row {
  return {
    orderId: ORDER, termsHash: TERMS, buyer: BUYER, seller: ZERO,
    paymentChainId: 84532, assetChainId: 1301,
    paymentToken: PAYMENT_TOKEN, paymentAmount: '100',
    assetToken: ASSET_TOKEN, assetAmount: '1', deadline: DEADLINE,
    status: 'refunded', settleRequested: false, refundRequested: true,
    paymentSeen: true, assetSeen: false, paymentClosed: true, assetClosed: false,
    winner: null, assetLockCount: 0, nonce: 2,
    paymentRequestNonce: 0, assetRequestNonce: 0, protocolViolation: null,
    refundReason: null,
    ...overrides,
  };
}

test('M6: stateFromRow never fabricates an expired reason for legacy refunded rows', () => {
  assert.equal(stateFromRow(legacyRow(), []).refundReason, undefined);
  assert.equal(stateFromRow(legacyRow({ refundReason: 'garbage' }), []).refundReason, undefined);
  assert.equal(stateFromRow(legacyRow({ refundReason: 'race_loser' }), []).refundReason, 'race_loser');
});

/** A terminal row as the indexer restores it: status is set, timestamp is not. */
function restoredRefundedRow(): FoldOrderState {
  return stateFromRow(legacyRow(), [{
    role: 'payment', seller: ZERO, token: PAYMENT_TOKEN, amount: '100',
    counterparty: BUYER, chainId: 84532, txHash: `0x${'aa'.repeat(32)}`,
    state: 'refunded', nonce: 2,
  }]);
}

test('replay: a DB-restored refunded row emits no terminal frame on later order.state stages', () => {
  const restored = restoredRefundedRow();
  assert.equal(restored.status, 'refunded');
  assert.equal(restored.refundedAt, undefined, 'the terminal timestamp is not persisted on the row');

  const { state, drafts, notifications } = foldAll([
    stage('PAYMENT_CLOSED', 3),
    stage('EXPIRED', 4),
  ], restored);

  assert.equal(state.status, 'refunded');
  assert.equal(refundFrames(drafts).length, 0, 'no duplicate order.refunded frame');
  assert.equal(refundNotifications(notifications).length, 0, 'no duplicate refund notifications');
});

test('replay: a DB-restored refunded row emits no terminal frame on later terminal.refund events', () => {
  const { state, drafts, notifications } = foldAll([
    paymentRefund(3),
    paymentRefund(4),
    stage('PAYMENT_CLOSED', 5),
  ], restoredRefundedRow());

  assert.equal(state.status, 'refunded');
  assert.equal(refundFrames(drafts).length, 0, 'no duplicate order.refunded frame');
  assert.equal(refundNotifications(notifications).length, 0, 'no duplicate refund notifications');
  assert.equal(state.refundTxHashes.length, 2, 'leg-level refund records still apply');
  assert.equal(legOf(state, 'payment')?.nonce, 4);
});

test('replay: fresh terminal refunds stay single-frame across later events', () => {
  const flows: Array<{ label: string; events: DecodedEvent[] }> = [
    {
      label: 'single-leg refund',
      events: [
        stage('CREATED', 0), paymentLock(), stage('REFUND_REQUESTED', 2), paymentRefund(2),
        stage('PAYMENT_CLOSED', 3), paymentRefund(3),
      ],
    },
    {
      label: 'empty expire refund',
      events: [
        stage('CREATED', 0), stage('EXPIRED', 1),
        stage('PAYMENT_CLOSED', 2), stage('EXPIRED', 3),
      ],
    },
    {
      label: 'cancelled + late refund',
      events: [
        stage('CREATED', 0), stage('CANCELLED', 1), paymentLock(),
        stage('PAYMENT_SEEN', 2), stage('REFUND_REQUESTED', 3), paymentRefund(3),
        stage('PAYMENT_CLOSED', 4), stage('PAYMENT_SEEN', 5),
      ],
    },
  ];
  for (const { label, events } of flows) {
    const { state, drafts, notifications } = foldAll(events);
    assert.equal(state.status, 'refunded', label);
    assert.ok(state.refundedAt, label);
    assert.equal(refundFrames(drafts).length, 1, `${label}: exactly one order.refunded frame`);
    const notes = refundNotifications(notifications);
    assert.equal(new Set(notes.map((note) => note.wallet)).size, notes.length, `${label}: no wallet notified twice`);
    assert.ok(notes.length <= 2, `${label}: at most one buyer and one seller notification`);
  }
});

test('order_created: named seller is notified once, open orders stay silent', () => {
  const named = { ...emptyOrderState(ORDER), seller: SELLER_A };
  const namedResult = foldEvent(named, stage('CREATED', 0));
  const notes = namedResult.notifications.filter((n) => n.kind === 'order_created');
  assert.equal(notes.length, 1);
  assert.equal(notes[0].wallet, SELLER_A.toLowerCase());
  assert.equal(notes[0].orderId, ORDER);
  const open = foldEvent({ ...emptyOrderState(ORDER), seller: ZERO }, stage('CREATED', 0));
  assert.equal(open.notifications.filter((n) => n.kind === 'order_created').length, 0);
});
