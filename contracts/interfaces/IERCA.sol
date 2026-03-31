// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {CorporateActionTypes as CAT} from "./CorporateActionTypes.sol";

/**
 * @title IERCA - Interface for ERC Corporate Actions Token
 * @notice The core token interface extending ERC-20 with corporate action capabilities.
 *
 * Design principles:
 *   1. ERC-20 COMPATIBLE — balanceOf(), transfer(), etc. all work as expected.
 *      The key difference: balanceOf() returns shares × scaleFactor, providing
 *      transparent rebasing without breaking ERC-20 consumers.
 *
 *   2. STANDARD INTERFACE — DeFi protocols implement ICorporateActionReceiver
 *      (one interface, all action types). This token exposes the issuer-facing
 *      functions for managing corporate actions.
 *
 *   3. MODULAR EXECUTION — Corporate actions are executed by pluggable modules
 *      registered with this token. New action types don't require token redeployment.
 *
 *   4. TIMELOCKED GOVERNANCE — All actions follow announce → prepare → execute → settle.
 *      Minimum timelocks prevent flash-attack-style manipulation.
 */
interface IERCA {

    // =========================================================================
    //                      SCALE FACTOR / REBASE
    // =========================================================================

    /**
     * @notice Returns the current scale factor applied to all balance reads.
     * @dev Internal balances are stored as "shares". External balances are
     *      shares × scaleFactor / SCALE_FACTOR_BASE.
     *      Starts at 1e18 (SCALE_FACTOR_BASE). A 2:1 split doubles this to 2e18.
     *      A 1:10 reverse split reduces this to 1e17.
     */
    function scaleFactor() external view returns (uint256);

    /**
     * @notice Returns the raw internal shares for an address.
     * @dev Unlike balanceOf() which returns the adjusted balance,
     *      this returns the immutable share count. Only changes on transfers.
     * @param account The address to query
     * @return shares The raw share balance
     */
    function sharesOf(address account) external view returns (uint256 shares);

    /**
     * @notice Returns total internal shares (does not change with splits).
     */
    function totalShares() external view returns (uint256);

    /**
     * @notice Converts an external token amount to internal shares.
     * @param amount The external token amount
     * @return shares The equivalent internal shares
     */
    function amountToShares(uint256 amount) external view returns (uint256 shares);

    /**
     * @notice Converts internal shares to external token amount.
     * @param shares The internal share count
     * @return amount The equivalent external token amount
     */
    function sharesToAmount(uint256 shares) external view returns (uint256 amount);

    // =========================================================================
    //                     CORPORATE ACTION LIFECYCLE
    // =========================================================================

    /**
     * @notice Returns the current lifecycle state of the token.
     * @dev When no action is in progress, returns ActionState.NONE.
     *      Only one corporate action can be active at a time.
     */
    function currentActionState() external view returns (CAT.ActionState);

    /**
     * @notice Returns the full record for a corporate action by ID.
     * @param actionId The action's sequential ID
     */
    function getAction(uint256 actionId) external view returns (CAT.ActionRecord memory);

    /**
     * @notice Returns the ID of the currently active action (0 if none).
     */
    function activeActionId() external view returns (uint256);

    /**
     * @notice Returns the total number of corporate actions executed.
     */
    function actionCount() external view returns (uint256);

    /**
     * @notice Whether the token is currently in a frozen state due to
     *         an in-progress corporate action.
     */
    function isTransferFrozen() external view returns (bool);

    // =========================================================================
    //                     PROTOCOL REGISTRY
    // =========================================================================

    /**
     * @notice Registers a DeFi protocol that holds this token.
     * @dev Registered protocols receive corporate action callbacks.
     *      Protocols can self-register if they implement ICorporateActionReceiver.
     *      The issuer can also register protocols.
     *
     * @param protocol      Address of the protocol contract
     * @param protocolType  Identifier (e.g., keccak256("UNISWAP_V4"), keccak256("AAVE"))
     */
    function registerProtocol(address protocol, bytes32 protocolType) external;

    /**
     * @notice Removes a protocol from the registry.
     * @param protocol Address to unregister
     */
    function unregisterProtocol(address protocol) external;

    /**
     * @notice Returns registration info for a protocol.
     * @param protocol Address to query
     */
    function getProtocol(address protocol) external view returns (CAT.ProtocolRecord memory);

    /**
     * @notice Returns all registered protocol addresses.
     */
    function getRegisteredProtocols() external view returns (address[] memory);

    /**
     * @notice Checks if an address is a registered protocol with callback support.
     */
    function isRegisteredProtocol(address protocol) external view returns (bool);

    // =========================================================================
    //                     MODULE MANAGEMENT
    // =========================================================================

    /**
     * @notice Registers a corporate action module.
     * @dev Only callable by the issuer/admin role. Modules contain the execution
     *      logic for specific action types.
     *
     * @param actionType    The action type this module handles
     * @param module        Address of the module contract
     */
    function registerModule(CAT.ActionType actionType, address module) external;

    /**
     * @notice Returns the module address for a given action type.
     */
    function getModule(CAT.ActionType actionType) external view returns (address);

    // =========================================================================
    //                        TIMELOCK CONFIGURATION
    // =========================================================================

    /**
     * @notice Returns the minimum delay between announcement and execution.
     * @dev Configurable by governance. Recommended minimum: 48 hours.
     *      Different action types MAY have different minimum delays.
     *
     * @param actionType The action type to query
     * @return delay Minimum delay in seconds
     */
    function getMinimumDelay(CAT.ActionType actionType) external view returns (uint256 delay);

    /**
     * @notice Sets the minimum delay for an action type.
     * @dev Only callable by admin role. Subject to its own timelock.
     */
    function setMinimumDelay(CAT.ActionType actionType, uint256 delay) external;

    // =========================================================================
    //                       CONVERSION (for mergers)
    // =========================================================================

    /**
     * @notice Converts holdings of this token to the merger target token.
     * @dev Only callable when token is in CONVERTED state after a merger.
     *      Burns caller's tokens and transfers equivalent new tokens.
     *
     * @param amount Amount of old tokens to convert (0 = convert all)
     * @return newAmount Amount of new tokens received
     */
    function convert(uint256 amount) external returns (uint256 newAmount);

    // =========================================================================
    //                     BENEFICIAL OWNERSHIP
    // =========================================================================

    /**
     * @notice Returns the beneficial ownership resolver contract, if set.
     * @dev The resolver can look through AMM pools, vaults, etc. to determine
     *      who the end beneficial owners of tokens held by contracts are.
     */
    function beneficialOwnershipResolver() external view returns (address);

    // =========================================================================
    //                     SNAPSHOT SUPPORT
    // =========================================================================

    /**
     * @notice Returns the balance of an address at a specific past block.
     * @dev Uses ERC-20 Votes style checkpointing for historical balances.
     *      Essential for record-date-based distributions.
     *
     * @param account The address to query
     * @param blockNumber The historical block number
     * @return balance The balance at that block (adjusted by scaleFactor at that block)
     */
    function balanceOfAt(address account, uint256 blockNumber) external view returns (uint256 balance);

    /**
     * @notice Returns total supply at a specific past block.
     */
    function totalSupplyAt(uint256 blockNumber) external view returns (uint256);
}
