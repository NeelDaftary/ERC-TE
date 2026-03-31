// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {CorporateActionTypes as CAT} from "./CorporateActionTypes.sol";

/**
 * @title ICorporateActionModule
 * @notice Interface for corporate action execution modules.
 *
 * Each module handles one type of corporate action (splits, dividends, etc.).
 * Modules are registered with the token contract and invoked by the dispatcher.
 *
 * The modular design means:
 *   - Issuers deploy only the modules they need
 *   - New action types can be added without redeploying the token
 *   - Each module can be independently audited and upgraded
 *   - Modules are stateless — they read/write state on the token contract
 *
 * Execution flow:
 *   1. Issuer calls token.announceAction(type, params)
 *   2. Token routes to module.validate(params) for pre-checks
 *   3. After timelock, issuer calls token.executeAction(actionId)
 *   4. Token calls module.execute(actionId, params)
 *   5. Module modifies token state and triggers protocol callbacks
 *   6. Token marks action as SETTLED
 */
interface ICorporateActionModule {

    /**
     * @notice Returns the action type this module handles.
     */
    function actionType() external pure returns (CAT.ActionType);

    /**
     * @notice Validates the parameters for an action before announcement.
     * @dev MUST revert if parameters are invalid.
     *      Called during announceAction() to ensure the action is well-formed.
     *
     * @param token     Address of the ERC-CA token
     * @param params    ABI-encoded action-specific parameters
     * @return valid    True if parameters are valid
     */
    function validate(address token, bytes calldata params) external view returns (bool valid);

    /**
     * @notice Prepares the action during the PREPARING phase.
     * @dev Called when the action transitions from ANNOUNCED to PREPARING.
     *      May set up distribution pools, deploy child tokens, etc.
     *      This is where expensive setup work happens.
     *
     * @param token     Address of the ERC-CA token
     * @param actionId  The action's sequential ID
     * @param params    ABI-encoded action-specific parameters
     */
    function prepare(address token, uint256 actionId, bytes calldata params) external;

    /**
     * @notice Executes the corporate action.
     * @dev Called when the timelock has elapsed and the issuer triggers execution.
     *      This function MUST:
     *      1. Modify token state (scaleFactor, supply, etc.)
     *      2. Trigger callbacks on all registered protocols
     *      3. Set up any post-action claim mechanisms
     *
     * @param token     Address of the ERC-CA token
     * @param actionId  The action's sequential ID
     * @param params    ABI-encoded action-specific parameters
     * @return success  True if execution completed successfully
     */
    function execute(address token, uint256 actionId, bytes calldata params) external returns (bool success);

    /**
     * @notice Handles cancellation cleanup if an action is cancelled.
     * @dev Called when an action is cancelled during ANNOUNCED or PREPARING.
     *      Should clean up any state set during prepare().
     *
     * @param token     Address of the ERC-CA token
     * @param actionId  The action's sequential ID
     * @param params    ABI-encoded action-specific parameters
     */
    function cancel(address token, uint256 actionId, bytes calldata params) external;

    /**
     * @notice Returns whether this module requires transfer freezing during execution.
     * @dev Splits and mergers typically require freezing. Dividends may not.
     */
    function requiresTransferFreeze() external pure returns (bool);

    /**
     * @notice Returns the recommended minimum timelock for this action type.
     * @dev The token contract may override this with a longer delay.
     * @return delay Recommended minimum delay in seconds
     */
    function recommendedDelay() external pure returns (uint256 delay);

    /**
     * @notice Returns a human-readable description of the module.
     */
    function description() external pure returns (string memory);
}
