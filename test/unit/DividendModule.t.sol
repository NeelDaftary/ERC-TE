// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERCAToken} from "../../contracts/core/ERCAToken.sol";
import {DividendModule} from "../../contracts/modules/DividendModule.sol";
import {CorporateActionTypes as CAT} from "../../contracts/interfaces/CorporateActionTypes.sol";
import {MockReceiver} from "../helpers/MockReceiver.sol";
import {MockERC20} from "../helpers/MockERC20.sol";

/// @dev Unit tests for DividendModule: snapshot correctness, claim mechanics,
///      double-claim prevention, deadline enforcement, and cancellation refund.
///
///      Setup note: DividendModule.prepare() calls transferFrom(USDC, msg.sender → module).
///      When invoked via token.prepareAction(), msg.sender = token contract.
///      So we pre-fund the token contract with USDC and have it approve the module.
contract DividendModuleTest is Test {
    ERCAToken token;
    DividendModule dividendModule;
    MockERC20 usdc;
    MockReceiver receiver;

    address issuer = address(0x1);
    address alice = address(0x2);
    address bob = address(0x3);

    // Dividend parameters
    uint256 constant AMOUNT_PER_SHARE = 1e6;   // 1 USDC per 1e18 shares (USDC has 6 decimals)
    uint256 constant ALICE_TOKENS = 1000e18;
    uint256 constant BOB_TOKENS = 500e18;

    // Total USDC required: (aliceShares + bobShares) * amountPerShare / 1e18
    // = 1500e18 * 1e6 / 1e18 = 1500e6
    uint256 constant TOTAL_AMOUNT = 1500e6;

    uint256 constant DIVIDEND_DELAY = 24 hours;

    function setUp() public {
        token = new ERCAToken("Acme Corp", "ACME", issuer, address(0));
        dividendModule = new DividendModule();
        usdc = new MockERC20("USD Coin", "USDC", 6);
        receiver = new MockReceiver();

        vm.startPrank(issuer);
        token.registerModule(CAT.ActionType.CASH_DIVIDEND, address(dividendModule));
        token.issue(alice, ALICE_TOKENS);
        token.issue(bob, BOB_TOKENS);
        vm.stopPrank();

        // Pre-fund the token contract with USDC (escrow source when prepareAction is called)
        usdc.mint(address(token), TOTAL_AMOUNT);
        vm.prank(address(token));
        usdc.approve(address(dividendModule), type(uint256).max);
    }

    // =========================================================================
    //                     HELPERS
    // =========================================================================

    function _buildParams(uint256 totalAmt, uint256 deadline)
        internal
        view
        returns (bytes memory)
    {
        return abi.encode(CAT.CashDividendParams({
            distributionToken: address(usdc),
            amountPerShare: AMOUNT_PER_SHARE,
            totalAmount: totalAmt,
            claimDeadline: deadline
        }));
    }

    /// @dev Full happy-path setup: announce → prepare → warp → execute.
    ///      Uses vm.prank(issuer, issuer) so that tx.origin = issuer inside
    ///      DividendModule.prepare(), ensuring the refund address is correct.
    ///      Returns the actionId.
    function _runDividendLifecycle() internal returns (uint256 actionId) {
        uint256 deadline = block.timestamp + 30 days;
        bytes memory params = _buildParams(TOTAL_AMOUNT, deadline);

        vm.prank(issuer, issuer);
        actionId = token.announceAction(CAT.ActionType.CASH_DIVIDEND, params);

        // prepareAction: token calls dividendModule.prepare(token, actionId, params)
        // msg.sender in prepare = address(token) → pulls USDC from token (pre-funded in setUp)
        // tx.origin in prepare = issuer (set via vm.prank second arg) → stored as refund target
        vm.prank(issuer, issuer);
        token.prepareAction(actionId);

        vm.warp(block.timestamp + DIVIDEND_DELAY + 1);
        vm.prank(issuer, issuer);
        token.executeAction(actionId);
    }

    // =========================================================================
    //                     CLAIM — HAPPY PATH
    // =========================================================================

    function test_alice_can_claim_dividend() public {
        uint256 actionId = _runDividendLifecycle();

        vm.prank(alice);
        dividendModule.claim(actionId);

        // 1000e18 tokens at 1e6 per 1e18 shares = 1000e6
        assertEq(usdc.balanceOf(alice), 1000e6);
    }

    function test_bob_can_claim_dividend() public {
        uint256 actionId = _runDividendLifecycle();

        vm.prank(bob);
        dividendModule.claim(actionId);

        assertEq(usdc.balanceOf(bob), 500e6);
    }

    function test_claimed_amount_tracks_total_claimed() public {
        uint256 actionId = _runDividendLifecycle();

        vm.prank(alice);
        dividendModule.claim(actionId);

        (,, uint256 amountPerShare, uint256 totalAmount, uint256 totalClaimed,,,,,) =
            dividendModule.distributions(actionId);
        assertEq(totalClaimed, 1000e6);
        // totalAmount unchanged
        assertEq(totalAmount, TOTAL_AMOUNT);
        (amountPerShare); // suppress unused warning
    }

    // =========================================================================
    //                     DOUBLE-CLAIM PREVENTION
    // =========================================================================

    function test_double_claim_reverts() public {
        uint256 actionId = _runDividendLifecycle();

        vm.prank(alice);
        dividendModule.claim(actionId);

        vm.prank(alice);
        vm.expectRevert("DividendModule: already claimed");
        dividendModule.claim(actionId);
    }

    function test_claimed_flag_set_after_first_claim() public {
        uint256 actionId = _runDividendLifecycle();

        vm.prank(alice);
        dividendModule.claim(actionId);

        assertTrue(dividendModule.hasClaimed(actionId, alice));
    }

    function test_alice_and_bob_can_each_claim_once() public {
        uint256 actionId = _runDividendLifecycle();

        vm.prank(alice);
        dividendModule.claim(actionId);

        vm.prank(bob);
        dividendModule.claim(actionId);

        assertEq(usdc.balanceOf(alice), 1000e6);
        assertEq(usdc.balanceOf(bob), 500e6);
    }

    // =========================================================================
    //                     RECORD DATE / SNAPSHOT
    // =========================================================================

    function test_post_announce_transfer_does_not_change_entitlement() public {
        // Alice transfers to Bob AFTER announce — record block is at executeAction time,
        // so this exercises that the snapshot is taken at execute, not announce.
        uint256 deadline = block.timestamp + 30 days;
        bytes memory params = _buildParams(TOTAL_AMOUNT, deadline);

        vm.prank(issuer);
        uint256 actionId = token.announceAction(CAT.ActionType.CASH_DIVIDEND, params);

        vm.prank(issuer);
        token.prepareAction(actionId);

        // Alice transfers her tokens to bob BEFORE execution (before record snapshot)
        vm.prank(alice);
        token.transfer(bob, ALICE_TOKENS);

        vm.warp(block.timestamp + DIVIDEND_DELAY + 1);
        vm.prank(issuer);
        token.executeAction(actionId);

        // At execute time (recordBlock), alice has 0 tokens → no entitlement
        vm.prank(alice);
        vm.expectRevert("DividendModule: no balance at record date");
        dividendModule.claim(actionId);

        // Bob now holds alice's + his own tokens → claims full amount
        vm.prank(bob);
        dividendModule.claim(actionId);
        assertEq(usdc.balanceOf(bob), TOTAL_AMOUNT);
    }

    function test_zero_balance_at_record_reverts() public {
        uint256 actionId = _runDividendLifecycle();

        // charlie never had tokens
        address charlie = address(0x9);
        vm.prank(charlie);
        vm.expectRevert("DividendModule: no balance at record date");
        dividendModule.claim(actionId);
    }

    // =========================================================================
    //                     CLAIM DEADLINE
    // =========================================================================

    function test_claim_after_deadline_reverts() public {
        uint256 actionId = _runDividendLifecycle();

        // Fast-forward past the 30-day claim deadline
        vm.warp(block.timestamp + 31 days);

        vm.prank(alice);
        vm.expectRevert("DividendModule: claim deadline passed");
        dividendModule.claim(actionId);
    }

    function test_refund_unclaimed_after_deadline() public {
        uint256 actionId = _runDividendLifecycle();

        // Alice claims, Bob does not
        vm.prank(alice);
        dividendModule.claim(actionId);

        // distributions[actionId].issuer = tx.origin set during prepareAction,
        // which _runDividendLifecycle sets to `issuer` via vm.prank(issuer, issuer).
        uint256 issuerBalanceBefore = usdc.balanceOf(issuer);
        vm.warp(block.timestamp + 31 days);
        dividendModule.refundUnclaimed(actionId);

        // Issuer should receive bob's unclaimed 500e6
        assertEq(usdc.balanceOf(issuer), issuerBalanceBefore + 500e6);
    }

    function test_refund_before_deadline_reverts() public {
        uint256 actionId = _runDividendLifecycle();

        vm.expectRevert("DividendModule: deadline not passed");
        dividendModule.refundUnclaimed(actionId);
    }

    function test_double_refund_reverts() public {
        uint256 actionId = _runDividendLifecycle();

        vm.warp(block.timestamp + 31 days);
        dividendModule.refundUnclaimed(actionId);

        vm.expectRevert("DividendModule: already refunded");
        dividendModule.refundUnclaimed(actionId);
    }

    // =========================================================================
    //                     CANCELLATION
    // =========================================================================

    function test_cancel_returns_escrowed_usdc_to_issuer() public {
        uint256 deadline = block.timestamp + 30 days;
        bytes memory params = _buildParams(TOTAL_AMOUNT, deadline);

        vm.prank(issuer, issuer);
        uint256 actionId = token.announceAction(CAT.ActionType.CASH_DIVIDEND, params);

        // vm.prank(issuer, issuer) sets tx.origin = issuer so the module stores
        // the correct refund target.
        vm.prank(issuer, issuer);
        token.prepareAction(actionId);
        assertEq(usdc.balanceOf(address(dividendModule)), TOTAL_AMOUNT);

        uint256 issuerBalanceBefore = usdc.balanceOf(issuer);

        vm.prank(issuer);
        token.cancelAction(actionId, "cancelled by issuer");

        // Escrow fully drained and returned to issuer
        assertEq(usdc.balanceOf(address(dividendModule)), 0);
        assertEq(usdc.balanceOf(issuer), issuerBalanceBefore + TOTAL_AMOUNT);
    }

    function test_claim_before_execute_reverts() public {
        uint256 deadline = block.timestamp + 30 days;
        bytes memory params = _buildParams(TOTAL_AMOUNT, deadline);

        vm.prank(issuer);
        uint256 actionId = token.announceAction(CAT.ActionType.CASH_DIVIDEND, params);

        vm.prank(alice);
        vm.expectRevert("DividendModule: not executed");
        dividendModule.claim(actionId);
    }

    // =========================================================================
    //                     PROTOCOL CALLBACK
    // =========================================================================

    function test_registered_protocol_receives_dividend_callback() public {
        vm.prank(issuer);
        token.registerProtocol(address(receiver), keccak256("LENDING"));

        _runDividendLifecycle();

        assertEq(receiver.dividendCallCount(), 1);
        assertEq(receiver.lastDividendAmountPerShare(), AMOUNT_PER_SHARE);
    }

    function test_griefing_protocol_does_not_block_dividend_execution() public {
        receiver.setShouldRevert(true);
        vm.prank(issuer);
        token.registerProtocol(address(receiver), keccak256("LENDING"));

        // Should not revert even if protocol callback reverts
        _runDividendLifecycle();

        // Alice can still claim normally
        vm.prank(alice);
        dividendModule.claim(1);
        assertEq(usdc.balanceOf(alice), 1000e6);
    }

    // =========================================================================
    //                     VALIDATION
    // =========================================================================

    function test_announce_with_insufficient_total_amount_reverts() public {
        // module.validate() throws directly so the module's error propagates,
        // not the outer "ERCA: invalid action params" wrapper.
        uint256 deadline = block.timestamp + 30 days;
        bytes memory params = abi.encode(CAT.CashDividendParams({
            distributionToken: address(usdc),
            amountPerShare: AMOUNT_PER_SHARE,
            totalAmount: 1e6, // way too small
            claimDeadline: deadline
        }));
        vm.prank(issuer);
        vm.expectRevert("DividendModule: insufficient total for all shares");
        token.announceAction(CAT.ActionType.CASH_DIVIDEND, params);
    }

    function test_announce_with_deadline_too_soon_reverts() public {
        // claimDeadline < block.timestamp + 7 days
        uint256 deadline = block.timestamp + 3 days;
        bytes memory params = _buildParams(TOTAL_AMOUNT, deadline);
        vm.prank(issuer);
        vm.expectRevert("DividendModule: deadline too soon");
        token.announceAction(CAT.ActionType.CASH_DIVIDEND, params);
    }

    function test_announce_with_zero_distribution_token_reverts() public {
        uint256 deadline = block.timestamp + 30 days;
        bytes memory params = abi.encode(CAT.CashDividendParams({
            distributionToken: address(0),
            amountPerShare: AMOUNT_PER_SHARE,
            totalAmount: TOTAL_AMOUNT,
            claimDeadline: deadline
        }));
        vm.prank(issuer);
        vm.expectRevert("DividendModule: zero distribution token");
        token.announceAction(CAT.ActionType.CASH_DIVIDEND, params);
    }
}
