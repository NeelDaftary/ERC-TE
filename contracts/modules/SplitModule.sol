// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {CorporateActionTypes as CAT} from "../interfaces/CorporateActionTypes.sol";
import {ICorporateActionModule} from "../interfaces/ICorporateActionModule.sol";
import {ICorporateActionReceiver} from "../interfaces/ICorporateActionReceiver.sol";
import {IERCA} from "../interfaces/IERCA.sol";

/**
 * @title SplitModule
 * @notice Handles stock splits and reverse splits for ERC-CA tokens.
 *
 * MECHANISM:
 *   A stock split modifies the token's scaleFactor without changing anyone's
 *   internal share balance. This means:
 *
 *   - Forward split (2:1): scaleFactor doubles → balanceOf() returns 2× more
 *   - Reverse split (1:10): scaleFactor divides by 10 → balanceOf() returns 1/10
 *
 *   Because balanceOf() is the only function DeFi protocols call, and it
 *   automatically adjusts via scaleFactor, most ERC-20 consumers see the
 *   correct post-split balance without any changes.
 *
 * WHY CALLBACKS ARE STILL NEEDED:
 *   While balanceOf() auto-adjusts, DeFi protocols cache state internally:
 *   - AMMs cache pool reserves → must sync after split
 *   - Lending protocols track collateral values → must update oracle refs
 *   - Perps track per-unit prices → must adjust funding rates
 *   - Options have hardcoded strikes → must adjust strike prices
 *
 * EXECUTION FLOW:
 *   1. Issuer announces split with (numerator, denominator)
 *   2. After timelock, issuer executes
 *   3. Module updates scaleFactor on the token
 *   4. Module calls onSplit() on all registered protocols
 *   5. Action settles
 *
 * SAFETY:
 *   - Transfers are FROZEN during execution (prevents arbitrage)
 *   - Maximum split ratio enforced (prevent overflow/underflow)
 *   - Reverse splits handle fractional shares via rounding rules
 */
contract SplitModule is ICorporateActionModule {

    // =========================================================================
    //                          CONSTANTS
    // =========================================================================

    uint256 public constant MAX_SPLIT_RATIO = 1000; // Max 1000:1 split
    uint256 public constant SCALE_FACTOR_BASE = 1e18;

    // =========================================================================
    //                     ICorporateActionModule
    // =========================================================================

    function actionType() external pure override returns (CAT.ActionType) {
        return CAT.ActionType.SPLIT;
    }

    function validate(
        address token,
        bytes calldata params
    ) external view override returns (bool) {
        CAT.SplitParams memory splitParams = abi.decode(params, (CAT.SplitParams));

        // Basic sanity
        require(splitParams.numerator > 0, "SplitModule: zero numerator");
        require(splitParams.denominator > 0, "SplitModule: zero denominator");
        require(splitParams.numerator != splitParams.denominator, "SplitModule: 1:1 is not a split");

        // Prevent extreme ratios
        if (splitParams.numerator > splitParams.denominator) {
            // Forward split
            require(
                splitParams.numerator / splitParams.denominator <= MAX_SPLIT_RATIO,
                "SplitModule: ratio too extreme"
            );
        } else {
            // Reverse split
            require(
                splitParams.denominator / splitParams.numerator <= MAX_SPLIT_RATIO,
                "SplitModule: ratio too extreme"
            );
        }

        // Check that resulting scaleFactor won't overflow
        uint256 currentScale = IERCA(token).scaleFactor();
        uint256 newScale = (currentScale * splitParams.numerator) / splitParams.denominator;
        require(newScale > 0, "SplitModule: would result in zero scale");
        require(newScale < type(uint128).max, "SplitModule: would overflow");

        return true;
    }

    function prepare(
        address /* token */,
        uint256 /* actionId */,
        bytes calldata /* params */
    ) external override {
        // Splits don't need preparation — no tokens to deploy, no pools to set up.
        // The prepare phase is used by the timelock window for protocols to adjust.
    }

    function execute(
        address token,
        uint256 actionId,
        bytes calldata params
    ) external override returns (bool) {
        CAT.SplitParams memory splitParams = abi.decode(params, (CAT.SplitParams));

        // 1. Calculate new scale factor
        uint256 currentScale = IERCA(token).scaleFactor();
        uint256 newScale = (currentScale * splitParams.numerator) / splitParams.denominator;

        // 2. Update scale factor on the token (this is the core state change)
        //    After this call, ALL balanceOf() reads return the split-adjusted value
        ERCATokenInterface(token).updateScaleFactor(newScale);

        // 3. Get the record block from the action
        CAT.ActionRecord memory action = IERCA(token).getAction(actionId);
        uint256 recordBlock = action.recordBlock;

        // 4. Notify all registered protocols
        address[] memory protocols = ERCATokenInterface(token).getCallbackProtocols();
        bytes memory callbackData = abi.encode(splitParams);

        for (uint256 i = 0; i < protocols.length; i++) {
            try ICorporateActionReceiver(protocols[i]).onSplit(
                token,
                splitParams.numerator,
                splitParams.denominator,
                recordBlock,
                callbackData
            ) returns (bytes4 selector) {
                require(
                    selector == ICorporateActionReceiver.onSplit.selector,
                    "SplitModule: invalid callback return"
                );
            } catch (bytes memory reason) {
                // Emit failure event but don't revert — other protocols shouldn't be blocked
                emit CAT.ActionFailed(actionId, protocols[i], reason);
            }
        }

        emit CAT.SplitExecuted(actionId, splitParams.numerator, splitParams.denominator, newScale);

        return true;
    }

    function cancel(
        address /* token */,
        uint256 /* actionId */,
        bytes calldata /* params */
    ) external override {
        // No cleanup needed for splits
    }

    function requiresTransferFreeze() external pure override returns (bool) {
        return true; // Transfers MUST be frozen during a split to prevent arbitrage
    }

    function recommendedDelay() external pure override returns (uint256) {
        return 48 hours;
    }

    function description() external pure override returns (string memory) {
        return "ERC-CA Split Module: Handles forward and reverse stock splits via scaleFactor adjustment";
    }
}

/**
 * @dev Minimal interface for module→token state mutations.
 *      The full ERCAToken exposes these functions with onlyModule access control.
 */
interface ERCATokenInterface {
    function updateScaleFactor(uint256 newScaleFactor) external;
    function getCallbackProtocols() external view returns (address[] memory);
}
