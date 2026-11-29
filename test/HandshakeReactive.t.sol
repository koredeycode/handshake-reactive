// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Test} from "forge-std/Test.sol";
import {IReactive} from "@reactive/src/interfaces/IReactive.sol";
import {HandshakeReactive} from "../src/HandshakeReactive.sol";
import {MockSystemContract} from "./Mocks.sol";

contract HandshakeReactiveTest is Test {
    address constant SYSTEM = 0x8888888888888888888888888888888888888888;
    address constant LEGACY_SYSTEM = 0x0000000000000000000000000000000000fffFfF;

    uint256 constant BASE_CHAIN = 84532;
    uint256 constant UNICHAIN_CHAIN = 1301;
    uint256 constant SEPOLIA_CHAIN = 11155111;

    // Six distinct escrows: one payment + one asset per registered chain.
    address constant BASE_ESCROW = address(0xE5B); // base payment (the default payment leg)
    address constant BASE_ASSET_ESCROW = address(0xE5B2);
    address constant UNICHAIN_PAYMENT_ESCROW = address(0xE5A2);
    address constant UNICHAIN_ESCROW = address(0xE5A); // unichain asset (the default asset leg)
    address constant SEPOLIA_PAYMENT_ESCROW = address(0xE5E1);
    address constant SEPOLIA_ASSET_ESCROW = address(0xE5E2);

    // Fresh escrows for the venue-replacement tests (two distinct chains at once).
    address constant NEW_PAYMENT_ESCROW = address(0xE5C1);
    address constant NEW_ASSET_ESCROW = address(0xE5C2);
    address constant NEW_PAYMENT_ESCROW_2 = address(0xE5C3);
    address constant NEW_ASSET_ESCROW_2 = address(0xE5C4);

    address constant BUYER = address(0xB0B);
    address constant SELLER = address(0x51E);
    address constant SELLER_TWO = address(0x520);
    address constant STRANGER = address(0xD00D);

    address constant PAYMENT_TOKEN = address(0x1111);
    address constant ASSET_TOKEN = address(0x2222);

    uint256 constant PAYMENT_AMOUNT = 100e6;
    uint256 constant ASSET_AMOUNT = 1e18;

    uint256 constant PAYMENT_LOCKED_TOPIC =
        uint256(keccak256("PaymentLocked(bytes32,address,address,address,uint256,bytes32,uint256)"));
    uint256 constant ASSET_LOCKED_TOPIC =
        uint256(keccak256("AssetLocked(bytes32,address,address,address,uint256,bytes32,uint256)"));
    uint256 constant PAYMENT_RELEASED_TOPIC = uint256(keccak256("PaymentReleased(bytes32,address,uint256,uint64)"));
    uint256 constant ASSET_RELEASED_TOPIC = uint256(keccak256("AssetReleased(bytes32,address,uint256,uint64)"));
    uint256 constant PAYMENT_REFUNDED_TOPIC = uint256(keccak256("PaymentRefunded(bytes32,address,uint256,uint64)"));
    uint256 constant ASSET_REFUNDED_TOPIC = uint256(keccak256("AssetRefunded(bytes32,address,uint256,uint64)"));
    // Cron100 topic0 emitted by the legacy system contract 0x000...fffFfF. react()
    // sweeps on this topic only. The old Cron10 topic is retained as a negative case.
    uint256 constant CRON100_TOPIC =
        0xb49937fb8970e19fd46d48f7e3fb00d659deac0347f79cd7cb542f0fc1503c70;
    uint256 constant CRON10_TOPIC_LEGACY = uint256(keccak256("Cron10(uint256)")); // 0x04463f7c...3307b687

    bytes4 constant RELEASE_PAYMENT_SELECTOR = bytes4(keccak256("release(address,bytes32,address,uint256,uint64)"));
    bytes4 constant RELEASE_ASSET_SELECTOR =
        bytes4(keccak256("release(address,bytes32,address,address,uint256,uint64)"));
    bytes4 constant REFUND_PAYMENT_SELECTOR = bytes4(keccak256("refund(address,bytes32,uint64)"));
    bytes4 constant REFUND_ASSET_SELECTOR = bytes4(keccak256("refund(address,bytes32,address,uint64)"));

    struct CallbackRecord {
        uint256 chainId;
        address recipient;
        uint64 gasLimit;
        bytes payload;
    }

    event VenueUnregistered(uint256 indexed chainId, address paymentEscrow, address assetEscrow);

    MockSystemContract sys;
    HandshakeReactive rc;
    bytes32 id;
    uint256 deadline;
    bytes32 terms;

    function setUp() public {
        vm.etch(SYSTEM, address(new MockSystemContract()).code);
        sys = MockSystemContract(payable(SYSTEM));
        rc = new HandshakeReactive{value: 1 ether}();
        rc.setVenue(BASE_CHAIN, BASE_ESCROW, BASE_ASSET_ESCROW);
        rc.setVenue(UNICHAIN_CHAIN, UNICHAIN_PAYMENT_ESCROW, UNICHAIN_ESCROW);
        rc.setVenue(SEPOLIA_CHAIN, SEPOLIA_PAYMENT_ESCROW, SEPOLIA_ASSET_ESCROW);
        _createOrder(keccak256("order-1"), 120);
        _useOrder(keccak256("order-1"));
    }

    // ------------------------------------------------------------------- helpers

    function _createOrderWith(
        bytes32 orderId_,
        address seller_,
        address paymentToken_,
        uint256 paymentAmount_,
        uint256 paymentChainId_,
        address paymentEscrow_,
        address assetToken_,
        uint256 assetAmount_,
        uint256 assetChainId_,
        address assetEscrow_,
        uint256 duration_
    ) internal {
        vm.prank(BUYER);
        rc.createOrder(
            orderId_,
            seller_,
            paymentToken_,
            paymentAmount_,
            paymentChainId_,
            paymentEscrow_,
            assetToken_,
            assetAmount_,
            assetChainId_,
            assetEscrow_,
            duration_
        );
    }

    function _createOrderAt(
        bytes32 orderId_,
        address seller_,
        uint256 paymentChainId_,
        address paymentEscrow_,
        uint256 assetChainId_,
        address assetEscrow_,
        uint256 duration_
    ) internal {
        _createOrderWith(
            orderId_,
            seller_,
            PAYMENT_TOKEN,
            PAYMENT_AMOUNT,
            paymentChainId_,
            paymentEscrow_,
            ASSET_TOKEN,
            ASSET_AMOUNT,
            assetChainId_,
            assetEscrow_,
            duration_
        );
    }

    /// @dev The default order: payment on Base, asset on Unichain.
    function _createOrder(bytes32 orderId_, uint256 duration_) internal {
        _createOrderAt(orderId_, SELLER, BASE_CHAIN, BASE_ESCROW, UNICHAIN_CHAIN, UNICHAIN_ESCROW, duration_);
    }

    function _useOrder(bytes32 orderId_) internal {
        id = orderId_;
        HandshakeReactive.Order memory o = rc.getOrder(orderId_);
        deadline = o.deadline;
        terms = rc.termsHash(orderId_);
    }

    function _react(IReactive.LogRecord memory log_) internal {
        vm.prank(SYSTEM);
        rc.react(log_);
    }

    function _callback(uint256 index_) internal view returns (CallbackRecord memory r) {
        (r.chainId, r.recipient, r.gasLimit, r.payload) = sys.callbacks(index_);
    }

    /// @dev Strip the 4-byte selector so the ABI arguments can be decoded.
    function _args(bytes memory payload_) internal pure returns (bytes memory) {
        bytes memory out_ = new bytes(payload_.length - 4);
        for (uint256 i = 4; i < payload_.length; i++) {
            out_[i - 4] = payload_[i];
        }
        return out_;
    }

    /// @dev Build a Locked log from an explicit chain + escrow (for venue-filter tests).
    function _lockedLogFrom(
        bool payment_,
        address depositor_,
        address counterparty_,
        uint256 chainId_,
        address escrow_
    ) internal view returns (IReactive.LogRecord memory) {
        return IReactive.LogRecord({
            chainId: chainId_,
            contractAddress: escrow_,
            topic0: payment_ ? PAYMENT_LOCKED_TOPIC : ASSET_LOCKED_TOPIC,
            topic1: uint256(id),
            topic2: uint256(uint160(depositor_)),
            topic3: uint256(uint160(counterparty_)),
            data: abi.encode(
                payment_ ? PAYMENT_TOKEN : ASSET_TOKEN, payment_ ? PAYMENT_AMOUNT : ASSET_AMOUNT, terms, deadline
            ),
            blockNumber: 1,
            opCode: 4,
            blockHash: 0,
            txHash: 0,
            logIndex: 0
        });
    }

    /// @dev Locked logs follow the *order's venue*, not a hardcoded chain/escrow pair.
    function _lockedLog(bool payment_, address depositor_, address counterparty_)
        internal
        view
        returns (IReactive.LogRecord memory)
    {
        HandshakeReactive.Venue memory v = rc.getOrder(id).venue;
        return _lockedLogFrom(
            payment_,
            depositor_,
            counterparty_,
            payment_ ? v.paymentChainId : v.assetChainId,
            payment_ ? v.paymentEscrow : v.assetEscrow
        );
    }

    /// @dev Build a terminal log from an explicit chain + escrow.
    function _terminalLogFrom(
        bool payment_,
        bool release_,
        address recipient_,
        uint256 amount_,
        uint64 nonce_,
        uint256 chainId_,
        address escrow_
    ) internal view returns (IReactive.LogRecord memory) {
        return IReactive.LogRecord({
            chainId: chainId_,
            contractAddress: escrow_,
            topic0: payment_
                ? (release_ ? PAYMENT_RELEASED_TOPIC : PAYMENT_REFUNDED_TOPIC)
                : (release_ ? ASSET_RELEASED_TOPIC : ASSET_REFUNDED_TOPIC),
            topic1: uint256(id),
            topic2: uint256(uint160(recipient_)),
            topic3: 0,
            data: abi.encode(amount_, nonce_),
            blockNumber: 2,
            opCode: 3,
            blockHash: 0,
            txHash: 0,
            logIndex: 0
        });
    }

    function _terminalLog(bool payment_, bool release_, address recipient_, uint256 amount_, uint64 nonce_)
        internal
        view
        returns (IReactive.LogRecord memory)
    {
        HandshakeReactive.Venue memory v = rc.getOrder(id).venue;
        return _terminalLogFrom(
            payment_,
            release_,
            recipient_,
            amount_,
            nonce_,
            payment_ ? v.paymentChainId : v.assetChainId,
            payment_ ? v.paymentEscrow : v.assetEscrow
        );
    }

    function _cronLog() internal pure returns (IReactive.LogRecord memory) {
        return _cronLog(LEGACY_SYSTEM, CRON100_TOPIC);
    }

    function _cronLog(address contract_, uint256 topic_) internal pure returns (IReactive.LogRecord memory) {
        return IReactive.LogRecord({
            chainId: 5318007,
            contractAddress: contract_,
            topic0: topic_,
            topic1: 0,
            topic2: 0,
            topic3: 0,
            data: abi.encode(uint256(1)),
            blockNumber: 3,
            opCode: 1,
            blockHash: 0,
            txHash: 0,
            logIndex: 0
        });
    }

    function _paymentLock() internal {
        _useOrder(id);
        _react(_lockedLog(true, BUYER, SELLER));
    }

    function _assetLock() internal {
        _useOrder(id);
        _react(_lockedLog(false, SELLER, BUYER));
    }

    /// @dev Drive a named-seller order to both legs closed for the pruning tests.
    function _closeOrder(bytes32 orderId_) internal {
        _useOrder(orderId_);
        _paymentLock();
        _assetLock();
        _react(_terminalLog(true, true, SELLER, PAYMENT_AMOUNT, 1));
        _react(_terminalLog(false, true, BUYER, ASSET_AMOUNT, 1));
        assertTrue(rc.isClosed(orderId_));
    }

    /// @dev The six subscriptions a venue contributes, in the order setVenue() installs them.
    function _fillVenueExpectations(
        uint256[] memory topics_,
        uint256[] memory chains_,
        address[] memory contracts_,
        uint256 offset_,
        uint256 chainId_,
        address paymentEscrow_,
        address assetEscrow_
    ) internal pure {
        topics_[offset_] = PAYMENT_LOCKED_TOPIC;
        chains_[offset_] = chainId_;
        contracts_[offset_] = paymentEscrow_;
        topics_[offset_ + 1] = PAYMENT_RELEASED_TOPIC;
        chains_[offset_ + 1] = chainId_;
        contracts_[offset_ + 1] = paymentEscrow_;
        topics_[offset_ + 2] = PAYMENT_REFUNDED_TOPIC;
        chains_[offset_ + 2] = chainId_;
        contracts_[offset_ + 2] = paymentEscrow_;
        topics_[offset_ + 3] = ASSET_LOCKED_TOPIC;
        chains_[offset_ + 3] = chainId_;
        contracts_[offset_ + 3] = assetEscrow_;
        topics_[offset_ + 4] = ASSET_RELEASED_TOPIC;
        chains_[offset_ + 4] = chainId_;
        contracts_[offset_ + 4] = assetEscrow_;
        topics_[offset_ + 5] = ASSET_REFUNDED_TOPIC;
        chains_[offset_ + 5] = chainId_;
        contracts_[offset_ + 5] = assetEscrow_;
    }

    // ------------------------------------------------------------ order creation

    function testCreateOrderStoresBuyerTermsAndDeadline() public {
        _useOrder(keccak256("order-1"));
        HandshakeReactive.Order memory o = rc.getOrder(id);
        assertEq(o.buyer, BUYER);
        assertEq(o.seller, SELLER);
        assertEq(o.paymentToken, PAYMENT_TOKEN);
        assertEq(o.paymentAmount, PAYMENT_AMOUNT);
        assertEq(o.assetToken, ASSET_TOKEN);
        assertEq(o.assetAmount, ASSET_AMOUNT);
        assertEq(o.deadline, block.timestamp + 120);
        assertEq(o.venue.paymentChainId, BASE_CHAIN);
        assertEq(o.venue.paymentEscrow, BASE_ESCROW);
        assertEq(o.venue.assetChainId, UNICHAIN_CHAIN);
        assertEq(o.venue.assetEscrow, UNICHAIN_ESCROW);
        assertEq(rc.orderCount(), 1);
        assertEq(rc.orderIds(0), id);
        assertEq(o.nonce, 0);
        assertFalse(o.paymentClosed);
        assertFalse(o.assetClosed);
    }

    function testCreateOrderValidations() public {
        bytes32 duplicate = keccak256("order-1");
        vm.expectRevert(abi.encodeWithSignature("DuplicateOrder()"));
        _createOrder(duplicate, 120);

        vm.expectRevert(abi.encodeWithSignature("ZeroAmount()"));
        _createOrderWith(
            keccak256("zero"), SELLER, PAYMENT_TOKEN, 0, BASE_CHAIN, BASE_ESCROW, ASSET_TOKEN, ASSET_AMOUNT,
            UNICHAIN_CHAIN, UNICHAIN_ESCROW, 120
        );

        vm.expectRevert(abi.encodeWithSignature("ZeroAmount()"));
        _createOrderWith(
            keccak256("zero-asset"), SELLER, PAYMENT_TOKEN, PAYMENT_AMOUNT, BASE_CHAIN, BASE_ESCROW, ASSET_TOKEN, 0,
            UNICHAIN_CHAIN, UNICHAIN_ESCROW, 120
        );

        vm.expectRevert(abi.encodeWithSignature("InvalidToken()"));
        _createOrderWith(
            keccak256("bad-token"), SELLER, address(0), PAYMENT_AMOUNT, BASE_CHAIN, BASE_ESCROW, ASSET_TOKEN,
            ASSET_AMOUNT, UNICHAIN_CHAIN, UNICHAIN_ESCROW, 120
        );

        vm.expectRevert(abi.encodeWithSignature("InvalidDuration()"));
        _createOrder(keccak256("short"), 29);

        vm.expectRevert(abi.encodeWithSignature("InvalidDuration()"));
        _createOrder(keccak256("long"), 31 days);

        vm.expectRevert(abi.encodeWithSignature("InvalidSeller()"));
        _createOrderAt(keccak256("self"), BUYER, BASE_CHAIN, BASE_ESCROW, UNICHAIN_CHAIN, UNICHAIN_ESCROW, 120);

        assertEq(rc.orderCount(), 1);
    }

    /// @dev F-02: the permissionless registry cannot be grown past MAX_ORDERS. The array
    ///      length is set directly in local storage (slot 2) so the test does not need to
    ///      write 10,000 orders; the assertion confirms the slot was targeted correctly.
    function testCreateOrderEnforcesMaxOrders() public {
        uint256 maxOrders = rc.MAX_ORDERS();
        vm.store(address(rc), bytes32(uint256(2)), bytes32(maxOrders));
        assertEq(rc.orderCount(), maxOrders);

        vm.expectRevert(abi.encodeWithSignature("TooManyOrders()"));
        _createOrder(keccak256("over-cap"), 120);
        assertEq(rc.orderCount(), maxOrders);
    }

    /// @dev F-02: pruning removes only closed ids, keeps open ones and their `orders`
    ///      mapping entries, and leaves _sweep() working afterwards.
    function testPruneClosedOrdersKeepsOpenOrdersAndSweepStillWorks() public {
        bytes32 liveId = keccak256("order-1");
        bytes32 closedA = keccak256("prune-a");
        bytes32 closedB = keccak256("prune-b");
        _createOrder(closedA, 120);
        _createOrder(closedB, 120);
        assertEq(rc.orderCount(), 3);
        _closeOrder(closedA);
        _closeOrder(closedB);

        vm.expectEmit(false, false, false, true);
        emit HandshakeReactive.OrdersPruned(2, 1);
        vm.prank(STRANGER); // permissionless
        rc.pruneClosedOrders(2);

        assertEq(rc.orderCount(), 1);
        assertEq(rc.orderIds(0), liveId);
        // Closed orders remain fully readable via orders[id].
        assertTrue(rc.getOrder(closedA).paymentClosed);
        assertTrue(rc.getOrder(closedA).assetClosed);
        assertEq(rc.getOrder(closedA).buyer, BUYER);
        assertEq(rc.getOrder(closedB).seller, SELLER);

        // _sweep() still reaches the remaining open order.
        _useOrder(liveId);
        _paymentLock();
        vm.warp(deadline + 1);
        sys.resetCallbacks();
        _react(_cronLog());
        assertEq(sys.callbackCount(), 1);
        assertTrue(rc.getOrder(liveId).refundRequested);
        assertEq(bytes4(_callback(0).payload), REFUND_PAYMENT_SELECTOR);
    }

    /// @dev F-02: when swap-and-pop moves the tail element, a cursor that had already
    ///      passed the tail follows it to the new slot so no open order is skipped.
    function testPruneClosedOrdersAdjustsSweepCursorAfterSwap() public {
        bytes32 closedA = keccak256("prune-cursor-swap");
        bytes32 openTail = keccak256("prune-open-tail");
        _createOrder(closedA, 120);
        _createOrder(openTail, 120);
        _closeOrder(closedA);
        // [order-1 (open, 0), closedA (1), openTail (2)]
        vm.store(address(rc), bytes32(uint256(3)), bytes32(uint256(2))); // sweepCursor = 2
        assertEq(rc.sweepCursor(), 2);

        rc.pruneClosedOrders(1);
        assertEq(rc.orderCount(), 2);
        assertEq(rc.orderIds(1), openTail);
        assertEq(rc.sweepCursor(), 1); // cursor followed the moved tail element
    }

    /// @dev P1 regression: MAX_ORDERS must not be a permanent createOrder lockout. An
    ///      empty expired order is fund-free and becomes prunable once permissionless
    ///      expire() sets refundRequested. The legitimate open order has no decision flags,
    ///      so it is never pruned. The 10,000-id registry is replicated with vm.store:
    ///      10,000 real createOrder calls exceed Foundry's per-test block gas limit. All
    ///      pruning logic runs on the contract itself. Local state only — no fork/tx.
    function testPruneExpiredEmptyOrdersUnblocksCreateOrderAtCap() public {
        uint256 cap = rc.MAX_ORDERS();
        bytes32 legitimate = keccak256("order-1"); // setUp order: no legs, no decision
        HandshakeReactive.Order memory legitBefore = rc.getOrder(legitimate);
        assertFalse(legitBefore.paymentSeen);
        assertFalse(legitBefore.assetSeen);
        assertFalse(legitBefore.refundRequested);
        assertFalse(legitBefore.invalid);

        // A real empty order that is expired by the permissionless expire() path.
        bytes32 emptyId = keccak256("cap-filler-expired-empty");
        _createOrder(emptyId, 30); // MIN_DURATION
        _useOrder(emptyId);
        vm.warp(deadline + 1);
        vm.prank(STRANGER);
        rc.expire(id);
        HandshakeReactive.Order memory filler = rc.getOrder(emptyId);
        assertTrue(filler.refundRequested);
        assertFalse(filler.paymentSeen);
        assertFalse(filler.assetSeen);

        // Fill the registry to the cap: index 0 stays the legitimate order, every
        // other slot points at the expired empty order. Slot 2 holds _orderIds.length;
        // dynamic-array elements start at keccak256(abi.encode(uint256(2))).
        bytes32 arrayBase = keccak256(abi.encode(uint256(2)));
        for (uint256 i = 1; i < cap; i++) {
            vm.store(address(rc), bytes32(uint256(arrayBase) + i), bytes32(uint256(emptyId)));
        }
        vm.store(address(rc), bytes32(uint256(2)), bytes32(cap));
        assertEq(rc.orderCount(), cap);
        assertEq(rc.orderIds(0), legitimate);
        assertEq(rc.orderIds(cap - 1), emptyId);

        // The cap still blocks new orders until pruning.
        vm.expectRevert(abi.encodeWithSignature("TooManyOrders()"));
        _createOrder(keccak256("blocked-at-cap"), 120);

        vm.prank(STRANGER); // permissionless
        rc.pruneClosedOrders(cap);
        assertEq(rc.orderCount(), 1);
        assertEq(rc.orderIds(0), legitimate);
        assertEq(rc.getOrder(legitimate).buyer, BUYER);
        assertFalse(rc.getOrder(legitimate).refundRequested);

        // Registry has capacity again; the pruned order is still readable.
        assertEq(rc.getOrder(emptyId).buyer, BUYER);
        _createOrder(keccak256("after-prune"), 120);
        assertEq(rc.orderCount(), 2);
    }

    /// @dev Pruning only removes the sweep index entry: orders[id] survives, so a late
    ///      lock on a pruned empty order is still refunded rather than stranding funds.
    function testPrunedExpiredEmptyOrderStillRefundsLateLock() public {
        bytes32 emptyId = keccak256("pruned-late-lock");
        _createOrder(emptyId, 30);
        _useOrder(emptyId);
        vm.warp(deadline + 1);
        rc.expire(id);
        assertTrue(rc.getOrder(emptyId).refundRequested);

        rc.pruneClosedOrders(10);
        assertEq(rc.orderCount(), 1); // only the setUp order remains in the index
        assertEq(rc.getOrder(emptyId).buyer, BUYER); // mapping entry intact

        sys.resetCallbacks();
        _react(_lockedLog(true, BUYER, SELLER)); // late payment lock
        assertEq(sys.callbackCount(), 1);
        assertEq(bytes4(_callback(0).payload), REFUND_PAYMENT_SELECTOR);
        assertTrue(rc.getOrder(emptyId).paymentRefundRequested);
    }

    // ------------------------------------------------------- H2: one-leg refund pruning
    // A single seen-and-refunded leg is fund-free. It must not occupy _orderIds forever,
    // otherwise MAX_ORDERS becomes a permanent createOrder brick. All fixtures here are
    // local Foundry logs/storage — no fork, broadcast or transaction.

    /// @dev The primary stranded flow: payment locked, seller never locked, cron refunds
    ///      the payment leg. assetSeen stays false, so assetClosed can never become true.
    function testPrunePaymentOnlyExpiryRefund() public {
        bytes32 oneLeg = keccak256("prune-payment-only-refund");
        bytes32 openControl = id; // setUp order: never touched, must stay in the index
        _createOrder(oneLeg, 120);
        _useOrder(oneLeg);
        _paymentLock();
        vm.warp(deadline + 1);
        _react(_cronLog());

        HandshakeReactive.Order memory beforeTerminal = rc.getOrder(oneLeg);
        assertTrue(beforeTerminal.refundRequested);
        assertTrue(beforeTerminal.paymentRefundRequested);
        assertFalse(beforeTerminal.assetSeen);
        assertEq(rc.orderCount(), 2);

        _react(_terminalLog(true, false, BUYER, PAYMENT_AMOUNT, 1));
        HandshakeReactive.Order memory o = rc.getOrder(oneLeg);
        assertTrue(o.paymentClosed);
        assertFalse(o.assetClosed);
        assertFalse(o.assetSeen);

        rc.pruneClosedOrders(100);
        assertEq(rc.orderCount(), 1);
        assertEq(rc.orderIds(0), openControl);
        assertEq(rc.getOrder(oneLeg).buyer, BUYER); // mapping entry survives
    }

    /// @dev Asset-only mirror: the seller locks first, the buyer never does, and the
    ///      asset leg is refunded at expiry. paymentSeen stays false.
    function testPruneAssetOnlyExpiryRefund() public {
        bytes32 oneLeg = keccak256("prune-asset-only-refund");
        _createOrder(oneLeg, 120);
        _useOrder(oneLeg);
        _assetLock(); // winner = SELLER, assetSeen = true
        vm.warp(deadline + 1);
        _react(_cronLog());

        HandshakeReactive.Order memory beforeTerminal = rc.getOrder(oneLeg);
        assertTrue(beforeTerminal.refundRequested);
        assertTrue(beforeTerminal.assetRefundRequested);
        assertFalse(beforeTerminal.paymentSeen);
        assertEq(rc.orderCount(), 2);

        _react(_terminalLog(false, false, SELLER, ASSET_AMOUNT, 1));
        HandshakeReactive.Order memory o = rc.getOrder(oneLeg);
        assertTrue(o.assetClosed);
        assertFalse(o.paymentClosed);
        assertFalse(o.paymentSeen);

        rc.pruneClosedOrders(100);
        assertEq(rc.orderCount(), 1);
        assertEq(rc.getOrder(oneLeg).seller, SELLER);
    }

    /// @dev Invalid terms on a single seen leg: paymentSeen + refundRequested + invalid,
    ///      asset never seen. The payment refund closes the only seen leg.
    function testPruneInvalidTermsOneLegRefund() public {
        bytes32 badTerms = keccak256("prune-invalid-one-leg");
        _createOrder(badTerms, 120);
        _useOrder(badTerms);
        IReactive.LogRecord memory badLog = _lockedLog(true, BUYER, SELLER);
        badLog.data = abi.encode(PAYMENT_TOKEN, PAYMENT_AMOUNT, bytes32("wrong-terms"), deadline);
        _react(badLog);

        HandshakeReactive.Order memory o = rc.getOrder(badTerms);
        assertTrue(o.invalid);
        assertTrue(o.refundRequested);
        assertTrue(o.paymentSeen);
        assertFalse(o.assetSeen);
        assertEq(sys.callbackCount(), 1);
        assertEq(bytes4(_callback(0).payload), REFUND_PAYMENT_SELECTOR);

        _react(_terminalLog(true, false, BUYER, PAYMENT_AMOUNT, 1));
        assertTrue(rc.getOrder(badTerms).paymentClosed);

        rc.pruneClosedOrders(100);
        assertEq(rc.orderCount(), 1);
    }

    /// @dev Cancellation of an open order after the buyer's payment was seen and refunded.
    function testPruneCancelledOpenOrderAfterPaymentRefund() public {
        bytes32 cancelled = keccak256("prune-cancelled-payment-refund");
        _createOpenOrder(cancelled, 120);
        _useOrder(cancelled);
        _openPaymentLock();
        vm.prank(BUYER);
        rc.cancelOrder(cancelled);
        assertTrue(rc.getOrder(cancelled).invalid);
        assertTrue(rc.getOrder(cancelled).refundRequested);

        _react(_terminalLog(true, false, BUYER, PAYMENT_AMOUNT, 1));
        HandshakeReactive.Order memory o = rc.getOrder(cancelled);
        assertTrue(o.paymentClosed);
        assertFalse(o.assetSeen);
        assertEq(o.winner, address(0)); // the open order was never matched

        rc.pruneClosedOrders(100);
        assertEq(rc.orderCount(), 1);
    }

    /// @dev Only fund-free terminal orders may go: open, in-flight, and refund-pending
    ///      orders with an unclosed seen leg must all survive a pruning pass.
    function testPruneNeverRemovesOpenOrInFlightOrders() public {
        bytes32 openNoDecision = id; // setUp order: no legs, no decision
        bytes32 cancelledEmpty = keccak256("prune-cancelled-empty");
        bytes32 inFlight = keccak256("prune-in-flight");
        bytes32 refundPending = keccak256("prune-refund-pending");

        _createOpenOrder(cancelledEmpty, 120);
        _useOrder(cancelledEmpty);
        vm.prank(BUYER);
        rc.cancelOrder(cancelledEmpty); // refundRequested, but no leg ever seen

        _createOrder(inFlight, 120);
        _useOrder(inFlight);
        _paymentLock();
        _assetLock(); // settleRequested, both legs locked but not closed

        _createOrder(refundPending, 120);
        _useOrder(refundPending);
        IReactive.LogRecord memory badLog = _lockedLog(true, BUYER, SELLER);
        badLog.data = abi.encode(PAYMENT_TOKEN, PAYMENT_AMOUNT, bytes32("wrong-terms"), deadline);
        _react(badLog); // paymentSeen + refundRequested, still unclosed

        uint256 before = rc.orderCount();
        assertEq(before, 4);
        rc.pruneClosedOrders(100);
        assertEq(rc.orderCount(), before);
        assertEq(rc.getOrder(openNoDecision).buyer, BUYER);
        assertTrue(rc.getOrder(cancelledEmpty).refundRequested);
        assertTrue(rc.getOrder(inFlight).settleRequested);
        assertTrue(rc.getOrder(refundPending).paymentSeen);
        assertFalse(rc.getOrder(refundPending).paymentClosed);

        // A genuinely closed order is removed from the same mixed index.
        bytes32 closed = keccak256("prune-mixed-closed");
        _createOrder(closed, 120);
        _closeOrder(closed);
        rc.pruneClosedOrders(100);
        assertEq(rc.orderCount(), before);
        assertFalse(rc.isClosed(openNoDecision));
        assertTrue(rc.isClosed(closed)); // still readable via orders[id]
        assertEq(rc.getOrder(closed).buyer, BUYER);
        // Four old ids remain: find them by scanning the compacted index.
        uint256 remainingClosed;
        for (uint256 i = 0; i < rc.orderCount(); i++) {
            bytes32 indexed_ = rc.orderIds(i);
            if (rc.isClosed(indexed_)) remainingClosed += 1;
        }
        assertEq(remainingClosed, 0);
    }

    // --------------------------------------------------------------- subscriptions

    function testSetVenueOwnerOnlyAndInstallsNineteenSubscriptions() public view {
        (address paymentEscrow, address assetEscrow, bool registered) = rc.venue(BASE_CHAIN);
        assertEq(paymentEscrow, BASE_ESCROW);
        assertEq(assetEscrow, BASE_ASSET_ESCROW);
        assertTrue(registered);
        (paymentEscrow, assetEscrow, registered) = rc.venue(UNICHAIN_CHAIN);
        assertEq(paymentEscrow, UNICHAIN_PAYMENT_ESCROW);
        assertEq(assetEscrow, UNICHAIN_ESCROW);
        assertTrue(registered);
        (paymentEscrow, assetEscrow, registered) = rc.venue(SEPOLIA_CHAIN);
        assertEq(paymentEscrow, SEPOLIA_PAYMENT_ESCROW);
        assertEq(assetEscrow, SEPOLIA_ASSET_ESCROW);
        assertTrue(registered);

        uint256[] memory chains = rc.registeredChainIds();
        assertEq(chains.length, 3);
        assertEq(chains[0], BASE_CHAIN);
        assertEq(chains[1], UNICHAIN_CHAIN);
        assertEq(chains[2], SEPOLIA_CHAIN);
        assertTrue(rc.cronSubscribed());
        assertEq(rc.subscriptionCount(), 19);
        assertEq(sys.subscriptionCount(), 19);

        uint256[] memory expectedTopics = new uint256[](19);
        uint256[] memory expectedChains = new uint256[](19);
        address[] memory expectedContracts = new address[](19);

        _fillVenueExpectations(expectedTopics, expectedChains, expectedContracts, 0, BASE_CHAIN, BASE_ESCROW, BASE_ASSET_ESCROW);
        // Cron is installed once, immediately after the first venue.
        expectedTopics[6] = CRON100_TOPIC;
        expectedChains[6] = block.chainid;
        expectedContracts[6] = LEGACY_SYSTEM;
        _fillVenueExpectations(
            expectedTopics, expectedChains, expectedContracts, 7, UNICHAIN_CHAIN, UNICHAIN_PAYMENT_ESCROW, UNICHAIN_ESCROW
        );
        _fillVenueExpectations(
            expectedTopics, expectedChains, expectedContracts, 13, SEPOLIA_CHAIN, SEPOLIA_PAYMENT_ESCROW,
            SEPOLIA_ASSET_ESCROW
        );

        for (uint256 i = 0; i < 19; i++) {
            (uint256 chain, address contract_, uint256 topic0, uint256 t1, uint256 t2, uint256 t3) =
                sys.subscriptions(i);
            assertEq(topic0, expectedTopics[i]);
            assertEq(chain, expectedChains[i]);
            assertEq(contract_, expectedContracts[i]);
            assertEq(t1, 0xa65f96fc951c35ead38878e0f0b7a3c744a6f5ccc1476b313353ce31712313ad);
            assertEq(t2, t1);
            assertEq(t3, t1);
        }
    }

    function testNonOwnerCannotChangeVenuesOrUnsubscribe() public {
        vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", STRANGER));
        vm.prank(STRANGER);
        rc.setVenue(BASE_CHAIN, STRANGER, STRANGER);

        vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", STRANGER));
        vm.prank(STRANGER);
        rc.unsubscribeAll();
    }

    function testSetVenueRejectsMainnetChainIds() public {
        vm.expectRevert(abi.encodeWithSignature("InvalidVenue()"));
        rc.setVenue(1, BASE_ESCROW, BASE_ASSET_ESCROW);
        vm.expectRevert(abi.encodeWithSignature("InvalidVenue()"));
        rc.setVenue(11155110, SEPOLIA_PAYMENT_ESCROW, SEPOLIA_ASSET_ESCROW);
        assertEq(sys.subscriptionCount(), 19);
    }

    function testSetVenueRejectsInvalidEscrowConfigurations() public {
        vm.expectRevert(abi.encodeWithSignature("InvalidVenue()"));
        rc.setVenue(BASE_CHAIN, address(0), BASE_ASSET_ESCROW);

        vm.expectRevert(abi.encodeWithSignature("InvalidVenue()"));
        rc.setVenue(BASE_CHAIN, BASE_ESCROW, address(0));

        vm.expectRevert(abi.encodeWithSignature("InvalidVenue()"));
        rc.setVenue(BASE_CHAIN, BASE_ESCROW, BASE_ESCROW);

        // An escrow already registered for another chain cannot be reused.
        vm.expectRevert(abi.encodeWithSignature("InvalidVenue()"));
        rc.setVenue(SEPOLIA_CHAIN, BASE_ESCROW, SEPOLIA_ASSET_ESCROW);

        // An asset escrow cannot be re-registered as a payment escrow.
        vm.expectRevert(abi.encodeWithSignature("InvalidVenue()"));
        rc.setVenue(BASE_CHAIN, BASE_ASSET_ESCROW, NEW_PAYMENT_ESCROW);

        assertEq(sys.subscriptionCount(), 19);
        assertEq(rc.registeredChainIds().length, 3);
    }

    function testReplaceVenueRejectedWhileOrderInFlight() public {
        // setUp created an active order on Base -> Unichain. Replacing either
        // venue now strands that order because react() validates live escrow meta.
        vm.expectRevert(abi.encodeWithSignature("VenueInUse()"));
        rc.setVenue(BASE_CHAIN, NEW_PAYMENT_ESCROW, NEW_ASSET_ESCROW);
        vm.expectRevert(abi.encodeWithSignature("VenueInUse()"));
        rc.setVenue(UNICHAIN_CHAIN, NEW_PAYMENT_ESCROW, NEW_ASSET_ESCROW);
        // A chain with no in-flight orders can still be replaced.
        rc.setVenue(SEPOLIA_CHAIN, NEW_PAYMENT_ESCROW, NEW_ASSET_ESCROW);
    }

    /// @dev M2: pruning removes the id from _orderIds, but a delayed/reannounced Locked
    ///      log for that id must still find its escrow registered. The venue is therefore
    ///      frozen for a bounded grace window after pruning a not-fully-closed order.
    function testPrunedOneLegOrderFreezesVenueUntilGraceExpires() public {
        HandshakeReactive fresh = new HandshakeReactive{value: 1 ether}();
        rc = fresh;
        rc.setVenue(BASE_CHAIN, BASE_ESCROW, BASE_ASSET_ESCROW);
        rc.setVenue(UNICHAIN_CHAIN, UNICHAIN_PAYMENT_ESCROW, UNICHAIN_ESCROW);

        bytes32 oneLeg = keccak256("m2-pruned-one-leg");
        _createOrder(oneLeg, 120);
        _useOrder(oneLeg);
        _paymentLock();
        vm.warp(deadline + 1);
        _react(_cronLog());
        _react(_terminalLog(true, false, BUYER, PAYMENT_AMOUNT, 1));
        assertTrue(rc.getOrder(oneLeg).paymentClosed);
        rc.pruneClosedOrders(10);
        assertEq(rc.orderCount(), 0);

        uint256 guard = rc.venueLateLockUntil(BASE_CHAIN);
        assertGt(guard, block.timestamp);
        assertGt(rc.venueLateLockUntil(UNICHAIN_CHAIN), block.timestamp);

        vm.expectRevert(abi.encodeWithSignature("VenueInUse()"));
        rc.setVenue(BASE_CHAIN, NEW_PAYMENT_ESCROW, NEW_ASSET_ESCROW);
        vm.expectRevert(abi.encodeWithSignature("VenueInUse()"));
        rc.setVenue(UNICHAIN_CHAIN, NEW_PAYMENT_ESCROW, NEW_ASSET_ESCROW);
        vm.expectRevert(abi.encodeWithSignature("VenueInUse()"));
        rc.unsubscribeAll();

        // The delayed log still resolves against the registered venue while frozen.
        sys.resetCallbacks();
        _react(_lockedLog(true, BUYER, SELLER));
        assertEq(sys.callbackCount(), 1);
        assertEq(bytes4(_callback(0).payload), REFUND_PAYMENT_SELECTOR);

        // After the grace window the owner may replace the venue again.
        vm.warp(guard + 1);
        rc.setVenue(BASE_CHAIN, NEW_PAYMENT_ESCROW, NEW_ASSET_ESCROW);
        (address paymentEscrow,, bool registered) = rc.venue(BASE_CHAIN);
        assertEq(paymentEscrow, NEW_PAYMENT_ESCROW);
        assertTrue(registered);
    }

    /// @dev M2: even a both-closed order can still receive a late race-loser asset lock
    ///      before its deadline, so pruning it must freeze BOTH venues through the grace
    ///      window exactly like a one-leg order. Unsubscribe/replacement is only allowed
    ///      after the grace. Pruning is permissionless: any caller may trigger this freeze.
    function testPruneBothClosedOrderFreezesVenueUntilGraceExpires() public {
        HandshakeReactive fresh = new HandshakeReactive{value: 1 ether}();
        rc = fresh;
        rc.setVenue(BASE_CHAIN, BASE_ESCROW, BASE_ASSET_ESCROW);
        rc.setVenue(UNICHAIN_CHAIN, UNICHAIN_PAYMENT_ESCROW, UNICHAIN_ESCROW);

        bytes32 closedId = keccak256("m2-both-closed");
        _createOrder(closedId, 120);
        _closeOrder(closedId);
        assertTrue(rc.isClosed(closedId));
        rc.pruneClosedOrders(10);
        assertEq(rc.orderCount(), 0);

        uint256 guard = rc.venueLateLockUntil(BASE_CHAIN);
        assertGt(guard, block.timestamp);
        assertGt(rc.venueLateLockUntil(UNICHAIN_CHAIN), block.timestamp);

        vm.expectRevert(abi.encodeWithSignature("VenueInUse()"));
        rc.setVenue(BASE_CHAIN, NEW_PAYMENT_ESCROW, NEW_ASSET_ESCROW);
        vm.expectRevert(abi.encodeWithSignature("VenueInUse()"));
        rc.setVenue(UNICHAIN_CHAIN, NEW_PAYMENT_ESCROW, NEW_ASSET_ESCROW);
        vm.expectRevert(abi.encodeWithSignature("VenueInUse()"));
        rc.unsubscribeAll();

        vm.warp(guard + 1);
        rc.setVenue(BASE_CHAIN, NEW_PAYMENT_ESCROW, NEW_ASSET_ESCROW);
        (address paymentEscrow,, bool registered) = rc.venue(BASE_CHAIN);
        assertEq(paymentEscrow, NEW_PAYMENT_ESCROW);
        assertTrue(registered);
    }

    /// @dev M2 regression: a late non-winner asset lock, made before the deadline but
    ///      delivered after a both-closed order was pruned, must still find its escrow
    ///      registered and be refunded to that seller. Before the fix the both-closed
    ///      order was pruned with zero grace, the owner could swap the asset venue, and
    ///      react() ignored the late Locked log — stranding the seller's asset.
    function testPrunedBothClosedOrderStillRefundsLateRaceLoserDuringGrace() public {
        HandshakeReactive fresh = new HandshakeReactive{value: 1 ether}();
        rc = fresh;
        rc.setVenue(BASE_CHAIN, BASE_ESCROW, BASE_ASSET_ESCROW);
        rc.setVenue(UNICHAIN_CHAIN, UNICHAIN_PAYMENT_ESCROW, UNICHAIN_ESCROW);

        bytes32 closedId = keccak256("m2-both-closed-late-loser");
        _createOrder(closedId, 120);
        _closeOrder(closedId); // winner = SELLER, both legs closed, still before deadline
        assertTrue(rc.isClosed(closedId));
        assertLt(block.timestamp, deadline);

        rc.pruneClosedOrders(10);
        assertEq(rc.orderCount(), 0);

        // The grace is active, so the owner cannot replace the asset venue and the old
        // escrow metadata survives. (Permissionless prune triggered the freeze.)
        uint256 guard = rc.venueLateLockUntil(UNICHAIN_CHAIN);
        assertGt(guard, block.timestamp);
        vm.expectRevert(abi.encodeWithSignature("VenueInUse()"));
        rc.setVenue(UNICHAIN_CHAIN, NEW_PAYMENT_ESCROW, NEW_ASSET_ESCROW);
        (, , bool oldAssetEscrowLive) = rc.escrows(UNICHAIN_ESCROW);
        assertTrue(oldAssetEscrowLive);

        // The loser locked before the deadline; its Locked log is delivered during grace.
        sys.resetCallbacks();
        _react(_lockedLog(false, SELLER_TWO, BUYER));
        assertEq(sys.callbackCount(), 1);
        assertEq(bytes4(_callback(0).payload), REFUND_ASSET_SELECTOR);
        (,, address refundedSeller, uint64 refundNonce) =
            abi.decode(_args(_callback(0).payload), (address, bytes32, address, uint64));
        assertEq(refundedSeller, SELLER_TWO);
        assertEq(refundNonce, 2);

        // The winner and the settlement path are untouched by the loser's refund.
        HandshakeReactive.Order memory o = rc.getOrder(closedId);
        assertEq(o.winner, SELLER);
        assertTrue(o.settleRequested);
        assertFalse(o.refundRequested);
        assertTrue(o.assetClosed);
    }

    /// @dev Final PR #48 finding: an UNPRUNED both-closed order can still receive a
    ///      late non-winner asset lock made before its deadline. Its escrows must stay
    ///      registered through `deadline + LATE_LOCK_GRACE_PERIOD` even though both legs
    ///      are closed and the id is still in the sweep index. The pruned-path guard
    ///      (`venueLateLockUntil`) is zero here, so the order loop must do the work.
    function testUnprunedBothClosedOrderFreezesVenueUntilDeadlineGraceExpires() public {
        HandshakeReactive fresh = new HandshakeReactive{value: 1 ether}();
        rc = fresh;
        rc.setVenue(BASE_CHAIN, BASE_ESCROW, BASE_ASSET_ESCROW);
        rc.setVenue(UNICHAIN_CHAIN, UNICHAIN_PAYMENT_ESCROW, UNICHAIN_ESCROW);

        bytes32 closedId = keccak256("unpruned-both-closed");
        _createOrder(closedId, 120);
        _closeOrder(closedId);
        assertTrue(rc.isClosed(closedId));
        assertEq(rc.orderCount(), 1); // deliberately NOT pruned
        assertEq(rc.venueLateLockUntil(BASE_CHAIN), 0);
        assertEq(rc.venueLateLockUntil(UNICHAIN_CHAIN), 0);

        uint256 windowEnd = deadline + 30 days;
        assertGt(windowEnd, block.timestamp);

        // Both venues are still in use inside the unpruned late-lock window.
        vm.expectRevert(abi.encodeWithSignature("VenueInUse()"));
        rc.setVenue(BASE_CHAIN, NEW_PAYMENT_ESCROW, NEW_ASSET_ESCROW);
        vm.expectRevert(abi.encodeWithSignature("VenueInUse()"));
        rc.setVenue(UNICHAIN_CHAIN, NEW_PAYMENT_ESCROW_2, NEW_ASSET_ESCROW_2);
        vm.expectRevert(abi.encodeWithSignature("VenueInUse()"));
        rc.unsubscribeAll();

        // After the window the owner may replace both venues again.
        vm.warp(windowEnd + 1);
        rc.setVenue(BASE_CHAIN, NEW_PAYMENT_ESCROW, NEW_ASSET_ESCROW);
        (address paymentEscrow, address assetEscrow, bool registered) = rc.venue(BASE_CHAIN);
        assertEq(paymentEscrow, NEW_PAYMENT_ESCROW);
        assertEq(assetEscrow, NEW_ASSET_ESCROW);
        assertTrue(registered);

        rc.setVenue(UNICHAIN_CHAIN, NEW_PAYMENT_ESCROW_2, NEW_ASSET_ESCROW_2);
        (paymentEscrow, assetEscrow, registered) = rc.venue(UNICHAIN_CHAIN);
        assertEq(paymentEscrow, NEW_PAYMENT_ESCROW_2);
        assertEq(assetEscrow, NEW_ASSET_ESCROW_2);
        assertTrue(registered);
    }

    /// @dev Final PR #48 finding: a failed venue swap inside the unpruned late-lock
    ///      window must leave the old asset escrow registered, so a pre-deadline lock
    ///      from a non-winner delivered later is still refunded by react().
    function testLateRaceLoserStillRefundedAfterFailedVenueSwapOnUnprunedClosedOrder() public {
        HandshakeReactive fresh = new HandshakeReactive{value: 1 ether}();
        rc = fresh;
        rc.setVenue(BASE_CHAIN, BASE_ESCROW, BASE_ASSET_ESCROW);
        rc.setVenue(UNICHAIN_CHAIN, UNICHAIN_PAYMENT_ESCROW, UNICHAIN_ESCROW);

        bytes32 closedId = keccak256("unpruned-late-loser");
        _createOrder(closedId, 120);
        _closeOrder(closedId); // winner = SELLER, both legs closed, still before deadline
        assertTrue(rc.isClosed(closedId));
        assertLt(block.timestamp, deadline);
        assertEq(rc.orderCount(), 1);

        // The swap is refused, so the old escrow metadata survives.
        vm.expectRevert(abi.encodeWithSignature("VenueInUse()"));
        rc.setVenue(UNICHAIN_CHAIN, NEW_PAYMENT_ESCROW_2, NEW_ASSET_ESCROW_2);
        (, , bool oldAssetEscrowLive) = rc.escrows(UNICHAIN_ESCROW);
        assertTrue(oldAssetEscrowLive);

        // Loser locked before the deadline; its log arrives during the active window.
        sys.resetCallbacks();
        _react(_lockedLog(false, SELLER_TWO, BUYER));
        assertEq(sys.callbackCount(), 1);
        assertEq(bytes4(_callback(0).payload), REFUND_ASSET_SELECTOR);
        (, , address refundedSeller, uint64 refundNonce) =
            abi.decode(_args(_callback(0).payload), (address, bytes32, address, uint64));
        assertEq(refundedSeller, SELLER_TWO);
        assertEq(refundNonce, 2);

        // The winner and the settlement path are untouched by the loser's refund.
        HandshakeReactive.Order memory o = rc.getOrder(closedId);
        assertEq(o.winner, SELLER);
        assertTrue(o.settleRequested);
        assertFalse(o.refundRequested);
        assertTrue(o.assetClosed);
    }

    function testReplaceVenueUnsubscribesOldAndSubscribesNew() public {
        // Fresh RC with venues but no orders so the venue is idle.
        HandshakeReactive fresh = new HandshakeReactive{value: 1 ether}();
        fresh.setVenue(BASE_CHAIN, BASE_ESCROW, BASE_ASSET_ESCROW);
        fresh.setVenue(UNICHAIN_CHAIN, UNICHAIN_PAYMENT_ESCROW, UNICHAIN_ESCROW);
        fresh.setVenue(SEPOLIA_CHAIN, SEPOLIA_PAYMENT_ESCROW, SEPOLIA_ASSET_ESCROW);
        rc = fresh;

        uint256 subscriptionsBefore = sys.subscriptionCount();
        uint256 unsubscriptionsBefore = sys.unsubscriptionCount();

        rc.setVenue(BASE_CHAIN, NEW_PAYMENT_ESCROW, NEW_ASSET_ESCROW);

        assertEq(sys.unsubscriptionCount(), unsubscriptionsBefore + 6);
        // The mock logs every subscribe call; it never prunes replaced ones.
        assertEq(sys.subscriptionCount(), subscriptionsBefore + 6);
        // The RC's net active count is unchanged: 6 removed, 6 added, cron untouched.
        assertEq(rc.subscriptionCount(), 19);
        assertTrue(rc.cronSubscribed());

        (address paymentEscrow, address assetEscrow, bool registered) = rc.venue(BASE_CHAIN);
        assertEq(paymentEscrow, NEW_PAYMENT_ESCROW);
        assertEq(assetEscrow, NEW_ASSET_ESCROW);
        assertTrue(registered);

        (uint256 chain, uint8 role, bool escrowRegistered) = rc.escrows(BASE_ESCROW);
        assertEq(chain, 0);
        assertEq(role, 0);
        assertFalse(escrowRegistered);
        (, role, escrowRegistered) = rc.escrows(BASE_ASSET_ESCROW);
        assertFalse(escrowRegistered);
        (chain, role, escrowRegistered) = rc.escrows(NEW_PAYMENT_ESCROW);
        assertEq(chain, BASE_CHAIN);
        assertEq(role, 1);
        assertTrue(escrowRegistered);
        (chain, role, escrowRegistered) = rc.escrows(NEW_ASSET_ESCROW);
        assertEq(chain, BASE_CHAIN);
        assertEq(role, 2);
        assertTrue(escrowRegistered);

        uint256[] memory oldTopics = new uint256[](6);
        oldTopics[0] = PAYMENT_LOCKED_TOPIC;
        oldTopics[1] = PAYMENT_RELEASED_TOPIC;
        oldTopics[2] = PAYMENT_REFUNDED_TOPIC;
        oldTopics[3] = ASSET_LOCKED_TOPIC;
        oldTopics[4] = ASSET_RELEASED_TOPIC;
        oldTopics[5] = ASSET_REFUNDED_TOPIC;
        for (uint256 i = 0; i < 6; i++) {
            (uint256 removedChain, address removedContract, uint256 removedTopic,,,) = sys.unsubscriptions(i);
            assertEq(removedChain, BASE_CHAIN);
            assertEq(removedTopic, oldTopics[i]);
            assertEq(removedContract, i < 3 ? BASE_ESCROW : BASE_ASSET_ESCROW);
        }
    }

    function testCreateOrderRejectsMismatchedOrUnregisteredEscrows() public {
        vm.expectRevert(abi.encodeWithSignature("InvalidVenue()"));
        _createOrderAt(
            keccak256("unregistered"), SELLER, BASE_CHAIN, STRANGER, UNICHAIN_CHAIN, UNICHAIN_ESCROW, 120
        );

        // Registered, but with the wrong role.
        vm.expectRevert(abi.encodeWithSignature("InvalidVenue()"));
        _createOrderAt(
            keccak256("payment-role"), SELLER, BASE_CHAIN, BASE_ASSET_ESCROW, UNICHAIN_CHAIN, UNICHAIN_ESCROW, 120
        );
        vm.expectRevert(abi.encodeWithSignature("InvalidVenue()"));
        _createOrderAt(
            keccak256("asset-role"), SELLER, BASE_CHAIN, BASE_ESCROW, UNICHAIN_CHAIN, UNICHAIN_PAYMENT_ESCROW, 120
        );

        // Registered with the right role, but on a different chain.
        vm.expectRevert(abi.encodeWithSignature("InvalidVenue()"));
        _createOrderAt(
            keccak256("payment-chain"), SELLER, BASE_CHAIN, UNICHAIN_PAYMENT_ESCROW, UNICHAIN_CHAIN, UNICHAIN_ESCROW, 120
        );
        vm.expectRevert(abi.encodeWithSignature("InvalidVenue()"));
        _createOrderAt(
            keccak256("asset-chain"), SELLER, BASE_CHAIN, BASE_ESCROW, UNICHAIN_CHAIN, SEPOLIA_ASSET_ESCROW, 120
        );

        // Same-chain pairs are never allowed, even with valid per-chain escrows.
        vm.expectRevert(abi.encodeWithSignature("InvalidVenue()"));
        _createOrderAt(
            keccak256("same-chain-base"), SELLER, BASE_CHAIN, BASE_ESCROW, BASE_CHAIN, BASE_ASSET_ESCROW, 120
        );
        vm.expectRevert(abi.encodeWithSignature("InvalidVenue()"));
        _createOrderAt(
            keccak256("same-chain-sepolia"), SELLER, SEPOLIA_CHAIN, SEPOLIA_PAYMENT_ESCROW, SEPOLIA_CHAIN,
            SEPOLIA_ASSET_ESCROW, 120
        );

        // Mainnet is not a venue.
        vm.expectRevert(abi.encodeWithSignature("InvalidVenue()"));
        _createOrderAt(keccak256("mainnet"), SELLER, 1, BASE_ESCROW, UNICHAIN_CHAIN, UNICHAIN_ESCROW, 120);

        assertEq(rc.orderCount(), 1);
    }

    // --------------------------------------------------------------- happy paths

    function testPaymentFirstLockRequestsTwoCallbacksInOneReact() public {
        _useOrder(id);
        _react(_lockedLog(true, BUYER, SELLER));
        assertTrue(rc.getOrder(id).paymentSeen);
        assertFalse(rc.getOrder(id).assetSeen);
        assertEq(sys.callbackCount(), 0);

        _react(_lockedLog(false, SELLER, BUYER));
        HandshakeReactive.Order memory o = rc.getOrder(id);
        assertTrue(o.paymentSeen);
        assertTrue(o.assetSeen);
        assertTrue(o.settleRequested);
        assertEq(o.nonce, 1);
        assertEq(sys.callbackCount(), 2);

        CallbackRecord memory p = _callback(0);
        assertEq(p.chainId, BASE_CHAIN);
        assertEq(p.recipient, BASE_ESCROW);
        assertEq(p.gasLimit, 500_000);
        assertEq(bytes4(p.payload), RELEASE_PAYMENT_SELECTOR);
        (address injected, bytes32 cbOrder, address recipient, uint256 amount, uint64 nonce) =
            abi.decode(_args(p.payload), (address, bytes32, address, uint256, uint64));
        assertEq(injected, address(0));
        assertEq(cbOrder, id);
        assertEq(recipient, SELLER);
        assertEq(amount, PAYMENT_AMOUNT);
        assertEq(nonce, 1);

        CallbackRecord memory a = _callback(1);
        assertEq(a.chainId, UNICHAIN_CHAIN);
        assertEq(a.recipient, UNICHAIN_ESCROW);
        assertEq(a.gasLimit, 500_000);
        assertEq(bytes4(a.payload), RELEASE_ASSET_SELECTOR);
        (address injectedA, bytes32 cbOrderA, address seller, address buyer, uint256 assetAmount, uint64 nonceA) =
            abi.decode(_args(a.payload), (address, bytes32, address, address, uint256, uint64));
        assertEq(injectedA, address(0));
        assertEq(cbOrderA, id);
        assertEq(seller, SELLER);
        assertEq(buyer, BUYER);
        assertEq(assetAmount, ASSET_AMOUNT);
        assertEq(nonceA, 1);
    }

    function testAssetFirstLockRequestsTwoCallbacksInOneReact() public {
        _useOrder(id);
        _react(_lockedLog(false, SELLER, BUYER));
        assertEq(sys.callbackCount(), 0);
        assertEq(rc.getOrder(id).winner, SELLER);

        _react(_lockedLog(true, BUYER, SELLER));
        assertTrue(rc.getOrder(id).settleRequested);
        assertEq(sys.callbackCount(), 2);
        assertEq(_callback(0).recipient, BASE_ESCROW);
        assertEq(_callback(1).recipient, UNICHAIN_ESCROW);
    }

    function testTerminalEventClosesOnlyItsOwnLeg() public {
        _paymentLock();
        _assetLock();
        assertEq(sys.callbackCount(), 2);

        _react(_terminalLog(true, true, SELLER, PAYMENT_AMOUNT, 1));
        assertTrue(rc.getOrder(id).paymentClosed);
        assertFalse(rc.getOrder(id).assetClosed);
        assertFalse(rc.isClosed(id));

        _react(_terminalLog(false, true, BUYER, ASSET_AMOUNT, 1));
        assertTrue(rc.getOrder(id).assetClosed);
        assertTrue(rc.isClosed(id));
    }

    function testStaleTerminalNonceIsIgnored() public {
        _paymentLock();
        _assetLock();
        _react(_terminalLog(true, true, SELLER, PAYMENT_AMOUNT, 0));
        assertFalse(rc.getOrder(id).paymentClosed);

        _react(_terminalLog(true, true, SELLER, PAYMENT_AMOUNT, 1));
        assertTrue(rc.getOrder(id).paymentClosed);
    }

    /// @dev F-01 regression. A permissionless retry after the cooldown bumps the global
    ///      nonce, but the per-leg floor must stay at the first requested nonce so the
    ///      escrow's terminal event from that first request can still close the leg.
    function testTerminalEventFromFirstRequestStillClosesLegAfterRetry() public {
        _paymentLock();
        _assetLock(); // settle at nonce 1; both floors = 1
        HandshakeReactive.Order memory before = rc.getOrder(id);
        assertEq(before.nonce, 1);
        assertEq(before.paymentRequestNonce, 1);
        assertEq(before.assetRequestNonce, 1);

        sys.resetCallbacks();
        vm.warp(block.timestamp + 31);
        vm.prank(STRANGER); // retry is permissionless
        rc.retry(id);
        HandshakeReactive.Order memory afterRetry = rc.getOrder(id);
        assertEq(afterRetry.nonce, 2);
        assertEq(afterRetry.paymentRequestNonce, 1); // floor not superseded
        assertEq(afterRetry.assetRequestNonce, 1);
        assertEq(sys.callbackCount(), 2);

        // Future nonce is still rejected.
        _react(_terminalLog(true, true, SELLER, PAYMENT_AMOUNT, 3));
        assertFalse(rc.getOrder(id).paymentClosed);
        // Older-than-floor nonce is still rejected.
        _react(_terminalLog(true, true, SELLER, PAYMENT_AMOUNT, 0));
        assertFalse(rc.getOrder(id).paymentClosed);

        // The delayed event emitted at the original nonce now closes the payment leg.
        _react(_terminalLog(true, true, SELLER, PAYMENT_AMOUNT, 1));
        assertTrue(rc.getOrder(id).paymentClosed);
        assertFalse(rc.getOrder(id).assetClosed);
        // The asset leg can still confirm via the retry's nonce-2 callback.
        _react(_terminalLog(false, true, BUYER, ASSET_AMOUNT, 2));
        assertTrue(rc.isClosed(id));
    }

    /// @dev F-01: a nonce below the leg's floor stays stale even when it is below the
    ///      latest global nonce. The expire -> late-lock path sets the payment floor to 2.
    function testTerminalNonceBelowLegFloorIsRejected() public {
        _createStrandedOrder(); // already past deadline, no legs seen
        vm.prank(STRANGER);
        rc.expire(id); // nonce 1, but no leg floors yet
        assertEq(rc.getOrder(id).nonce, 1);
        assertEq(rc.getOrder(id).paymentRequestNonce, 0);

        sys.resetCallbacks();
        _react(_lockedLog(true, BUYER, SELLER)); // late lock -> _refundLateLeg, nonce 2
        HandshakeReactive.Order memory o = rc.getOrder(id);
        assertEq(o.nonce, 2);
        assertEq(o.paymentRequestNonce, 2);

        // 1 < floor(2): must not close the leg.
        _react(_terminalLog(true, false, BUYER, PAYMENT_AMOUNT, 1));
        assertFalse(rc.getOrder(id).paymentClosed);

        // The floor nonce itself does close it.
        _react(_terminalLog(true, false, BUYER, PAYMENT_AMOUNT, 2));
        assertTrue(rc.getOrder(id).paymentClosed);
    }

    function testReactFromEoaReverts() public {
        _useOrder(id);
        IReactive.LogRecord memory log_ = _lockedLog(true, BUYER, SELLER);
        vm.expectRevert();
        vm.prank(STRANGER);
        rc.react(log_);
    }

    function testUnknownTopicAndUnknownOrderAreNoOps() public {
        _useOrder(id);
        IReactive.LogRecord memory log_ = _lockedLog(true, BUYER, SELLER);
        log_.topic0 = 0xdeadbeef;
        _react(log_);

        bytes32 savedId = id;
        id = keccak256("never-created");
        _react(_lockedLog(true, BUYER, SELLER));
        id = savedId;

        assertEq(sys.callbackCount(), 0);
        assertFalse(rc.getOrder(id).paymentSeen);
    }

    // ------------------------------------------------------ venue filtering in react

    function testReactIgnoresLogsFromUnregisteredEscrow() public {
        _useOrder(id);

        IReactive.LogRecord memory lockLog = _lockedLogFrom(true, BUYER, SELLER, BASE_CHAIN, STRANGER);
        _react(lockLog);
        assertEq(sys.callbackCount(), 0);
        assertFalse(rc.getOrder(id).paymentSeen);

        // An unregistered terminal source cannot close a leg either.
        _paymentLock();
        assertEq(sys.callbackCount(), 0);
        _react(_terminalLogFrom(true, true, SELLER, PAYMENT_AMOUNT, 1, BASE_CHAIN, STRANGER));
        assertFalse(rc.getOrder(id).paymentClosed);
    }

    function testReactIgnoresLogsFromDifferentRegisteredEscrow() public {
        _useOrder(id);

        // Correct role, wrong chain/escrow for this order's asset venue.
        _react(_lockedLogFrom(false, SELLER, BUYER, SEPOLIA_CHAIN, SEPOLIA_ASSET_ESCROW));
        assertFalse(rc.getOrder(id).assetSeen);
        assertEq(sys.callbackCount(), 0);

        // Correct role, but the other chain's payment escrow.
        _react(_lockedLogFrom(true, BUYER, SELLER, UNICHAIN_CHAIN, UNICHAIN_PAYMENT_ESCROW));
        assertFalse(rc.getOrder(id).paymentSeen);
        assertEq(sys.callbackCount(), 0);

        // Login from a registered escrow with the wrong role is ignored too.
        _react(_lockedLogFrom(true, BUYER, SELLER, BASE_CHAIN, BASE_ASSET_ESCROW));
        assertFalse(rc.getOrder(id).paymentSeen);

        _paymentLock();
        _react(_terminalLogFrom(true, true, SELLER, PAYMENT_AMOUNT, 1, UNICHAIN_CHAIN, UNICHAIN_PAYMENT_ESCROW));
        assertFalse(rc.getOrder(id).paymentClosed);

        // The genuine venue still works.
        _react(_lockedLog(false, SELLER, BUYER));
        assertTrue(rc.getOrder(id).settleRequested);
        assertEq(sys.callbackCount(), 2);
    }

    /// @dev Q-1 hardening: the venue chain is read from the escrow registry, not the
    ///      log. A log from the right escrow with a forged/wrong chainId is ignored by
    ///      both _handleLocked and _handleTerminal (venue checks alone would pass here).
    function testReactIgnoresLogsWhoseChainIdDoesNotMatchVenue() public {
        _useOrder(id);

        // Correct escrow and role, wrong chainId in the log: no lock seen.
        IReactive.LogRecord memory lockLog = _lockedLogFrom(true, BUYER, SELLER, UNICHAIN_CHAIN, BASE_ESCROW);
        _react(lockLog);
        assertFalse(rc.getOrder(id).paymentSeen);
        assertEq(sys.callbackCount(), 0);

        // Genuine lock, then a terminal log with a wrong chainId: leg stays open.
        _paymentLock();
        IReactive.LogRecord memory terminal =
            _terminalLogFrom(true, true, SELLER, PAYMENT_AMOUNT, 1, UNICHAIN_CHAIN, BASE_ESCROW);
        _react(terminal);
        assertFalse(rc.getOrder(id).paymentClosed);
    }

    function testNonDefaultVenuesAreUsedInCallbackChainIdAndRecipient() public {
        bytes32 sepoliaPaymentId = keccak256("venue-sepolia-payment");
        _createOrderAt(
            sepoliaPaymentId, SELLER, SEPOLIA_CHAIN, SEPOLIA_PAYMENT_ESCROW, BASE_CHAIN, BASE_ASSET_ESCROW, 120
        );
        _useOrder(sepoliaPaymentId);
        _paymentLock();
        _assetLock();

        assertEq(sys.callbackCount(), 2);
        assertEq(_callback(0).chainId, SEPOLIA_CHAIN);
        assertEq(_callback(0).recipient, SEPOLIA_PAYMENT_ESCROW);
        assertEq(_callback(1).chainId, BASE_CHAIN);
        assertEq(_callback(1).recipient, BASE_ASSET_ESCROW);
        _react(_terminalLog(true, true, SELLER, PAYMENT_AMOUNT, 1));
        _react(_terminalLog(false, true, BUYER, ASSET_AMOUNT, 1));
        assertTrue(rc.isClosed(id));

        bytes32 sepoliaAssetId = keccak256("venue-sepolia-asset");
        _createOrderAt(
            sepoliaAssetId, SELLER, BASE_CHAIN, BASE_ESCROW, SEPOLIA_CHAIN, SEPOLIA_ASSET_ESCROW, 120
        );
        _useOrder(sepoliaAssetId);
        sys.resetCallbacks();
        _paymentLock();
        _assetLock();

        assertEq(sys.callbackCount(), 2);
        assertEq(_callback(0).chainId, BASE_CHAIN);
        assertEq(_callback(0).recipient, BASE_ESCROW);
        assertEq(_callback(1).chainId, SEPOLIA_CHAIN);
        assertEq(_callback(1).recipient, SEPOLIA_ASSET_ESCROW);
        _react(_terminalLog(true, true, SELLER, PAYMENT_AMOUNT, 1));
        _react(_terminalLog(false, true, BUYER, ASSET_AMOUNT, 1));
        assertTrue(rc.isClosed(id));
    }

    // -------------------------------------------------------------- invalid terms

    function testTermsHashIncludesVenueFields() public {
        bytes32 first = keccak256("terms-venue-a");
        bytes32 second = keccak256("terms-venue-b");
        _createOrderAt(first, SELLER, BASE_CHAIN, BASE_ESCROW, UNICHAIN_CHAIN, UNICHAIN_ESCROW, 120);
        _createOrderAt(second, SELLER, BASE_CHAIN, BASE_ESCROW, SEPOLIA_CHAIN, SEPOLIA_ASSET_ESCROW, 120);

        HandshakeReactive.Order memory a = rc.getOrder(first);
        HandshakeReactive.Order memory b = rc.getOrder(second);
        assertEq(a.buyer, b.buyer);
        assertEq(a.seller, b.seller);
        assertEq(a.paymentToken, b.paymentToken);
        assertEq(a.paymentAmount, b.paymentAmount);
        assertEq(a.assetToken, b.assetToken);
        assertEq(a.assetAmount, b.assetAmount);
        assertEq(a.deadline, b.deadline); // identical terms and timing, different venue

        assertEq(
            rc.termsHash(first),
            keccak256(
                abi.encode(
                    BUYER,
                    SELLER,
                    PAYMENT_TOKEN,
                    PAYMENT_AMOUNT,
                    ASSET_TOKEN,
                    ASSET_AMOUNT,
                    a.deadline,
                    BASE_CHAIN,
                    BASE_ESCROW,
                    UNICHAIN_CHAIN,
                    UNICHAIN_ESCROW
                )
            )
        );
        assertNotEq(rc.termsHash(first), rc.termsHash(second));
    }

    function testTermsHashMismatchMarksInvalidAndRefundsBothLegs() public {
        _useOrder(id);
        _react(_lockedLog(true, BUYER, SELLER));

        IReactive.LogRecord memory assetLog = _lockedLog(false, SELLER, BUYER);
        assetLog.data = abi.encode(ASSET_TOKEN, ASSET_AMOUNT, bytes32("wrong-terms"), deadline);
        _react(assetLog);

        HandshakeReactive.Order memory o = rc.getOrder(id);
        assertTrue(o.invalid);
        assertTrue(o.refundRequested);
        assertFalse(o.settleRequested);
        assertEq(sys.callbackCount(), 2);
        assertEq(bytes4(_callback(0).payload), REFUND_PAYMENT_SELECTOR);
        assertEq(bytes4(_callback(1).payload), REFUND_ASSET_SELECTOR);
        (address injected, bytes32 cbOrder, uint64 paymentNonce) =
            abi.decode(_args(_callback(0).payload), (address, bytes32, uint64));
        assertEq(injected, address(0));
        assertEq(cbOrder, id);
        assertEq(paymentNonce, 1);
    }

    /// @dev A valid counterpart leg must never produce a release callback for a
    ///      deposit whose token/amount/terms/depositor/counterparty differ from
    ///      the order. This is the core fund-safety invariant of the token-agnostic
    ///      escrows: the RC is the only authority, so it must never get it wrong.
    /// @param mismatchedField_ 0=token, 1=amount, 2=terms, 3=depositor, 4=counterparty.
    /// @param paymentFirst_ Which leg is locked first.
    /// @param pair_ Which ordered venue the order uses.
    function testNoReleaseCallbackForMismatchedLeg(
        uint8 mismatchedField_,
        bool paymentFirst_,
        uint8 pair_
    ) public {
        mismatchedField_ = uint8(mismatchedField_ % 5);
        pair_ = uint8(pair_ % 6);

        // Fresh RC so each fuzz case starts with no other orders.
        rc = new HandshakeReactive{value: 1 ether}();
        rc.setVenue(BASE_CHAIN, BASE_ESCROW, BASE_ASSET_ESCROW);
        rc.setVenue(UNICHAIN_CHAIN, UNICHAIN_PAYMENT_ESCROW, UNICHAIN_ESCROW);
        rc.setVenue(SEPOLIA_CHAIN, SEPOLIA_PAYMENT_ESCROW, SEPOLIA_ASSET_ESCROW);

        (uint256 pChain, address pEscrow, uint256 aChain, address aEscrow) = _venueForPair(pair_);
        id = keccak256(abi.encode("invariant", mismatchedField_, paymentFirst_, pair_));
        _createOrderAt(id, SELLER, pChain, pEscrow, aChain, aEscrow, 120);
        _useOrder(id);

        IReactive.LogRecord memory bad = _lockedLog(!paymentFirst_, paymentFirst_ ? SELLER : BUYER, paymentFirst_ ? BUYER : SELLER);
        bool isPaymentLeg = !paymentFirst_;
        if (mismatchedField_ == 0) {
            bad.data = abi.encode(address(0xBEEF), isPaymentLeg ? PAYMENT_AMOUNT : ASSET_AMOUNT, terms, deadline);
        } else if (mismatchedField_ == 1) {
            bad.data = abi.encode(isPaymentLeg ? PAYMENT_TOKEN : ASSET_TOKEN, 1, terms, deadline);
        } else if (mismatchedField_ == 2) {
            bad.data = abi.encode(isPaymentLeg ? PAYMENT_TOKEN : ASSET_TOKEN, isPaymentLeg ? PAYMENT_AMOUNT : ASSET_AMOUNT, bytes32("bad"), deadline);
        } else if (mismatchedField_ == 3) {
            bad.topic2 = uint256(uint160(STRANGER));
        } else {
            bad.topic3 = uint256(uint160(STRANGER));
        }

        // First a valid leg, then the deliberately mismatched counterpart.
        IReactive.LogRecord memory good = _lockedLog(paymentFirst_, BUYER, SELLER);
        // For an asset-first order the "good" depositor is the seller.
        if (!paymentFirst_) good = _lockedLog(false, SELLER, BUYER);
        _react(good);
        _react(bad);

        assertFalse(rc.getOrder(id).settleRequested, "mismatched leg must not request settlement");
        assertTrue(rc.getOrder(id).refundRequested, "mismatched leg must enter refund path");
        for (uint256 i = 0; i < sys.callbackCount(); ++i) {
            bytes4 selector = bytes4(_callback(i).payload);
            assertNotEq(selector, RELEASE_PAYMENT_SELECTOR, "no payment release for mismatched leg");
            assertNotEq(selector, RELEASE_ASSET_SELECTOR, "no asset release for mismatched leg");
        }
    }

    function _venueForPair(uint8 pair_)
        internal
        pure
        returns (uint256 pChain, address pEscrow, uint256 aChain, address aEscrow)
    {
        if (pair_ == 0) return (BASE_CHAIN, BASE_ESCROW, UNICHAIN_CHAIN, UNICHAIN_ESCROW);
        if (pair_ == 1) return (UNICHAIN_CHAIN, UNICHAIN_PAYMENT_ESCROW, BASE_CHAIN, BASE_ASSET_ESCROW);
        if (pair_ == 2) return (BASE_CHAIN, BASE_ESCROW, SEPOLIA_CHAIN, SEPOLIA_ASSET_ESCROW);
        if (pair_ == 3) return (SEPOLIA_CHAIN, SEPOLIA_PAYMENT_ESCROW, BASE_CHAIN, BASE_ASSET_ESCROW);
        if (pair_ == 4) return (UNICHAIN_CHAIN, UNICHAIN_PAYMENT_ESCROW, SEPOLIA_CHAIN, SEPOLIA_ASSET_ESCROW);
        return (SEPOLIA_CHAIN, SEPOLIA_PAYMENT_ESCROW, UNICHAIN_CHAIN, UNICHAIN_ESCROW);
    }

    // ------------------------------------------------------- deadline / cron logic

    function testRefundAfterDeadlineViaCronAndCooldown() public {
        _useOrder(id);
        _paymentLock();
        vm.warp(deadline + 1);

        _react(_cronLog());
        assertEq(sys.callbackCount(), 1);
        assertTrue(rc.getOrder(id).refundRequested);
        assertEq(bytes4(_callback(0).payload), REFUND_PAYMENT_SELECTOR);

        // Another tick 10s later must not spam the destination proxy.
        vm.warp(block.timestamp + 10);
        _react(_cronLog());
        assertEq(sys.callbackCount(), 1);

        // After the 30s cooldown the still-open leg can be retried by cron.
        vm.warp(block.timestamp + 21);
        _react(_cronLog());
        assertEq(sys.callbackCount(), 2);
    }

    function testStrictCronFilter() public {
        _useOrder(id);
        _paymentLock();
        vm.warp(deadline + 1);

        _react(_cronLog(BASE_ESCROW, CRON100_TOPIC)); // right topic, wrong contract
        assertEq(sys.callbackCount(), 0);

        _react(_cronLog(LEGACY_SYSTEM, uint256(keccak256("Cron1(uint256)")))); // wrong topic
        assertEq(sys.callbackCount(), 0);

        assertFalse(rc.getOrder(id).refundRequested);
    }

    /// @dev A legacy Cron10 log must never drive _sweep(); only Cron100 from the legacy
    ///      system address may. All logs are delivered in-memory via the mock system
    ///      contract — this is a local Foundry test, never a broadcast or a fork.
    function testLegacyCron10LogIgnoredCron100DrivesSweep() public {
        _useOrder(id);
        _paymentLock();
        vm.warp(deadline + 1);

        // Legacy Cron10 topic from the legacy system address: ignored.
        _react(_cronLog(LEGACY_SYSTEM, CRON10_TOPIC_LEGACY));
        assertEq(sys.callbackCount(), 0);
        assertFalse(rc.getOrder(id).refundRequested);

        // Legacy Cron10 topic from a lookalike contract: also ignored.
        _react(_cronLog(BASE_ESCROW, CRON10_TOPIC_LEGACY));
        assertEq(sys.callbackCount(), 0);

        // Cron100 from the legacy system address drives the sweep and refunds the
        // already-seen payment leg.
        _react(_cronLog(LEGACY_SYSTEM, CRON100_TOPIC));
        assertEq(sys.callbackCount(), 1);
        assertTrue(rc.getOrder(id).refundRequested);
        assertEq(bytes4(_callback(0).payload), REFUND_PAYMENT_SELECTOR);
    }

    function testLateLockedAfterRefundRequestedIsRefundedImmediately() public {
        _useOrder(id);
        _paymentLock();
        vm.warp(deadline + 1);
        _react(_cronLog());
        assertEq(sys.callbackCount(), 1);

        // The payment lock log is delivered only after the refund decision.
        _react(_lockedLog(true, BUYER, SELLER));
        HandshakeReactive.Order memory o = rc.getOrder(id);
        assertEq(sys.callbackCount(), 2);
        assertEq(o.nonce, 2);
        assertTrue(o.paymentRefundRequested);
        assertFalse(o.settleRequested);
        assertEq(bytes4(_callback(1).payload), REFUND_PAYMENT_SELECTOR);
        (address injected, bytes32 cbOrder, uint64 nonce) =
            abi.decode(_args(_callback(1).payload), (address, bytes32, uint64));
        assertEq(injected, address(0));
        assertEq(cbOrder, id);
        assertEq(nonce, 2);
    }

    function testLateAssetLockedAfterRefundRequestedRefundsOnlyThatDepositor() public {
        _useOrder(id);
        _paymentLock();
        vm.warp(deadline + 1);
        _react(_cronLog()); // refund decision made for the already-seen payment leg
        HandshakeReactive.Order memory before = rc.getOrder(id);
        assertTrue(before.refundRequested);
        assertFalse(before.settleRequested);
        assertEq(sys.callbackCount(), 1);

        // The asset Locked log is delivered only after refundRequested is already true.
        // It must produce a single-leg refund to its depositor, never a settlement.
        _react(_lockedLog(false, SELLER, BUYER));
        HandshakeReactive.Order memory o = rc.getOrder(id);
        assertEq(sys.callbackCount(), 2);
        assertEq(o.nonce, 2);
        assertTrue(o.refundRequested);
        assertFalse(o.settleRequested);

        CallbackRecord memory a = _callback(1);
        assertEq(a.chainId, UNICHAIN_CHAIN);
        assertEq(a.recipient, UNICHAIN_ESCROW);
        assertEq(a.gasLimit, 500_000);
        assertEq(bytes4(a.payload), REFUND_ASSET_SELECTOR);
        (address injected, bytes32 cbOrder, address depositor, uint64 nonce) =
            abi.decode(_args(a.payload), (address, bytes32, address, uint64));
        assertEq(injected, address(0));
        assertEq(cbOrder, id);
        assertEq(depositor, SELLER);
        assertEq(nonce, 2);

        // The payment leg's request state and its earlier refund callback are untouched.
        assertEq(o.paymentRequestNonce, before.paymentRequestNonce);
        assertEq(o.paymentRefundRequested, before.paymentRefundRequested);
        assertEq(bytes4(_callback(0).payload), REFUND_PAYMENT_SELECTOR);
    }

    function testBothLockedButSecondEventLateRoutesToRefund() public {
        _useOrder(id);
        _paymentLock();
        vm.warp(deadline + 1);
        _react(_lockedLog(false, SELLER, BUYER));

        HandshakeReactive.Order memory o = rc.getOrder(id);
        assertTrue(o.refundRequested);
        assertFalse(o.settleRequested);
        assertEq(sys.callbackCount(), 2);
        assertEq(bytes4(_callback(0).payload), REFUND_PAYMENT_SELECTOR);
        assertEq(bytes4(_callback(1).payload), REFUND_ASSET_SELECTOR);
    }

    function testCronSweepProcessesAtMostEightOrdersPerTick() public {
        _useOrder(id);
        for (uint256 i = 2; i <= 13; i++) {
            bytes32 newId = keccak256(abi.encodePacked("order", i));
            _createOrder(newId, 120);
        }
        assertEq(rc.orderCount(), 13);
        vm.warp(block.timestamp + 121);

        _react(_cronLog());
        assertLe(sys.callbackCount(), 16); // 8 orders x 2 legs max
        assertEq(rc.sweepCursor(), 8);
    }

    // --------------------------------------------------------------- retry paths

    function testRetryReleaseModeOnlyOpenLeg() public {
        _paymentLock();
        _assetLock();
        _react(_terminalLog(true, true, SELLER, PAYMENT_AMOUNT, 1));
        assertTrue(rc.getOrder(id).paymentClosed);
        assertFalse(rc.getOrder(id).assetClosed);

        vm.warp(block.timestamp + 31);
        vm.prank(STRANGER); // retry is permissionless
        rc.retry(id);

        assertEq(sys.callbackCount(), 3);
        assertEq(_callback(2).recipient, UNICHAIN_ESCROW);
        assertEq(bytes4(_callback(2).payload), RELEASE_ASSET_SELECTOR);
        (,,,,, uint64 nonce) =
            abi.decode(_args(_callback(2).payload), (address, bytes32, address, address, uint256, uint64));
        assertEq(nonce, 2);
        assertTrue(rc.getOrder(id).paymentClosed);

        _react(_terminalLog(false, true, BUYER, ASSET_AMOUNT, 2));
        assertTrue(rc.isClosed(id));
        sys.resetCallbacks();
        vm.warp(block.timestamp + 31);
        rc.retry(id);
        assertEq(sys.callbackCount(), 0); // terminal order: no-op
    }

    function testRetryRefundMode() public {
        _paymentLock();
        vm.warp(deadline + 1);
        _react(_cronLog());
        assertEq(sys.callbackCount(), 1);

        vm.warp(block.timestamp + 31);
        vm.prank(STRANGER);
        rc.retry(id);
        assertEq(sys.callbackCount(), 2);
        assertEq(bytes4(_callback(1).payload), REFUND_PAYMENT_SELECTOR);
        (address injected, bytes32 cbOrder, uint64 nonce) =
            abi.decode(_args(_callback(1).payload), (address, bytes32, uint64));
        assertEq(injected, address(0));
        assertEq(cbOrder, id);
        assertEq(nonce, 2);
    }

    function testRetryCooldownReverts() public {
        _paymentLock();
        _assetLock();
        vm.expectRevert(abi.encodeWithSignature("CooldownActive()"));
        vm.prank(STRANGER);
        rc.retry(id);
    }

    function testRetryBeforeAnyRequestIsNoOp() public {
        _useOrder(id);
        vm.prank(STRANGER);
        rc.retry(id);
        assertEq(sys.callbackCount(), 0);
    }

    // --------------------------------------------------------- hard safety invariant

    function test_SettlementRequestedNeverBecomesRefund_EvenAfterDeadlineAndDroppedCallback() public {
        _useOrder(id);
        _paymentLock();
        _assetLock(); // settlement requested with nonce 1; both callbacks issued
        HandshakeReactive.Order memory settled = rc.getOrder(id);
        assertTrue(settled.settleRequested);
        assertFalse(settled.refundRequested);
        assertEq(settled.nonce, 1);
        assertEq(sys.callbackCount(), 2);

        sys.resetCallbacks();
        vm.warp(deadline + 1);

        // Expiry + cron may re-request settlement of open legs, never a refund.
        _react(_cronLog());
        assertEq(rc.getOrder(id).nonce, 2);
        assertFalse(rc.getOrder(id).refundRequested);
        assertGt(sys.callbackCount(), 0);
        _assertAllCallbacksAreReleases();

        // Permissionless retry is equally forbidden from entering the refund path.
        sys.resetCallbacks();
        vm.warp(block.timestamp + 31);
        vm.prank(STRANGER);
        rc.retry(id);
        assertEq(rc.getOrder(id).nonce, 3);
        assertFalse(rc.getOrder(id).refundRequested);
        _assertAllCallbacksAreReleases();

        // A late asset lock from a different seller is a race loser: refund that seller only.
        sys.resetCallbacks();
        _react(_lockedLog(false, SELLER_TWO, BUYER));
        assertEq(sys.callbackCount(), 1);
        assertEq(bytes4(_callback(0).payload), REFUND_ASSET_SELECTOR);
        (,, address loser, uint64 loserNonce) =
            abi.decode(_args(_callback(0).payload), (address, bytes32, address, uint64));
        assertEq(loser, SELLER_TWO);
        assertEq(loserNonce, 4);
        assertFalse(rc.getOrder(id).refundRequested);
        assertTrue(rc.getOrder(id).settleRequested);
        assertEq(rc.getOrder(id).winner, SELLER);
        // Per-leg values are the FIRST requested nonce (floor). Cron/retry/race-loser
        // requests bump the global nonce to 4 but must not overwrite these floors.
        assertEq(rc.getOrder(id).paymentRequestNonce, 1);
        assertEq(rc.getOrder(id).assetRequestNonce, 1);

        // A duplicate payment lock after settlement is ignored, not refunded.
        sys.resetCallbacks();
        _react(_lockedLog(true, BUYER, SELLER));
        assertEq(sys.callbackCount(), 0);
        assertFalse(rc.getOrder(id).refundRequested);

        // The race loser's refund event cannot close the winner's asset leg.
        _react(_terminalLog(false, false, SELLER_TWO, ASSET_AMOUNT, 4));
        assertFalse(rc.getOrder(id).assetClosed);

        // The winner's settlement callbacks (nonce 3) still confirm.
        _react(_terminalLog(true, true, SELLER, PAYMENT_AMOUNT, 3));
        _react(_terminalLog(false, true, BUYER, ASSET_AMOUNT, 3));
        assertTrue(rc.isClosed(id));
    }

    function _assertAllCallbacksAreReleases() internal view {
        for (uint256 i = 0; i < sys.callbackCount(); i++) {
            bytes4 selector = bytes4(_callback(i).payload);
            assertTrue(
                selector == RELEASE_PAYMENT_SELECTOR || selector == RELEASE_ASSET_SELECTOR,
                "settled order emitted a refund callback"
            );
        }
    }

    // ------------------------------------------------------------------ race mode

    function testRaceModeWinnerAndLoserRefund() public {
        _useOrder(id);
        _react(_lockedLog(true, BUYER, SELLER));
        _react(_lockedLog(false, SELLER, BUYER)); // first asset lock wins

        HandshakeReactive.Order memory o = rc.getOrder(id);
        assertEq(o.winner, SELLER);
        assertEq(o.assetLockCount, 1);
        assertEq(sys.callbackCount(), 2);

        // Second seller races and loses: single-leg refund, global nonce bumps.
        _react(_lockedLog(false, SELLER_TWO, BUYER));
        o = rc.getOrder(id);
        assertEq(o.winner, SELLER);
        assertEq(o.assetLockCount, 2);
        assertEq(o.nonce, 2);
        assertTrue(o.settleRequested);
        assertEq(sys.callbackCount(), 3);
        assertEq(_callback(2).recipient, UNICHAIN_ESCROW);
        assertEq(bytes4(_callback(2).payload), REFUND_ASSET_SELECTOR);
        (address injected, bytes32 cbOrder, address loser, uint64 nonce) =
            abi.decode(_args(_callback(2).payload), (address, bytes32, address, uint64));
        assertEq(injected, address(0));
        assertEq(cbOrder, id);
        assertEq(loser, SELLER_TWO);
        assertEq(nonce, 2);

        // Loser refund event must not close the winner's asset leg.
        _react(_terminalLog(false, false, SELLER_TWO, ASSET_AMOUNT, 2));
        assertFalse(rc.getOrder(id).assetClosed);

        // Winner settlement callbacks were requested with nonce 1 and still confirm.
        _react(_terminalLog(false, true, BUYER, ASSET_AMOUNT, 1));
        _react(_terminalLog(true, true, SELLER, PAYMENT_AMOUNT, 1));
        assertTrue(rc.isClosed(id));
    }

    /// @dev F-03: 32 asset locks are accepted (winner + 31 race losers). The 33rd does
    ///      not revert react(): the counter stays capped and that depositor is refunded
    ///      as a race loser with exactly one callback, so no seller is stranded while
    ///      the winner's settlement remains intact and confirmable.
    function testAssetLockCountCapsGracefullyWithoutBreakingRaceRefunds() public {
        _paymentLock();
        _assetLock(); // winner = SELLER, settlement requested at nonce 1
        uint256 max = rc.MAX_ASSET_LOCKS();

        for (uint256 i = 1; i < max; i++) {
            address loser = address(uint160(0x3000 + i));
            _react(_lockedLog(false, loser, BUYER)); // each is a race-loser refund
        }
        HandshakeReactive.Order memory o = rc.getOrder(id);
        assertEq(o.assetLockCount, max);
        assertEq(o.nonce, max); // nonce 1 + (max - 1) loser refunds
        assertEq(o.winner, SELLER);
        uint256 callbacks = sys.callbackCount();

        // The 33rd asset log does not revert react(). The counter stays capped and
        // exactly one asset refund is requested for that specific depositor.
        address overCapSeller = address(uint160(0x4000));
        _react(_lockedLog(false, overCapSeller, BUYER));
        o = rc.getOrder(id);
        assertEq(o.assetLockCount, max); // counter capped
        assertEq(o.nonce, max + 1); // refund request bumps the global nonce
        assertEq(o.winner, SELLER);
        assertTrue(o.settleRequested);
        assertFalse(o.refundRequested);
        assertEq(sys.callbackCount(), callbacks + 1);

        CallbackRecord memory overCapRefund = _callback(callbacks);
        assertEq(overCapRefund.chainId, UNICHAIN_CHAIN);
        assertEq(overCapRefund.recipient, UNICHAIN_ESCROW);
        assertEq(overCapRefund.gasLimit, 500_000);
        assertEq(bytes4(overCapRefund.payload), REFUND_ASSET_SELECTOR);
        (address injected, bytes32 cbOrder, address refundedSeller, uint64 refundNonce) =
            abi.decode(_args(overCapRefund.payload), (address, bytes32, address, uint64));
        assertEq(injected, address(0));
        assertEq(cbOrder, id);
        assertEq(refundedSeller, overCapSeller);
        assertEq(refundNonce, max + 1);

        // A redelivered over-cap log for the WINNER stays a no-op: the winning leg
        // must never be refunded back to the seller.
        _react(_lockedLog(false, SELLER, BUYER));
        assertEq(rc.getOrder(id).assetLockCount, max);
        assertEq(rc.getOrder(id).nonce, max + 1);
        assertEq(sys.callbackCount(), callbacks + 1);

        // A race loser's refund event cannot close the winner's asset leg.
        address firstLoser = address(uint160(0x3001));
        _react(_terminalLog(false, false, firstLoser, ASSET_AMOUNT, 2));
        assertFalse(rc.getOrder(id).assetClosed);

        // The winner's original nonce-1 callbacks still close both legs.
        _react(_terminalLog(true, true, SELLER, PAYMENT_AMOUNT, 1));
        _react(_terminalLog(false, true, BUYER, ASSET_AMOUNT, 1));
        assertTrue(rc.isClosed(id));
    }

    // ---------------------------------------------------------------- M5: spam bounds

    /// @dev M5: reannouncing a payment leg whose refund is already in flight must not
    ///      issue another 500k-gas callback inside RETRY_COOLDOWN. The first late lock
    ///      is refundable; recovery is possible after the cooldown.
    function testRepeatedReannounceInsideCooldownIssuesOneRefundCallback() public {
        _useOrder(id);
        _paymentLock();
        vm.warp(deadline + 1);
        _react(_cronLog()); // refund decision + first payment refund callback (nonce 1)
        assertEq(sys.callbackCount(), 1);
        sys.resetCallbacks();

        uint64 nonceAfterDecision = rc.getOrder(id).nonce;
        for (uint256 i = 0; i < 20; i++) {
            _react(_lockedLog(true, BUYER, SELLER)); // what paymentEscrow.reannounce() emits
        }
        HandshakeReactive.Order memory o = rc.getOrder(id);
        assertEq(sys.callbackCount(), 1, "at most one refund callback per cooldown");
        assertEq(o.nonce, nonceAfterDecision + 1, "no unbounded nonce growth");
        assertEq(bytes4(_callback(0).payload), REFUND_PAYMENT_SELECTOR);

        // Lost-callback recovery after the cooldown stays possible.
        vm.warp(block.timestamp + 31);
        _react(_lockedLog(true, BUYER, SELLER));
        assertEq(sys.callbackCount(), 2);
        assertEq(rc.getOrder(id).nonce, nonceAfterDecision + 2);
    }

    /// @dev Race-loser refunds are per depositor: repeating one loser's reannounce is
    ///      bounded, but a DIFFERENT loser must still be refunded (F-03 not weakened).
    function testRepeatedRaceLoserReannounceIsBoundedPerSeller() public {
        _paymentLock();
        _assetLock(); // winner = SELLER, settlement requested at nonce 1
        sys.resetCallbacks();

        _react(_lockedLog(false, SELLER_TWO, BUYER)); // first loser refund
        assertEq(sys.callbackCount(), 1);
        uint64 nonceAfterLoser = rc.getOrder(id).nonce;
        for (uint256 i = 0; i < 20; i++) {
            _react(_lockedLog(false, SELLER_TWO, BUYER));
        }
        assertEq(sys.callbackCount(), 1);
        assertEq(rc.getOrder(id).nonce, nonceAfterLoser);
        assertEq(rc.getOrder(id).assetLockCount, 2);

        address distinctLoser = address(0x7777);
        _react(_lockedLog(false, distinctLoser, BUYER));
        assertEq(sys.callbackCount(), 2);
        (,, address refundedSeller,) = abi.decode(_args(_callback(1).payload), (address, bytes32, address, uint64));
        assertEq(refundedSeller, distinctLoser);
        assertEq(rc.getOrder(id).assetLockCount, 3);
        assertFalse(rc.getOrder(id).refundRequested);
    }

    /// @dev Nit: assetLockCount is a distinct-seller count. Reannouncing the winner or
    ///      an already-counted loser must not burn a MAX_ASSET_LOCKS slot.
    function testAssetLockCountIsIdempotentPerSeller() public {
        _paymentLock();
        _assetLock(); // winner = SELLER, count = 1
        assertEq(rc.getOrder(id).assetLockCount, 1);

        for (uint256 i = 0; i < 20; i++) {
            _react(_lockedLog(false, SELLER, BUYER)); // winner reannounce
        }
        assertEq(rc.getOrder(id).assetLockCount, 1);

        _react(_lockedLog(false, SELLER_TWO, BUYER)); // distinct loser
        assertEq(rc.getOrder(id).assetLockCount, 2);
        for (uint256 i = 0; i < 20; i++) {
            _react(_lockedLog(false, SELLER_TWO, BUYER)); // loser reannounce
        }
        assertEq(rc.getOrder(id).assetLockCount, 2);
        assertEq(rc.getOrder(id).winner, SELLER);
        assertTrue(rc.getOrder(id).settleRequested);
    }

    // --------------------------------------------------------- debt / unsubscribe

    function testCoverDebtAndUnsubscribeAll() public {
        sys.setDebt(address(rc), 0.1 ether);
        rc.coverDebt();
        assertEq(sys.received(), 0.1 ether);

        // The setUp order is in flight, so unsubscribing must be refused.
        vm.expectRevert(abi.encodeWithSignature("VenueInUse()"));
        rc.unsubscribeAll();

        // With a fresh idle RC, unsubscribeAll succeeds and emits real addresses.
        HandshakeReactive fresh = new HandshakeReactive{value: 1 ether}();
        fresh.setVenue(BASE_CHAIN, BASE_ESCROW, BASE_ASSET_ESCROW);
        fresh.setVenue(UNICHAIN_CHAIN, UNICHAIN_PAYMENT_ESCROW, UNICHAIN_ESCROW);
        fresh.setVenue(SEPOLIA_CHAIN, SEPOLIA_PAYMENT_ESCROW, SEPOLIA_ASSET_ESCROW);
        rc = fresh;
        vm.expectEmit(true, true, true, true);
        emit VenueUnregistered(SEPOLIA_CHAIN, SEPOLIA_PAYMENT_ESCROW, SEPOLIA_ASSET_ESCROW);
        rc.unsubscribeAll();
        assertFalse(rc.cronSubscribed());
        assertEq(rc.registeredChainIds().length, 0);
        assertEq(rc.subscriptionCount(), 0);
        assertEq(sys.unsubscriptionCount(), 19); // 3 chains x 6 topics + cron
    }

    // --------------------------------------------------------------- open orders

    function _createOpenOrder(bytes32 orderId_, uint256 duration_) internal {
        _createOrderAt(orderId_, address(0), BASE_CHAIN, BASE_ESCROW, UNICHAIN_CHAIN, UNICHAIN_ESCROW, duration_);
    }

    function _openPaymentLock() internal {
        _useOrder(id);
        _react(_lockedLog(true, BUYER, address(0)));
    }

    function _openAssetLock(address seller_) internal {
        _useOrder(id);
        _react(_lockedLog(false, seller_, BUYER));
    }

    function testOpenOrderCreationWithZeroSellerKeepsTermsHashEncoding() public {
        bytes32 openId = keccak256("open-create");
        _createOpenOrder(openId, 120);
        _useOrder(openId);

        HandshakeReactive.Order memory o = rc.getOrder(id);
        assertEq(o.buyer, BUYER);
        assertEq(o.seller, address(0));
        assertEq(
            terms,
            keccak256(
                abi.encode(
                    BUYER,
                    address(0),
                    PAYMENT_TOKEN,
                    PAYMENT_AMOUNT,
                    ASSET_TOKEN,
                    ASSET_AMOUNT,
                    o.deadline,
                    o.venue.paymentChainId,
                    o.venue.paymentEscrow,
                    o.venue.assetChainId,
                    o.venue.assetEscrow
                )
            )
        );

        // Self-dealing is still rejected for open orders too.
        vm.expectRevert(abi.encodeWithSignature("InvalidSeller()"));
        _createOrderAt(keccak256("open-self"), BUYER, BASE_CHAIN, BASE_ESCROW, UNICHAIN_CHAIN, UNICHAIN_ESCROW, 120);
        assertEq(rc.orderCount(), 2);
    }

    function testOpenOrderPaymentFirstSettlesToWinningSeller() public {
        bytes32 openId = keccak256("open-payment-first");
        _createOpenOrder(openId, 120);
        _useOrder(openId);

        _openPaymentLock();
        assertTrue(rc.getOrder(id).paymentSeen);
        assertFalse(rc.getOrder(id).assetSeen);
        assertEq(sys.callbackCount(), 0);

        _openAssetLock(SELLER);
        HandshakeReactive.Order memory o = rc.getOrder(id);
        assertTrue(o.paymentSeen);
        assertTrue(o.assetSeen);
        assertTrue(o.settleRequested);
        assertEq(o.winner, SELLER);
        assertEq(o.nonce, 1);
        assertEq(sys.callbackCount(), 2); // both callbacks in one react tx

        CallbackRecord memory p = _callback(0);
        assertEq(p.chainId, BASE_CHAIN);
        assertEq(p.recipient, BASE_ESCROW);
        assertEq(bytes4(p.payload), RELEASE_PAYMENT_SELECTOR);
        (address injected, bytes32 cbOrder, address recipient, uint256 amount, uint64 nonce) =
            abi.decode(_args(p.payload), (address, bytes32, address, uint256, uint64));
        assertEq(injected, address(0));
        assertEq(cbOrder, id);
        assertEq(recipient, SELLER); // NEVER address(0) for an open order
        assertEq(amount, PAYMENT_AMOUNT);
        assertEq(nonce, 1);

        CallbackRecord memory a = _callback(1);
        assertEq(a.chainId, UNICHAIN_CHAIN);
        assertEq(a.recipient, UNICHAIN_ESCROW);
        assertEq(bytes4(a.payload), RELEASE_ASSET_SELECTOR);
        (address injectedA, bytes32 cbOrderA, address seller, address buyer, uint256 assetAmount, uint64 nonceA) =
            abi.decode(_args(a.payload), (address, bytes32, address, address, uint256, uint64));
        assertEq(injectedA, address(0));
        assertEq(cbOrderA, id);
        assertEq(seller, SELLER);
        assertEq(buyer, BUYER);
        assertEq(assetAmount, ASSET_AMOUNT);
        assertEq(nonceA, 1);

        _react(_terminalLog(true, true, SELLER, PAYMENT_AMOUNT, 1));
        assertTrue(rc.getOrder(id).paymentClosed);
        assertFalse(rc.getOrder(id).assetClosed);
        _react(_terminalLog(false, true, BUYER, ASSET_AMOUNT, 1));
        assertTrue(rc.isClosed(id));
    }

    function testOpenOrderAssetFirstRaceWinnerPaidLoserRefunded() public {
        bytes32 openId = keccak256("open-asset-first-race");
        _createOpenOrder(openId, 120);
        _useOrder(openId);

        _openAssetLock(SELLER);
        assertEq(rc.getOrder(id).winner, SELLER);
        assertEq(sys.callbackCount(), 0);

        // A second seller races and loses.
        _openAssetLock(SELLER_TWO);
        HandshakeReactive.Order memory o = rc.getOrder(id);
        assertEq(o.winner, SELLER);
        assertEq(o.assetLockCount, 2);
        assertEq(o.nonce, 1);
        assertEq(sys.callbackCount(), 1);
        assertEq(bytes4(_callback(0).payload), REFUND_ASSET_SELECTOR);
        (,, address loser, uint64 loserNonce) =
            abi.decode(_args(_callback(0).payload), (address, bytes32, address, uint64));
        assertEq(loser, SELLER_TWO);
        assertEq(loserNonce, 1);

        // The payment lock now releases to the winner, not the first/losing depositor.
        _openPaymentLock();
        o = rc.getOrder(id);
        assertTrue(o.settleRequested);
        assertEq(o.nonce, 2);
        assertEq(o.paymentRequestNonce, 2);
        assertEq(o.assetRequestNonce, 2);
        assertEq(sys.callbackCount(), 3);

        (,, address paymentRecipient,, uint64 paymentNonce) =
            abi.decode(_args(_callback(1).payload), (address, bytes32, address, uint256, uint64));
        assertEq(paymentRecipient, SELLER);
        assertEq(paymentNonce, 2);
        (,,,,, uint64 assetNonce) =
            abi.decode(_args(_callback(2).payload), (address, bytes32, address, address, uint256, uint64));
        assertEq(bytes4(_callback(2).payload), RELEASE_ASSET_SELECTOR);
        assertEq(assetNonce, 2);

        // The race-loser refund must not close the winner's asset leg.
        _react(_terminalLog(false, false, SELLER_TWO, ASSET_AMOUNT, 1));
        assertFalse(rc.getOrder(id).assetClosed);

        _react(_terminalLog(true, true, SELLER, PAYMENT_AMOUNT, 2));
        _react(_terminalLog(false, true, BUYER, ASSET_AMOUNT, 2));
        assertTrue(rc.isClosed(id));
    }

    function testOpenOrderTermsHashMismatchIsRefunded() public {
        bytes32 openId = keccak256("open-bad-terms");
        _createOpenOrder(openId, 120);
        _useOrder(openId);
        _openPaymentLock();

        IReactive.LogRecord memory assetLog = _lockedLog(false, SELLER, BUYER);
        assetLog.data = abi.encode(ASSET_TOKEN, ASSET_AMOUNT, bytes32("wrong-terms"), deadline);
        _react(assetLog);

        HandshakeReactive.Order memory o = rc.getOrder(id);
        assertTrue(o.invalid);
        assertTrue(o.refundRequested);
        assertFalse(o.settleRequested);
        assertEq(sys.callbackCount(), 2);
        assertEq(bytes4(_callback(0).payload), REFUND_PAYMENT_SELECTOR);
        assertEq(bytes4(_callback(1).payload), REFUND_ASSET_SELECTOR);
    }

    function testOpenOrderWrongTokenIsRefunded() public {
        bytes32 openId = keccak256("open-bad-token");
        _createOpenOrder(openId, 120);
        _useOrder(openId);
        _openPaymentLock();

        IReactive.LogRecord memory assetLog = _lockedLog(false, SELLER, BUYER);
        assetLog.data = abi.encode(STRANGER, ASSET_AMOUNT, terms, deadline);
        _react(assetLog);

        HandshakeReactive.Order memory o = rc.getOrder(id);
        assertTrue(o.invalid);
        assertTrue(o.refundRequested);
        assertFalse(o.settleRequested);
        assertEq(sys.callbackCount(), 2);
        assertEq(bytes4(_callback(0).payload), REFUND_PAYMENT_SELECTOR);
        assertEq(bytes4(_callback(1).payload), REFUND_ASSET_SELECTOR);
    }

    function testOpenOrderExpiredDeadlineIsRefunded() public {
        bytes32 openId = keccak256("open-expired");
        _createOpenOrder(openId, 120);
        _useOrder(openId);
        _openPaymentLock();
        vm.warp(deadline + 1);
        _openAssetLock(SELLER);

        HandshakeReactive.Order memory o = rc.getOrder(id);
        assertFalse(o.invalid); // terms were fine; the clock was not
        assertTrue(o.refundRequested);
        assertFalse(o.settleRequested);
        assertEq(sys.callbackCount(), 2);
        assertEq(bytes4(_callback(0).payload), REFUND_PAYMENT_SELECTOR);
        assertEq(bytes4(_callback(1).payload), REFUND_ASSET_SELECTOR);
    }

    function testOpenOrderLateRaceLoserKeepsWinnerCallbacksConfirmable() public {
        bytes32 openId = keccak256("open-late-loser");
        _createOpenOrder(openId, 120);
        _useOrder(openId);
        _openPaymentLock();
        _openAssetLock(SELLER); // settlement requested with nonce 1

        _openAssetLock(SELLER_TWO); // loser refund bumps the global nonce to 2
        HandshakeReactive.Order memory o = rc.getOrder(id);
        assertEq(o.nonce, 2);
        assertEq(o.paymentRequestNonce, 1);
        assertEq(o.assetRequestNonce, 1);
        assertEq(o.winner, SELLER);
        assertEq(sys.callbackCount(), 3);

        _react(_terminalLog(false, false, SELLER_TWO, ASSET_AMOUNT, 2));
        assertFalse(rc.getOrder(id).assetClosed);

        _react(_terminalLog(true, true, SELLER, PAYMENT_AMOUNT, 1));
        _react(_terminalLog(false, true, BUYER, ASSET_AMOUNT, 1));
        assertTrue(rc.isClosed(id));
    }

    // ------------------------------------------------------------ buyer cancellation

    function testCancelOrderBuyerOnlyBeforeAssetLock() public {
        bytes32 openId = keccak256("open-cancel");
        _createOpenOrder(openId, 120);
        _useOrder(openId);

        vm.expectEmit(true, false, false, true);
        emit HandshakeReactive.OrderStateChanged(id, "CANCELLED", 1);
        vm.prank(BUYER);
        rc.cancelOrder(id);

        HandshakeReactive.Order memory o = rc.getOrder(id);
        assertTrue(o.invalid);
        assertTrue(o.refundRequested);
        assertFalse(o.settleRequested);
        assertEq(o.winner, address(0));
        assertEq(o.nonce, 1);
        assertEq(o.lastActionTimestamp, block.timestamp);

        // Repeated cancellation is a no-op: nonce semantics stay intact.
        vm.prank(BUYER);
        rc.cancelOrder(id);
        assertEq(rc.getOrder(id).nonce, 1);

        vm.expectRevert(abi.encodeWithSignature("NotBuyer()"));
        vm.prank(STRANGER);
        rc.cancelOrder(id);
    }

    /// @dev F-04: cancelling an open order whose payment leg was already seen requests
    ///      the refund callback in the same transaction — no cron/retry needed.
    function testCancelOrderRequestsRefundCallbackImmediately() public {
        bytes32 openId = keccak256("open-cancel-immediate-refund");
        _createOpenOrder(openId, 120);
        _useOrder(openId);
        _openPaymentLock();
        assertEq(sys.callbackCount(), 0);

        vm.expectEmit(true, false, false, true);
        emit HandshakeReactive.OrderStateChanged(id, "REFUND_REQUESTED", 1);
        vm.expectEmit(true, false, false, true);
        emit HandshakeReactive.OrderStateChanged(id, "CANCELLED", 1);

        vm.prank(BUYER);
        rc.cancelOrder(id);

        HandshakeReactive.Order memory o = rc.getOrder(id);
        assertTrue(o.invalid);
        assertTrue(o.refundRequested);
        assertTrue(o.paymentRefundRequested);
        assertFalse(o.settleRequested);
        assertEq(o.nonce, 1);
        assertEq(o.paymentRequestNonce, 1);
        assertEq(o.lastActionTimestamp, block.timestamp);

        assertEq(sys.callbackCount(), 1);
        assertEq(bytes4(_callback(0).payload), REFUND_PAYMENT_SELECTOR);
        (address injected, bytes32 cbOrder, uint64 refundNonce) =
            abi.decode(_args(_callback(0).payload), (address, bytes32, uint64));
        assertEq(injected, address(0));
        assertEq(cbOrder, id);
        assertEq(refundNonce, 1);
    }

    function testCancelOrderRejectsNamedOrder() public {
        vm.expectRevert(abi.encodeWithSignature("NotOpenOrder()"));
        vm.prank(BUYER);
        rc.cancelOrder(id); // named order created in setUp()
    }

    function testCancelOrderRejectsAfterAssetLock() public {
        bytes32 openId = keccak256("open-cancel-matched");
        _createOpenOrder(openId, 120);
        _useOrder(openId);
        _openAssetLock(SELLER);

        vm.expectRevert(abi.encodeWithSignature("OrderMatched()"));
        vm.prank(BUYER);
        rc.cancelOrder(id);
    }

    function testCancelOrderRejectsAfterDeadline() public {
        bytes32 openId = keccak256("open-cancel-late");
        _createOpenOrder(openId, 120);
        _useOrder(openId);
        vm.warp(deadline);

        vm.expectRevert(abi.encodeWithSignature("DeadlineReached()"));
        vm.prank(BUYER);
        rc.cancelOrder(id);
    }

    function testLatePaymentAfterCancellationIsRefunded() public {
        bytes32 openId = keccak256("open-cancel-late-payment");
        _createOpenOrder(openId, 120);
        _useOrder(openId);
        vm.prank(BUYER);
        rc.cancelOrder(id);

        _openPaymentLock(); // arrives after the cancellation decision
        HandshakeReactive.Order memory o = rc.getOrder(id);
        assertEq(sys.callbackCount(), 1);
        assertEq(o.nonce, 2);
        assertEq(o.paymentRequestNonce, 2);
        assertTrue(o.paymentRefundRequested);
        assertFalse(o.settleRequested);
        assertEq(bytes4(_callback(0).payload), REFUND_PAYMENT_SELECTOR);
        (address injected, bytes32 cbOrder, uint64 refundNonce) =
            abi.decode(_args(_callback(0).payload), (address, bytes32, uint64));
        assertEq(injected, address(0));
        assertEq(cbOrder, id);
        assertEq(refundNonce, 2);
    }

    function testSellerAssetLockAfterCancellationIsRefunded() public {
        bytes32 openId = keccak256("open-cancel-late-asset");
        _createOpenOrder(openId, 120);
        _useOrder(openId);
        vm.prank(BUYER);
        rc.cancelOrder(id);

        _openAssetLock(SELLER);
        HandshakeReactive.Order memory o = rc.getOrder(id);
        assertEq(o.winner, address(0)); // never matched
        assertFalse(o.assetSeen);
        assertTrue(o.invalid);
        assertFalse(o.settleRequested);
        assertEq(o.nonce, 2);
        assertEq(sys.callbackCount(), 1);
        assertEq(bytes4(_callback(0).payload), REFUND_ASSET_SELECTOR);
        (,, address depositor, uint64 refundNonce) =
            abi.decode(_args(_callback(0).payload), (address, bytes32, address, uint64));
        assertEq(depositor, SELLER);
        assertEq(refundNonce, 2);

        _react(_lockedLog(true, BUYER, address(0)));
        assertEq(sys.callbackCount(), 2);
        assertEq(bytes4(_callback(1).payload), REFUND_PAYMENT_SELECTOR);
        assertFalse(rc.getOrder(id).settleRequested);
    }

    function testCancelledOrderCronAndRetryNeverSettle() public {
        bytes32 openId = keccak256("open-cancel-cron");
        _createOpenOrder(openId, 120);
        _useOrder(openId);
        _openPaymentLock(); // buyer locked before cancelling
        vm.prank(BUYER);
        rc.cancelOrder(id);
        // F-04: the refund callback is requested by cancelOrder itself now.
        assertEq(rc.getOrder(id).nonce, 1);
        assertEq(sys.callbackCount(), 1);
        assertEq(bytes4(_callback(0).payload), REFUND_PAYMENT_SELECTOR);

        vm.warp(deadline + 1);
        _react(_cronLog());
        assertEq(sys.callbackCount(), 2);
        assertEq(bytes4(_callback(1).payload), REFUND_PAYMENT_SELECTOR);

        vm.warp(block.timestamp + 31);
        vm.prank(STRANGER);
        rc.retry(id);
        assertEq(sys.callbackCount(), 3);
        assertEq(bytes4(_callback(2).payload), REFUND_PAYMENT_SELECTOR);
        assertTrue(rc.getOrder(id).invalid);
        assertFalse(rc.getOrder(id).settleRequested);
    }

    // ------------------------------------------------------- named-seller regression

    function testNamedSellerBehaviourUnchanged() public {
        _useOrder(id);
        _paymentLock();
        _assetLock();
        assertEq(sys.callbackCount(), 2);

        (,, address recipient,,) = abi.decode(_args(_callback(0).payload), (address, bytes32, address, uint256, uint64));
        assertEq(recipient, SELLER); // named seller is always paid directly

        // A wrong depositor for a named order (before any winner) is still invalid.
        bytes32 wrongSellerId = keccak256("named-wrong-seller");
        _createOrder(wrongSellerId, 120);
        _useOrder(wrongSellerId);
        _react(_lockedLog(false, SELLER_TWO, BUYER));
        HandshakeReactive.Order memory bad = rc.getOrder(id);
        assertTrue(bad.invalid);
        assertTrue(bad.refundRequested);
        assertEq(bad.winner, SELLER_TWO);
        assertEq(sys.callbackCount(), 3);
        assertEq(bytes4(_callback(2).payload), REFUND_ASSET_SELECTOR);

        // The open marker on a named order's payment leg is still rejected.
        bytes32 namedId = keccak256("named-open-marker");
        _createOrder(namedId, 120);
        _useOrder(namedId);
        _react(_lockedLog(true, BUYER, address(0)));
        assertTrue(rc.getOrder(id).invalid);
        assertEq(sys.callbackCount(), 4);
        assertEq(bytes4(_callback(3).payload), REFUND_PAYMENT_SELECTOR);
    }

    // --------------------------------------------------- RC native rescue (owner only)
    // All balances here are created with vm.deal in the local Foundry VM. No fork,
    // no broadcast, and no system reserves are touched.

    function testRescueNativeRevertsForNonOwner() public {
        vm.deal(address(rc), 3 ether);
        vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", STRANGER));
        vm.prank(STRANGER);
        rc.rescueNative(payable(STRANGER), 1 ether);
        assertEq(address(rc).balance, 3 ether);
    }

    function testRescueNativeRejectsZeroAddress() public {
        vm.deal(address(rc), 3 ether);
        vm.expectRevert(abi.encodeWithSignature("ZeroAddress()"));
        rc.rescueNative(payable(address(0)), 1 ether);
        assertEq(address(rc).balance, 3 ether);
    }

    function testRescueNativeRejectsZeroAmount() public {
        vm.deal(address(rc), 3 ether);
        vm.expectRevert(abi.encodeWithSignature("ZeroAmount()"));
        rc.rescueNative(payable(STRANGER), 0);
        assertEq(address(rc).balance, 3 ether);
    }

    /// @dev Overdraw used to panic on the checked subtraction (0x11). It must now
    ///      revert with a diagnostic custom error carrying available/requested amounts.
    function testRescueNativeRejectsOverdrawWithCustomError() public {
        uint256 balance = 2 ether;
        uint256 requested = balance + 1;
        vm.deal(address(rc), balance);

        vm.expectRevert(
            abi.encodeWithSelector(HandshakeReactive.InsufficientNativeBalance.selector, balance, requested)
        );
        rc.rescueNative(payable(STRANGER), requested);
        assertEq(address(rc).balance, balance);
        assertEq(STRANGER.balance, 0);
    }

    function testRescueNativeRejectsOutstandingDebt() public {
        vm.deal(address(rc), 3 ether);
        sys.setDebt(address(rc), 0.1 ether);
        vm.expectRevert(abi.encodeWithSignature("OutstandingDebt(uint256)", 0.1 ether));
        rc.rescueNative(payable(STRANGER), 1 ether);
        assertEq(address(rc).balance, 3 ether);
        assertEq(sys.received(), 0);
    }

    function testRescueNativeRejectsDroppingBelowFloor() public {
        uint256 balance = 2 ether;
        uint256 amount = 1.5 ether;
        uint256 remaining = balance - amount; // 0.5 ether < 1 ether floor
        vm.deal(address(rc), balance);

        vm.expectRevert(
            abi.encodeWithSignature("RescueWouldStarveSubscriptions(uint256,uint256)", remaining, 1 ether)
        );
        rc.rescueNative(payable(STRANGER), amount);
        assertEq(address(rc).balance, balance);
    }

    function testRescueNativeMovesExactAmountLeavesFloorAndEmits() public {
        uint256 startingBalance = 3 ether;
        uint256 amount = 1 ether;
        vm.deal(address(rc), startingBalance);
        uint256 recipientBefore = STRANGER.balance;

        vm.expectEmit(true, true, true, true);
        emit HandshakeReactive.NativeRescued(STRANGER, amount, 0);

        rc.rescueNative(payable(STRANGER), amount);

        assertEq(STRANGER.balance, recipientBefore + amount);
        assertEq(address(rc).balance, startingBalance - amount);
        assertGe(address(rc).balance, 1 ether); // fee floor left for subscriptions
        assertEq(sys.received(), 0); // only the RC's own balance was touched
    }

    // ------------------------------------------------------- permissionless expire()

    /// @dev Local, in-memory fixture for the stranded order from the runbook
    ///      (0x17d3f463…6458b25): no legs, deadline already passed.
    ///      Foundry-only — no fork, no broadcast. On a real redeploy, test transactions
    ///      must wait until the indexer/backend is pointed at the new RC + escrows and
    ///      /health is verified; do not send a real order before that.
    function _createStrandedOrder() internal {
        bytes32 strandedId = bytes32((uint256(0x17d3f463) << 224) | 0x6458b25);
        _createOrderWith(
            strandedId,
            SELLER,
            PAYMENT_TOKEN,
            PAYMENT_AMOUNT,
            BASE_CHAIN,
            BASE_ESCROW,
            ASSET_TOKEN,
            ASSET_AMOUNT,
            UNICHAIN_CHAIN,
            UNICHAIN_ESCROW,
            120
        );
        _useOrder(strandedId);
        vm.warp(deadline + 1);
    }

    function testExpireRevertsBeforeDeadline() public {
        _useOrder(id);
        vm.expectRevert(abi.encodeWithSignature("DeadlineReached()"));
        vm.prank(STRANGER);
        rc.expire(id);
    }

    function testExpireRevertsForUnknownOrder() public {
        vm.expectRevert(abi.encodeWithSignature("UnknownOrder()"));
        vm.prank(STRANGER);
        rc.expire(keccak256("never-created"));
    }

    function testExpireSettleRequestedOrderIsSilentNoOp() public {
        _useOrder(id);
        _paymentLock();
        _assetLock(); // settlement requested, two callbacks issued
        assertTrue(rc.getOrder(id).settleRequested);
        uint64 nonceBefore = rc.getOrder(id).nonce;
        vm.warp(deadline + 1);
        sys.resetCallbacks();

        vm.recordLogs();
        vm.prank(STRANGER);
        rc.expire(id);
        assertEq(vm.getRecordedLogs().length, 0);

        HandshakeReactive.Order memory o = rc.getOrder(id);
        assertEq(o.nonce, nonceBefore);
        assertFalse(o.refundRequested);
        assertEq(sys.callbackCount(), 0);
    }

    /// @dev The cooldown must still bound actions that do NOT produce a refund decision.
    ///      A race-loser refund bumps lastActionTimestamp without setting refundRequested,
    ///      so the new no-op-first guard order in expire() cannot mask the cooldown.
    function testExpireCooldownReverts() public {
        _useOrder(id);
        _assetLock(); // winner = SELLER, but no settlement and no refund decision
        HandshakeReactive.Order memory before = rc.getOrder(id);
        assertFalse(before.settleRequested);
        assertFalse(before.refundRequested);
        assertEq(before.nonce, 0);

        vm.warp(deadline + 1);
        // Race loser: refund request to SELLER_TWO, no refundRequested flag on the order.
        _react(_lockedLog(false, SELLER_TWO, BUYER));
        HandshakeReactive.Order memory afterLoser = rc.getOrder(id);
        assertFalse(afterLoser.settleRequested);
        assertFalse(afterLoser.refundRequested);
        assertEq(afterLoser.nonce, 1);
        assertEq(afterLoser.lastActionTimestamp, block.timestamp);

        vm.expectRevert(abi.encodeWithSignature("CooldownActive()"));
        vm.prank(STRANGER);
        rc.expire(id); // deadline passed, but still inside RETRY_COOLDOWN
        assertEq(rc.getOrder(id).nonce, 1);
    }

    /// @dev With no-op checks ahead of DeadlineReached, a settled order is a silent no-op
    ///      at ANY time, including before its deadline.
    function testExpireSettledOrderBeforeDeadlineIsSilentNoOp() public {
        _useOrder(id);
        _paymentLock();
        _assetLock(); // settlement requested at nonce 1, still before deadline
        assertLt(block.timestamp, deadline);
        assertTrue(rc.getOrder(id).settleRequested);
        uint64 nonceBefore = rc.getOrder(id).nonce;

        vm.recordLogs();
        vm.prank(STRANGER);
        rc.expire(id);
        assertEq(vm.getRecordedLogs().length, 0);

        HandshakeReactive.Order memory o = rc.getOrder(id);
        assertEq(o.nonce, nonceBefore);
        assertFalse(o.refundRequested);
        assertEq(sys.callbackCount(), 2); // the two original release callbacks remain
    }

    function testExpireRefundRequestedOrderIsIdempotentNoOp() public {
        _useOrder(id);
        _paymentLock();
        vm.warp(deadline + 1);
        _react(_cronLog()); // refund decision with nonce 1
        assertTrue(rc.getOrder(id).refundRequested);
        uint64 nonceBefore = rc.getOrder(id).nonce;
        vm.warp(block.timestamp + 31); // clear RETRY_COOLDOWN

        vm.recordLogs();
        vm.prank(STRANGER);
        rc.expire(id);
        assertEq(vm.getRecordedLogs().length, 0);

        HandshakeReactive.Order memory o = rc.getOrder(id);
        assertEq(o.nonce, nonceBefore);
        assertTrue(o.refundRequested);
        assertFalse(o.settleRequested);
    }

    function testExpireBothLegsClosedIsSilentNoOp() public {
        _useOrder(id);
        _paymentLock();
        _assetLock();
        _react(_terminalLog(true, true, SELLER, PAYMENT_AMOUNT, 1));
        _react(_terminalLog(false, true, BUYER, ASSET_AMOUNT, 1));
        assertTrue(rc.isClosed(id));
        uint64 nonceBefore = rc.getOrder(id).nonce;
        vm.warp(deadline + 1);
        sys.resetCallbacks();

        vm.recordLogs();
        vm.prank(STRANGER);
        rc.expire(id);
        assertEq(vm.getRecordedLogs().length, 0);
        assertEq(rc.getOrder(id).nonce, nonceBefore);
        assertEq(sys.callbackCount(), 0);
    }

    function testExpireStrandedNoLegOrderRequestsRefundAndEmitsExpired() public {
        _createStrandedOrder();
        HandshakeReactive.Order memory before = rc.getOrder(id);
        assertFalse(before.paymentSeen);
        assertFalse(before.assetSeen);
        assertEq(before.nonce, 0);

        vm.expectEmit(true, false, false, true);
        emit HandshakeReactive.OrderStateChanged(id, "REFUND_REQUESTED", 1);
        vm.expectEmit(true, false, false, true);
        emit HandshakeReactive.OrderStateChanged(id, "EXPIRED", 1);

        vm.prank(STRANGER); // permissionless
        rc.expire(id);

        HandshakeReactive.Order memory o = rc.getOrder(id);
        assertTrue(o.refundRequested);
        assertFalse(o.settleRequested);
        assertEq(o.nonce, 1);
        assertEq(o.lastActionTimestamp, block.timestamp);
        // No legs were seen, so no refund callbacks are issued.
        assertEq(sys.callbackCount(), 0);
    }

    function testExpireLatePaymentLockedAfterExpiryRoutesThroughLateRefund() public {
        _createStrandedOrder();
        vm.prank(STRANGER);
        rc.expire(id);
        assertEq(sys.callbackCount(), 0);

        // The payment Locked log arrives only after the refund decision.
        _react(_lockedLog(true, BUYER, SELLER));

        HandshakeReactive.Order memory o = rc.getOrder(id);
        assertEq(o.nonce, 2);
        assertTrue(o.refundRequested);
        assertTrue(o.paymentRefundRequested);
        assertFalse(o.settleRequested);
        assertEq(sys.callbackCount(), 1);
        assertEq(bytes4(_callback(0).payload), REFUND_PAYMENT_SELECTOR);
        (address injected, bytes32 cbOrder, uint64 refundNonce) =
            abi.decode(_args(_callback(0).payload), (address, bytes32, uint64));
        assertEq(injected, address(0));
        assertEq(cbOrder, id);
        assertEq(refundNonce, 2);
    }

    function testExpireIsPermissionless() public {
        _createStrandedOrder();
        vm.prank(STRANGER); // any caller, not just the owner or the buyer
        rc.expire(id);
        assertTrue(rc.getOrder(id).refundRequested);
        assertEq(rc.getOrder(id).nonce, 1);
    }
}
