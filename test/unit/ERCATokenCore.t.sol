// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERCAToken} from "../../contracts/core/ERCAToken.sol";
import {CorporateActionTypes as CAT} from "../../contracts/interfaces/CorporateActionTypes.sol";
import {SplitModule} from "../../contracts/modules/SplitModule.sol";
import {MockReceiver} from "../helpers/MockReceiver.sol";

/// @dev Unit tests for ERCAToken's ERC-20 layer, scale-factor mechanism,
///      role-based access control, protocol registry, and module registration.
///      No corporate action lifecycle is exercised here — that lives in SplitModule.t.sol.
contract ERCATokenCoreTest is Test {
    ERCAToken token;
    SplitModule splitModule; // needed only for registerModule tests

    address issuer = address(0x1);
    address transferAgent = address(0x2);
    address alice = address(0x3);
    address bob = address(0x4);
    address charlie = address(0x5);

    uint256 constant SCALE_BASE = 1e18;

    // Stored in contract storage so the IR optimizer cannot defer or reorder the read.
    uint256 private _setUpBlock;

    function setUp() public {
        token = new ERCAToken("Acme Corp", "ACME", issuer, transferAgent);
        splitModule = new SplitModule();
        // Give alice 1 000 tokens
        vm.prank(issuer);
        token.issue(alice, 1000e18);
        // Capture the block number AFTER the issue so we know alice's checkpoint block.
        _setUpBlock = block.number;
    }

    // =========================================================================
    //                         ERC-20 METADATA
    // =========================================================================

    function test_name() public view {
        assertEq(token.name(), "Acme Corp");
    }

    function test_symbol() public view {
        assertEq(token.symbol(), "ACME");
    }

    function test_decimals() public view {
        assertEq(token.decimals(), 18);
    }

    // =========================================================================
    //                         INITIAL STATE
    // =========================================================================

    function test_scaleFactor_initialised_to_base() public view {
        assertEq(token.scaleFactor(), SCALE_BASE);
    }

    function test_totalShares_equals_issued_amount_at_base_scale() public view {
        // At scaleFactor == 1e18, shares == external amounts.
        assertEq(token.totalShares(), 1000e18);
    }

    function test_balanceOf_reflects_issue() public view {
        assertEq(token.balanceOf(alice), 1000e18);
    }

    function test_totalSupply_reflects_issue() public view {
        assertEq(token.totalSupply(), 1000e18);
    }

    // =========================================================================
    //                         SHARES ↔ AMOUNTS
    // =========================================================================

    function test_amountToShares_at_base_scale_is_identity() public view {
        assertEq(token.amountToShares(500e18), 500e18);
    }

    function test_sharesToAmount_at_base_scale_is_identity() public view {
        assertEq(token.sharesToAmount(500e18), 500e18);
    }

    function test_sharesOf_returns_raw_internal_shares() public view {
        // With scaleFactor == 1e18, sharesOf == balanceOf
        assertEq(token.sharesOf(alice), 1000e18);
    }

    // =========================================================================
    //                         TRANSFERS
    // =========================================================================

    function test_transfer_moves_balance() public {
        vm.prank(alice);
        token.transfer(bob, 300e18);

        assertEq(token.balanceOf(alice), 700e18);
        assertEq(token.balanceOf(bob), 300e18);
        assertEq(token.totalSupply(), 1000e18); // supply unchanged
    }

    function test_transfer_updates_shares() public {
        vm.prank(alice);
        token.transfer(bob, 300e18);

        assertEq(token.sharesOf(alice), 700e18);
        assertEq(token.sharesOf(bob), 300e18);
        assertEq(token.totalShares(), 1000e18);
    }

    function test_transfer_to_zero_reverts() public {
        vm.prank(alice);
        vm.expectRevert("ERCA: transfer to zero");
        token.transfer(address(0), 100e18);
    }

    function test_transfer_insufficient_balance_reverts() public {
        vm.prank(alice);
        vm.expectRevert("ERCA: insufficient balance");
        token.transfer(bob, 1001e18);
    }

    // =========================================================================
    //                         APPROVE / TRANSFERFROM
    // =========================================================================

    function test_approve_sets_allowance() public {
        vm.prank(alice);
        token.approve(bob, 500e18);
        assertEq(token.allowance(alice, bob), 500e18);
    }

    function test_transferFrom_moves_balance_and_decrements_allowance() public {
        vm.prank(alice);
        token.approve(bob, 500e18);

        vm.prank(bob);
        token.transferFrom(alice, charlie, 300e18);

        assertEq(token.balanceOf(alice), 700e18);
        assertEq(token.balanceOf(charlie), 300e18);
        assertEq(token.allowance(alice, bob), 200e18);
    }

    function test_transferFrom_max_allowance_does_not_decrement() public {
        vm.prank(alice);
        token.approve(bob, type(uint256).max);

        vm.prank(bob);
        token.transferFrom(alice, charlie, 100e18);

        assertEq(token.allowance(alice, bob), type(uint256).max);
    }

    function test_transferFrom_insufficient_allowance_reverts() public {
        vm.prank(alice);
        token.approve(bob, 100e18);

        vm.prank(bob);
        vm.expectRevert("ERCA: insufficient allowance");
        token.transferFrom(alice, charlie, 200e18);
    }

    // =========================================================================
    //                         ISSUE / REDEEM
    // =========================================================================

    function test_issue_increases_totalSupply() public {
        vm.prank(issuer);
        token.issue(bob, 500e18);
        assertEq(token.totalSupply(), 1500e18);
    }

    function test_issue_only_issuer_role() public {
        vm.prank(alice);
        vm.expectRevert("ERCA: unauthorized");
        token.issue(bob, 100e18);
    }

    function test_redeem_decreases_balance() public {
        vm.prank(issuer);
        token.redeem(alice, 200e18);
        assertEq(token.balanceOf(alice), 800e18);
        assertEq(token.totalSupply(), 800e18);
    }

    function test_redeem_only_issuer_role() public {
        vm.prank(alice);
        vm.expectRevert("ERCA: unauthorized");
        token.redeem(alice, 100e18);
    }

    function test_redeem_insufficient_balance_reverts() public {
        vm.prank(issuer);
        vm.expectRevert("ERCA: insufficient balance");
        token.redeem(alice, 2000e18);
    }

    function test_issue_redeem_totalShares_invariant() public {
        uint256 sharesBefore = token.totalShares();

        vm.startPrank(issuer);
        token.issue(bob, 500e18);
        assertEq(token.totalShares(), sharesBefore + 500e18);

        token.redeem(bob, 500e18);
        assertEq(token.totalShares(), sharesBefore);
        vm.stopPrank();
    }

    // =========================================================================
    //                         SNAPSHOT (balanceOfAt)
    // =========================================================================

    function test_balanceOfAt_returns_balance_at_past_block() public {
        // _setUpBlock is a storage read — the IR optimizer cannot defer it.
        uint256 issueBlock = _setUpBlock;
        vm.roll(issueBlock + 1);

        vm.prank(alice);
        token.transfer(bob, 400e18);

        assertEq(token.balanceOfAt(alice, issueBlock), 1000e18);
    }

    function test_balanceOfAt_returns_zero_before_any_balance() public view {
        assertEq(token.balanceOfAt(charlie, 0), 0);
    }

    function test_totalSupplyAt_returns_historical_supply() public {
        uint256 issueBlock = _setUpBlock;
        vm.roll(issueBlock + 1);

        vm.prank(issuer);
        token.issue(bob, 500e18);

        assertEq(token.totalSupplyAt(issueBlock), 1000e18);
        assertEq(token.totalSupply(), 1500e18);
    }

    // =========================================================================
    //                         ROLE MANAGEMENT
    // =========================================================================

    function test_grantRole_only_admin() public {
        // Cache role constant BEFORE vm.prank — the view call would otherwise
        // consume the prank instead of the actual grantRole call.
        bytes32 role = token.ISSUER_ROLE();
        vm.prank(alice);
        vm.expectRevert("ERCA: unauthorized");
        token.grantRole(role, bob);
    }

    function test_grantRole_enables_role() public {
        bytes32 role = token.ISSUER_ROLE();
        vm.prank(issuer); // issuer also holds ADMIN_ROLE
        token.grantRole(role, charlie);
        assertTrue(token.hasRole(role, charlie));
    }

    function test_revokeRole_disables_role() public {
        bytes32 role = token.TRANSFER_AGENT_ROLE();
        vm.prank(issuer);
        token.revokeRole(role, transferAgent);
        assertFalse(token.hasRole(role, transferAgent));
    }

    // =========================================================================
    //                         MODULE MANAGEMENT
    // =========================================================================

    function test_registerModule_stores_module_address() public {
        vm.prank(issuer);
        token.registerModule(CAT.ActionType.SPLIT, address(splitModule));
        assertEq(token.getModule(CAT.ActionType.SPLIT), address(splitModule));
    }

    function test_registerModule_only_admin() public {
        vm.prank(alice);
        vm.expectRevert("ERCA: unauthorized");
        token.registerModule(CAT.ActionType.SPLIT, address(splitModule));
    }

    function test_registerModule_zero_address_reverts() public {
        vm.prank(issuer);
        vm.expectRevert("ERCA: zero address");
        token.registerModule(CAT.ActionType.SPLIT, address(0));
    }

    // =========================================================================
    //                         PROTOCOL REGISTRY
    // =========================================================================

    function test_registerProtocol_by_issuer() public {
        MockReceiver receiver = new MockReceiver();
        vm.prank(issuer);
        token.registerProtocol(address(receiver), keccak256("AMM"));

        CAT.ProtocolRecord memory rec = token.getProtocol(address(receiver));
        assertTrue(rec.isRegistered);
        assertTrue(rec.supportsCallbacks);
        assertEq(rec.protocolType, keccak256("AMM"));
    }

    function test_registerProtocol_self_registration() public {
        MockReceiver receiver = new MockReceiver();
        // Protocol registers itself
        vm.prank(address(receiver));
        token.registerProtocol(address(receiver), keccak256("VAULT"));

        assertTrue(token.getProtocol(address(receiver)).isRegistered);
    }

    function test_registerProtocol_duplicate_reverts() public {
        MockReceiver receiver = new MockReceiver();
        vm.prank(issuer);
        token.registerProtocol(address(receiver), keccak256("AMM"));

        vm.prank(issuer);
        vm.expectRevert("ERCA: already registered");
        token.registerProtocol(address(receiver), keccak256("AMM"));
    }

    function test_unregisterProtocol_removes_from_list() public {
        MockReceiver receiver = new MockReceiver();
        vm.prank(issuer);
        token.registerProtocol(address(receiver), keccak256("AMM"));

        vm.prank(issuer);
        token.unregisterProtocol(address(receiver));

        assertFalse(token.getProtocol(address(receiver)).isRegistered);
        assertEq(token.getRegisteredProtocols().length, 0);
    }

    function test_unregister_not_registered_reverts() public {
        vm.prank(issuer);
        vm.expectRevert("ERCA: not registered");
        token.unregisterProtocol(alice);
    }

    function test_max_protocols_cap_enforced() public {
        // _checkCallbackSupport uses try/catch on supportsCorporateActions(),
        // but Solidity's extcodesize check fires *before* the staticcall for EOAs,
        // which isn't catchable. We vm.etch minimal bytecode onto each address so
        // the call can succeed (returning 0 bytes → supportsCallbacks = false).
        MockReceiver template = new MockReceiver();
        bytes memory code = address(template).code;

        vm.startPrank(issuer);
        for (uint256 i = 0; i < 256; i++) {
            address p = address(uint160(0x1000 + i));
            vm.etch(p, code);
            token.registerProtocol(p, keccak256("TEST"));
        }
        vm.stopPrank();

        address overflow = address(uint160(0x2000));
        vm.etch(overflow, code);
        vm.prank(issuer);
        vm.expectRevert("ERCA: max protocols reached");
        token.registerProtocol(overflow, keccak256("TEST"));
    }

    // =========================================================================
    //                         TIMELOCK CONFIG
    // =========================================================================

    function test_setMinimumDelay_updates_delay() public {
        vm.prank(issuer);
        token.setMinimumDelay(CAT.ActionType.SPLIT, 72 hours);
        assertEq(token.getMinimumDelay(CAT.ActionType.SPLIT), 72 hours);
    }

    function test_setMinimumDelay_only_admin() public {
        vm.prank(alice);
        vm.expectRevert("ERCA: unauthorized");
        token.setMinimumDelay(CAT.ActionType.SPLIT, 72 hours);
    }

    function test_setMinimumDelay_too_short_reverts() public {
        vm.prank(issuer);
        vm.expectRevert("ERCA: delay too short");
        token.setMinimumDelay(CAT.ActionType.SPLIT, 30 minutes);
    }
}
