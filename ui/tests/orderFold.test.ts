import assert from 'node:assert/strict'
import { test } from 'node:test'
import { patchApiOrder } from '../src/lib/orderFoldCore.ts'

/**
 * UI parity for api/tests/fold.test.ts H3g: a race loser refunded before
 * settlement must not close the winning seller's still-LOCKED asset leg.
 * This runs through the real cached-detail fold, not a stubbed copy of it.
 */

type Detail = Parameters<typeof patchApiOrder>[0]
type SseName = Parameters<typeof patchApiOrder>[1]
type Order = NonNullable<Detail>

const ZERO = '0x0000000000000000000000000000000000000000'
const ORDER = `0x${'ab'.repeat(32)}`
const BUYER = `0x${'11'.repeat(20)}`
const SELLER_A = `0x${'22'.repeat(20)}`
const SELLER_B = `0x${'33'.repeat(20)}`
const PAYMENT_TOKEN = `0x${'44'.repeat(20)}`
const ASSET_TOKEN = `0x${'55'.repeat(20)}`
const TERMS = `0x${'66'.repeat(32)}`
const CHAIN_ID = 84532

let seq = 0
function nextHash(): string {
  seq += 1
  return `0x${seq.toString(16).padStart(64, '0')}`
}
function meta() {
  seq += 1
  return {
    eventId: seq,
    at: `2026-01-01T00:00:${String(seq % 60).padStart(2, '0')}Z`,
    orderId: ORDER,
  }
}

function apply(detail: Detail, name: SseName, fields: Record<string, unknown>): Detail {
  return patchApiOrder(detail, name, { ...meta(), ...fields })
}
function stage(detail: Detail, name: string, nonce: number): Detail {
  return apply(detail, 'order.state', { stage: name, nonce })
}
const stageOf = (detail: Detail, name: string) =>
  detail?.timeline.filter((item) => item.stage === name) ?? []
const legOf = (detail: Detail, role: 'payment' | 'asset', seller: string) =>
  detail?.legs.find((leg) => leg.role === role && leg.seller.toLowerCase() === seller.toLowerCase())

function freshOpenOrder(): Order {
  return {
    orderId: ORDER,
    termsHash: null,
    buyer: null,
    seller: ZERO,
    paymentChainId: null,
    assetChainId: null,
    paymentToken: null,
    paymentAmount: null,
    assetToken: null,
    assetAmount: null,
    deadline: '2000000000',
    status: 'open',
    settleRequested: false,
    refundRequested: false,
    paymentSeen: false,
    assetSeen: false,
    paymentClosed: false,
    assetClosed: false,
    winner: null,
    assetLockCount: 0,
    nonce: 0,
    paymentRequestNonce: 0,
    assetRequestNonce: 0,
    protocolViolation: null,
    refundReason: null,
    expired: false,
    createdAt: '2026-01-01T00:00:00Z',
    updatedAt: '2026-01-01T00:00:00Z',
    legs: [],
    timeline: [],
  }
}

test(
  'H3g: UI fold keeps the winner asset leg LOCKED when the race loser is refunded before settlement',
  () => {
    let detail: Detail = freshOpenOrder()

    detail = stage(detail, 'CREATED', 0)
    assert.equal(detail?.status, 'open')

    detail = apply(detail, 'lock.payment', {
      depositor: BUYER,
      counterparty: ZERO,
      token: PAYMENT_TOKEN,
      amount: '100',
      termsHash: TERMS,
      deadline: '2000000000',
      chainId: CHAIN_ID,
      txHash: nextHash(),
    })
    assert.equal(detail?.paymentSeen, true)

    detail = apply(detail, 'lock.asset', {
      seller: SELLER_A,
      counterparty: BUYER,
      token: ASSET_TOKEN,
      amount: '1',
      termsHash: TERMS,
      deadline: '2000000000',
      chainId: CHAIN_ID,
      txHash: nextHash(),
    })
    assert.equal(detail?.winner, SELLER_A, 'the first asset lock establishes the winner on a fresh open order')

    detail = apply(detail, 'lock.asset', {
      seller: SELLER_B,
      counterparty: BUYER,
      token: ASSET_TOKEN,
      amount: '1',
      termsHash: TERMS,
      deadline: '2000000000',
      chainId: CHAIN_ID,
      txHash: nextHash(),
    })
    assert.equal(detail?.winner, SELLER_A, 'the race loser never replaces the winner')
    assert.equal(detail?.assetLockCount, 2)

    detail = apply(detail, 'order.state', { stage: 'RACE_LOSER_REFUND', nonce: 3, depositor: SELLER_B })
    detail = apply(detail, 'terminal.refund', {
      leg: 'asset',
      depositor: SELLER_B,
      amount: '1',
      nonce: 3,
      chainId: CHAIN_ID,
      txHash: nextHash(),
    })
    const loserRefund = stageOf(detail, 'terminal.refund').find(
      (item) => item.payload.leg === 'asset',
    )
    assert.equal(loserRefund?.payload.raceLoser, true, 'the refund is recognised as leg-level race-loser evidence')

    detail = stage(detail, 'SETTLE_REQUESTED', 4)
    detail = apply(detail, 'terminal.release', {
      leg: 'payment',
      recipient: SELLER_A,
      amount: '100',
      nonce: 4,
      chainId: CHAIN_ID,
      txHash: nextHash(),
    })

    assert.equal(detail?.assetClosed, false, 'the loser refund must not close the winner asset leg')
    assert.equal(detail?.paymentClosed, true)
    assert.equal(legOf(detail, 'asset', SELLER_A)?.state, 'locked')
    assert.equal(legOf(detail, 'asset', SELLER_B)?.state, 'refunded')
    assert.equal(detail?.status, 'settling', 'payment alone must not settle while the winner asset is locked')
    assert.notEqual(detail?.status, 'settled', 'no premature settled status')
    assert.equal(stageOf(detail, 'order.settled').length, 0, 'no premature settled frame')
    assert.equal(detail?.refundRequested, false, 'a leg-level race refund is not an order-level refund decision')
    assert.equal(detail?.winner, SELLER_A)

    detail = apply(detail, 'terminal.release', {
      leg: 'asset',
      recipient: BUYER,
      amount: '1',
      nonce: 4,
      chainId: CHAIN_ID,
      txHash: nextHash(),
    })

    assert.equal(detail?.assetClosed, true, 'only the winner asset release closes the asset leg')
    assert.equal(detail?.status, 'settled')
    assert.equal(legOf(detail, 'asset', SELLER_A)?.state, 'released')
    assert.equal(legOf(detail, 'asset', SELLER_B)?.state, 'refunded', 'the loser stays refunded')
  },
)
