// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERCAToken} from "../../contracts/core/ERCAToken.sol";
import {SplitModule} from "../../contracts/modules/SplitModule.sol";
import {CorporateActionTypes as CAT} from "../../contracts/interfaces/CorporateActionTypes.sol";
import {MockReceiver} from "../helpers/MockReceiver.sol";

/// @dev Tests for the full split lifecycle: announce → wait → execute → settle.
///      Covers scale factor arithmetic, lifecycle state machine enforcement,
///      protocol callback delivery, and failure isolation.
contract SplitModuleTest is Test {
    ERCAToken token;
    SplitModule splitModule;
    MockReceiver receiver;

    address issuer = address(0x1);
    address alice = address(0x2);
    address bob = address(0x3);

    uint256 constant SCALE_BASE = 1e18;
    uint256 constant SPLIT_DELAY = 48 hours;

    function setUp() public {
        token = new ERCAToken("Acme Corp", "ACME", issuer, address(0));
        splitModule = new SplitModule();
        receiver = new MockReceiver();

        vm.startPrank(issuer);
        token.registerModule(CAT.ActionType.SPLIT, address(splitModule));
        token.issue(alice, 1000e18);
        token.issue(bob, 500e18);
        vm.stopPrank();
    }

    // =========================================================================
    //                     HELPERS
    // =========================================================================

    function _announceAndExecuteSplit(uint256 num, uint256 den) internal returns (uint256 actionId) {
        bytes memory params = abi.encode(CAT.SplitParams({numerator: num, denominator: den}));
        vm.prank(issuer);
        actionId = token.announceAction(CAT.ActionType.SPLIT, params);
        vm.warp(block.timestamp + SPLIT_DELAY + 1);
        vm.prank(issuer);
        token.executeAction(actionId);
    }

    // =========================================================================
    //                     SCALE FACTOR ARITHMETIC
    // =========================================================================

    function test_forward_split_doubles_balance() public {
        _announceAndExecuteSplit(2, 1);
        assertEq(token.balanceOf(alice), 2000e18);
        assertEq(token.balanceOf(bob), 1000e18);
    }

    function test_forward_split_doubles_total_supply() public {
        uint256 supplyBefore = token.totalSupply();
        _announceAndExecuteSplit(2, 1);
        assertEq(token.totalSupply(), supplyBefore * 2);
    }

    function test_forward_split_does_not_change_shares() public {
        uint256 aliceSharesBefore = token.sharesOf(alice);
        uint256 totalSharesBefore = token.totalShares();
        _announceAndExecuteSplit(2, 1);
        // Internal shares must be UNCHANGED — only scaleFactor changes
        assertEq(token.sharesOf(alice), aliceSharesBefore);
        assertEq(token.totalShares(), totalSharesBefore);
    }

    function test_forward_split_scale_factor_doubles() public {
        _announceAndExecuteSplit(2, 1);
        assertEq(token.scaleFactor(), SCALE_BASE * 2);
    }

    function test_reverse_split_halves_balance() public {
        _announceAndExecuteSplit(1, 2);
        assertEq(token.balanceOf(alice), 500e18);
        assertEq(token.balanceOf(bob), 250e18);
    }

    function test_reverse_split_halves_total_supply() public {
        uint256 supplyBefore = token.totalSupply();
        _announceAndExecuteSplit(1, 2);
        assertEq(token.totalSupply(), supplyBefore / 2);
    }

    function test_three_to_one_split() public {
        _announceAndExecuteSplit(3, 1);
        assertEq(token.balanceOf(alice), 3000e18);
        assertEq(token.scaleFactor(), SCALE_BASE * 3);
    }

    function test_compound_splits_multiply_scale_factor() public {
        // 2:1 then 3:1 → effective 6:1
        _announceAndExecuteSplit(2, 1);
        _announceAndExecuteSplit(3, 1);

        assertEq(token.scaleFactor(), SCALE_BASE * 6);
        assertEq(token.balanceOf(alice), 6000e18);
        // Shares still unchanged
        assertEq(token.totalShares(), 1500e18);
    }

    function test_scale_factor_never_zero() public {
        // 1:10 reverse split should not push scale to zero from base
        _announceAndExecuteSplit(1, 10);
        assertGt(token.scaleFactor(), 0);
    }

    function test_split_proportional_across_holders() public {
        // Both holders should scale by the same factor
        uint256 aliceBefore = token.balanceOf(alice);
        uint256 bobBefore = token.balanceOf(bob);

        _announceAndExecuteSplit(3, 1);

        assertEq(token.balanceOf(alice), aliceBefore * 3);
        assertEq(token.balanceOf(bob), bobBefore * 3);
    }

    // =========================================================================
    //                     TIMELOCK ENFORCEMENT
    // =========================================================================

    function test_execute_before_timelock_reverts() public {
        bytes memory params = abi.encode(CAT.SplitParams({numerator: 2, denominator: 1}));
        vm.prank(issuer);
        uint256 actionId = token.announceAction(CAT.ActionType.SPLIT, params);

        // Only 1 second into the 48-hour window
        vm.warp(block.timestamp + 1);
        vm.prank(issuer);
        vm.expectRevert("ERCA: timelock not elapsed");
        token.executeAction(actionId);
    }

    function test_execute_exactly_at_timelock_succeeds() public {
        bytes memory params = abi.encode(CAT.SplitParams({numerator: 2, denominator: 1}));
        vm.prank(issuer);
        uint256 actionId = token.announceAction(CAT.ActionType.SPLIT, params);

        vm.warp(block.timestamp + SPLIT_DELAY);
        vm.prank(issuer);
        token.executeAction(actionId);

        assertEq(uint8(token.getAction(actionId).state), uint8(CAT.ActionState.SETTLED));
    }

    function test_announce_requires_issuer_role() public {
        bytes memory params = abi.encode(CAT.SplitParams({numerator: 2, denominator: 1}));
        vm.prank(alice);
        vm.expectRevert("ERCA: unauthorized");
        token.announceAction(CAT.ActionType.SPLIT, params);
    }

    function test_execute_requires_issuer_role() public {
        bytes memory params = abi.encode(CAT.SplitParams({numerator: 2, denominator: 1}));
        vm.prank(issuer);
        uint256 actionId = token.announceAction(CAT.ActionType.SPLIT, params);

        vm.warp(block.timestamp + SPLIT_DELAY + 1);
        vm.prank(alice);
        vm.expectRevert("ERCA: unauthorized");
        token.executeAction(actionId);
    }

    function test_announce_requires_module_registered() public {
        // Deploy fresh token with NO modules registered
        ERCAToken fresh = new ERCAToken("Fresh", "FRS", issuer, address(0));
        bytes memory params = abi.encode(CAT.SplitParams({numerator: 2, denominator: 1}));

        vm.prank(issuer);
        vm.expectRevert("ERCA: no module for action type");
        fresh.announceAction(CAT.ActionType.SPLIT, params);
    }

    // =========================================================================
    //                     LIFECYCLE STATE MACHINE
    // =========================================================================

    function test_action_state_transitions_announced_to_settled() public {
        bytes memory params = abi.encode(CAT.SplitParams({numerator: 2, denominator: 1}));
        vm.prank(issuer);
        uint256 actionId = token.announceAction(CAT.ActionType.SPLIT, params);

        assertEq(uint8(token.getAction(actionId).state), uint8(CAT.ActionState.ANNOUNCED));
        assertEq(token.activeActionId(), actionId);

        vm.warp(block.timestamp + SPLIT_DELAY + 1);
        vm.prank(issuer);
        token.executeAction(actionId);

        assertEq(uint8(token.getAction(actionId).state), uint8(CAT.ActionState.SETTLED));
        assertEq(token.activeActionId(), 0); // cleared after settlement
    }

    function test_only_one_action_at_a_time() public {
        bytes memory params = abi.encode(CAT.SplitParams({numerator: 2, denominator: 1}));
        vm.startPrank(issuer);
        token.announceAction(CAT.ActionType.SPLIT, params);

        // Second announce should revert — action already in progress
        vm.expectRevert("ERCA: action in progress");
        token.announceAction(CAT.ActionType.SPLIT, params);
        vm.stopPrank();
    }

    function test_cancel_clears_active_action() public {
        bytes memory params = abi.encode(CAT.SplitParams({numerator: 2, denominator: 1}));
        vm.prank(issuer);
        uint256 actionId = token.announceAction(CAT.ActionType.SPLIT, params);

        vm.prank(issuer);
        token.cancelAction(actionId, "wrong ratio");

        assertEq(uint8(token.getAction(actionId).state), uint8(CAT.ActionState.CANCELLED));
        assertEq(token.activeActionId(), 0);
    }

    function test_cancel_allows_new_action_afterwards() public {
        bytes memory params = abi.encode(CAT.SplitParams({numerator: 2, denominator: 1}));
        vm.prank(issuer);
        uint256 firstId = token.announceAction(CAT.ActionType.SPLIT, params);

        vm.prank(issuer);
        token.cancelAction(firstId, "changed mind");

        // Should be able to announce a fresh action
        vm.prank(issuer);
        uint256 secondId = token.announceAction(CAT.ActionType.SPLIT, params);
        assertEq(secondId, 2);
    }

    function test_cancel_after_settle_reverts() public {
        uint256 actionId = _announceAndExecuteSplit(2, 1);

        vm.prank(issuer);
        vm.expectRevert("ERCA: cannot cancel in current state");
        token.cancelAction(actionId, "too late");
    }

    function test_action_count_increments() public {
        bytes memory params = abi.encode(CAT.SplitParams({numerator: 2, denominator: 1}));

        vm.prank(issuer);
        uint256 firstId = token.announceAction(CAT.ActionType.SPLIT, params);
        vm.prank(issuer);
        token.cancelAction(firstId, "reset");

        vm.prank(issuer);
        uint256 secondId = token.announceAction(CAT.ActionType.SPLIT, params);

        assertEq(firstId, 1);
        assertEq(secondId, 2);
        assertEq(token.actionCount(), 2);
    }

    function test_execute_settles_and_records_timestamp() public {
        bytes memory params = abi.encode(CAT.SplitParams({numerator: 2, denominator: 1}));
        vm.prank(issuer);
        uint256 actionId = token.announceAction(CAT.ActionType.SPLIT, params);

        uint256 executeTime = block.timestamp + SPLIT_DELAY + 1;
        vm.warp(executeTime);
        vm.prank(issuer);
        token.executeAction(actionId);

        CAT.ActionRecord memory action = token.getAction(actionId);
        assertEq(action.settledAt, executeTime);
        assertEq(action.initiator, issuer);
    }

    // =========================================================================
    //                     VALIDATION REJECTIONS
    // =========================================================================

    function test_announce_1_to_1_split_reverts() public {
        // module.validate() throws directly, so the module's own error propagates —
        // not the outer "ERCA: invalid action params" wrapper.
        bytes memory params = abi.encode(CAT.SplitParams({numerator: 1, denominator: 1}));
        vm.prank(issuer);
        vm.expectRevert("SplitModule: 1:1 is not a split");
        token.announceAction(CAT.ActionType.SPLIT, params);
    }

    function test_announce_zero_numerator_reverts() public {
        bytes memory params = abi.encode(CAT.SplitParams({numerator: 0, denominator: 1}));
        vm.prank(issuer);
        vm.expectRevert("SplitModule: zero numerator");
        token.announceAction(CAT.ActionType.SPLIT, params);
    }

    function test_announce_zero_denominator_reverts() public {
        bytes memory params = abi.encode(CAT.SplitParams({numerator: 2, denominator: 0}));
        vm.prank(issuer);
        vm.expectRevert("SplitModule: zero denominator");
        token.announceAction(CAT.ActionType.SPLIT, params);
    }

    // =========================================================================
    //                     PROTOCOL CALLBACKS
    // =========================================================================

    function test_registered_protocol_receives_split_callback() public {
        vm.prank(issuer);
        token.registerProtocol(address(receiver), keccak256("AMM"));

        _announceAndExecuteSplit(2, 1);

        assertEq(receiver.splitCallCount(), 1);
        assertEq(receiver.lastSplitNumerator(), 2);
        assertEq(receiver.lastSplitDenominator(), 1);
    }

    function test_callback_passes_correct_ratio_for_3_to_1() public {
        vm.prank(issuer);
        token.registerProtocol(address(receiver), keccak256("AMM"));

        _announceAndExecuteSplit(3, 1);

        assertEq(receiver.lastSplitNumerator(), 3);
        assertEq(receiver.lastSplitDenominator(), 1);
    }

    function test_announce_notifies_registered_protocols() public {
        vm.prank(issuer);
        token.registerProtocol(address(receiver), keccak256("AMM"));

        bytes memory params = abi.encode(CAT.SplitParams({numerator: 2, denominator: 1}));
        vm.prank(issuer);
        token.announceAction(CAT.ActionType.SPLIT, params);

        // onActionAnnounced should have fired
        assertEq(receiver.announcedCallCount(), 1);
    }

    function test_griefing_protocol_does_not_block_split() public {
        // A malicious receiver that reverts in onSplit
        receiver.setShouldRevert(true);
        vm.prank(issuer);
        token.registerProtocol(address(receiver), keccak256("AMM"));

        // executeAction should still succeed despite the callback revert
        _announceAndExecuteSplit(2, 1);

        // Split still took effect
        assertEq(token.scaleFactor(), SCALE_BASE * 2);
        assertEq(token.balanceOf(alice), 2000e18);
    }

    function test_multiple_protocols_all_notified() public {
        MockReceiver receiver2 = new MockReceiver();
        MockReceiver receiver3 = new MockReceiver();

        vm.startPrank(issuer);
        token.registerProtocol(address(receiver), keccak256("AMM"));
        token.registerProtocol(address(receiver2), keccak256("LENDING"));
        token.registerProtocol(address(receiver3), keccak256("VAULT"));
        vm.stopPrank();

        _announceAndExecuteSplit(2, 1);

        assertEq(receiver.splitCallCount(), 1);
        assertEq(receiver2.splitCallCount(), 1);
        assertEq(receiver3.splitCallCount(), 1);
    }

    function test_unregistered_protocol_receives_no_callback() public {
        // Register then unregister
        vm.startPrank(issuer);
        token.registerProtocol(address(receiver), keccak256("AMM"));
        token.unregisterProtocol(address(receiver));
        vm.stopPrank();

        _announceAndExecuteSplit(2, 1);
        assertEq(receiver.splitCallCount(), 0);
    }

    // =========================================================================
    //                     TOTAL SUPPLY INVARIANT
    // =========================================================================

    function test_totalSupply_proportional_to_scale_factor() public {
        uint256 initialSupply = token.totalSupply();
        uint256 initialScale = token.scaleFactor();

        _announceAndExecuteSplit(3, 1);

        uint256 newSupply = token.totalSupply();
        uint256 newScale = token.scaleFactor();

        // supply should scale proportionally
        assertEq(newSupply * initialScale, initialSupply * newScale);
    }

    function test_sum_of_balances_equals_total_supply_after_split() public {
        _announceAndExecuteSplit(2, 1);
        assertEq(
            token.balanceOf(alice) + token.balanceOf(bob),
            token.totalSupply()
        );
    }
}
