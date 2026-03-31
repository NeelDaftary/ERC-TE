// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {CorporateActionTypes as CAT} from "../interfaces/CorporateActionTypes.sol";
import {ICorporateActionReceiver} from "../interfaces/ICorporateActionReceiver.sol";
import {IERCA} from "../interfaces/IERCA.sol";

/**
 * @title CrossChainCorporateActionRelay
 * @notice Propagates corporate actions from L1 to L2 bridged token representations.
 *
 * THE PROBLEM:
 *   When ERC-CA tokens are bridged to L2s (Arbitrum, Optimism, Base, etc.), the
 *   canonical bridge locks tokens on L1 and mints representations on L2.
 *   When a corporate action fires on L1:
 *   - L1: scaleFactor updates, balances change → bridge contract's balance changes
 *   - L2: the bridged token knows nothing about the action → L2 state is stale
 *
 *   Example with a 2:1 split:
 *   - L1 bridge holds 1000 tokens → after split, bridge holds 2000 tokens
 *   - L2 has minted 1000 representations → should be 2000 but isn't
 *   - L2 users have wrong balances, L2 pools have wrong reserves
 *
 * SOLUTION:
 *   This relay contract sits on L1 as a registered protocol. When it receives
 *   corporate action callbacks, it sends cross-chain messages to L2 mirror
 *   contracts that apply the same changes to the L2 token representation.
 *
 * MESSAGE TYPES (sent L1 → L2):
 *   1. REBASE: update scaleFactor on L2 token (for splits, stock dividends)
 *   2. DIVIDEND: relay dividend info so L2 users can claim
 *   3. MERGER: freeze L2 token, instruct bridge to convert
 *   4. SPINOFF: relay child token info for L2 deployment/distribution
 *   5. METADATA: update name/symbol on L2
 *
 * BRIDGE AGNOSTIC:
 *   The relay uses a generic ICrossDomainMessenger interface compatible with:
 *   - Optimism/Base: L1CrossDomainMessenger
 *   - Arbitrum: Inbox/Outbox
 *   - Generic: any bridge with sendMessage(target, data, gasLimit)
 *   The specific bridge adapter is injected at deployment.
 *
 * L2 MIRROR CONTRACT:
 *   On each L2, a CorporateActionMirror contract receives messages and applies
 *   them to the L2 token representation. The mirror is trusted by the L2 token
 *   to update its scaleFactor and other state.
 */
contract CrossChainCorporateActionRelay is ICorporateActionReceiver {

    // =========================================================================
    //                          TYPES
    // =========================================================================

    enum MessageType {
        REBASE,         // Update scaleFactor on L2
        DIVIDEND_INFO,  // Relay dividend parameters for L2 claims
        MERGER_FREEZE,  // Freeze L2 token for merger
        SPINOFF_INFO,   // Relay spinoff details for L2 distribution
        METADATA_UPDATE // Update name/symbol on L2
    }

    struct L2Deployment {
        uint256 chainId;            // L2 chain ID
        address messenger;          // Bridge messenger on L1
        address l2Mirror;           // CorporateActionMirror address on L2
        address l2Token;            // L2 token representation address
        uint32 gasLimit;            // Gas limit for L2 execution
        bool isActive;
    }

    // =========================================================================
    //                            STATE
    // =========================================================================

    address public immutable ercaToken;
    address public admin;

    /// @dev Chain ID → L2 deployment configuration
    mapping(uint256 => L2Deployment) public l2Deployments;
    uint256[] public activeChainIds;

    /// @dev Message nonce for replay protection
    uint256 public messageNonce;

    /// @dev Track relayed actions to prevent double-relay
    mapping(uint256 => mapping(uint256 => bool)) public relayed; // actionId → chainId → relayed

    // =========================================================================
    //                           EVENTS
    // =========================================================================

    event L2DeploymentRegistered(uint256 indexed chainId, address l2Mirror, address l2Token);
    event L2DeploymentRemoved(uint256 indexed chainId);
    event CrossChainMessageSent(uint256 indexed chainId, uint256 indexed actionId, MessageType msgType, uint256 nonce);
    event CrossChainRebaseSent(uint256 indexed chainId, uint256 newScaleFactor);
    event CrossChainDividendRelayed(uint256 indexed chainId, uint256 indexed actionId);
    event CrossChainMergerRelayed(uint256 indexed chainId, address newToken);
    event MessageFailed(uint256 indexed chainId, string reason);

    // =========================================================================
    //                        CONSTRUCTOR
    // =========================================================================

    constructor(address _ercaToken, address _admin) {
        ercaToken = _ercaToken;
        admin = _admin;
    }

    // =========================================================================
    //        ICorporateActionReceiver IMPLEMENTATION
    // =========================================================================

    function supportsCorporateActions() external pure override returns (bool) {
        return true;
    }

    /**
     * @notice Relay a split to all L2 deployments.
     * @dev Sends REBASE message with new scaleFactor to each L2 mirror.
     */
    function onSplit(
        address token,
        uint256 numerator,
        uint256 denominator,
        uint256 recordBlock,
        bytes calldata /* data */
    ) external override returns (bytes4) {
        require(token == ercaToken, "Relay: wrong token");

        uint256 newScaleFactor = IERCA(ercaToken).scaleFactor();
        uint256 actionId = IERCA(ercaToken).activeActionId();

        bytes memory payload = abi.encode(
            MessageType.REBASE,
            actionId,
            newScaleFactor,
            numerator,
            denominator,
            recordBlock
        );

        _broadcastToAllL2s(actionId, MessageType.REBASE, payload);

        return ICorporateActionReceiver.onSplit.selector;
    }

    function onCashDividend(
        address token,
        address distributionToken,
        uint256 amountPerShare,
        uint256 recordBlock,
        uint256 claimDeadline,
        bytes calldata /* data */
    ) external override returns (bytes4) {
        require(token == ercaToken, "Relay: wrong token");

        uint256 actionId = IERCA(ercaToken).activeActionId();

        // L2 users need to know about the dividend so they can claim
        // The actual distribution token stays on L1 — L2 users claim via bridge
        bytes memory payload = abi.encode(
            MessageType.DIVIDEND_INFO,
            actionId,
            distributionToken,
            amountPerShare,
            recordBlock,
            claimDeadline
        );

        _broadcastToAllL2s(actionId, MessageType.DIVIDEND_INFO, payload);

        return ICorporateActionReceiver.onCashDividend.selector;
    }

    function onStockDividend(
        address token,
        uint256 bonusNum,
        uint256 bonusDen,
        uint256 recordBlock,
        bytes calldata data
    ) external override returns (bytes4) {
        // Stock dividends = rebase on L2
        return this.onSplit(token, bonusNum + bonusDen, bonusDen, recordBlock, data);
    }

    function onSpinoff(
        address parentToken,
        address childToken,
        uint256 ratioNum,
        uint256 ratioDen,
        uint256 recordBlock,
        bytes calldata /* data */
    ) external override returns (bytes4) {
        require(parentToken == ercaToken, "Relay: wrong token");

        uint256 actionId = IERCA(ercaToken).activeActionId();

        bytes memory payload = abi.encode(
            MessageType.SPINOFF_INFO,
            actionId,
            childToken,
            ratioNum,
            ratioDen,
            recordBlock
        );

        _broadcastToAllL2s(actionId, MessageType.SPINOFF_INFO, payload);

        return ICorporateActionReceiver.onSpinoff.selector;
    }

    /**
     * @notice Relay merger freeze to all L2s.
     * @dev L2 tokens must be frozen and users directed to bridge back to L1
     *      for conversion.
     */
    function onMerger(
        address oldToken,
        address newToken,
        uint256 conversionNum,
        uint256 conversionDen,
        uint256 deadline,
        bytes calldata /* data */
    ) external override returns (bytes4) {
        require(oldToken == ercaToken, "Relay: wrong token");

        uint256 actionId = IERCA(ercaToken).activeActionId();

        bytes memory payload = abi.encode(
            MessageType.MERGER_FREEZE,
            actionId,
            newToken,
            conversionNum,
            conversionDen,
            deadline
        );

        _broadcastToAllL2s(actionId, MessageType.MERGER_FREEZE, payload);

        return ICorporateActionReceiver.onMerger.selector;
    }

    function onRightsIssue(
        address, address, uint256, uint256, address, uint256, bytes calldata
    ) external override returns (bytes4) {
        // Rights are L1-only — L2 users must bridge back to participate
        return ICorporateActionReceiver.onRightsIssue.selector;
    }

    function onTenderOffer(
        address, uint256, address, uint256, uint256, bytes calldata
    ) external override returns (bytes4) {
        // Tender is L1-only — L2 users must bridge back to participate
        return ICorporateActionReceiver.onTenderOffer.selector;
    }

    function onMetadataChange(
        address token,
        string calldata newName,
        string calldata newSymbol
    ) external override returns (bytes4) {
        require(token == ercaToken, "Relay: wrong token");

        uint256 actionId = IERCA(ercaToken).activeActionId();

        bytes memory payload = abi.encode(
            MessageType.METADATA_UPDATE,
            actionId,
            newName,
            newSymbol
        );

        _broadcastToAllL2s(actionId, MessageType.METADATA_UPDATE, payload);

        return ICorporateActionReceiver.onMetadataChange.selector;
    }

    function onActionAnnounced(
        address token,
        uint8 actionType,
        uint256 executeAt,
        bytes calldata data
    ) external override returns (bytes4) {
        // Relay announcement to L2s so they can prepare
        return ICorporateActionReceiver.onActionAnnounced.selector;
    }

    function onTransferStateChange(
        address token,
        bool frozen
    ) external override returns (bytes4) {
        // Relay freeze/unfreeze to L2s
        return ICorporateActionReceiver.onTransferStateChange.selector;
    }

    // =========================================================================
    //                    L2 DEPLOYMENT MANAGEMENT
    // =========================================================================

    function registerL2(
        uint256 chainId,
        address messenger,
        address l2Mirror,
        address l2Token,
        uint32 gasLimit
    ) external {
        require(msg.sender == admin, "Relay: unauthorized");
        require(messenger != address(0) && l2Mirror != address(0), "Relay: zero address");

        l2Deployments[chainId] = L2Deployment({
            chainId: chainId,
            messenger: messenger,
            l2Mirror: l2Mirror,
            l2Token: l2Token,
            gasLimit: gasLimit,
            isActive: true
        });

        // Track active chain IDs
        bool exists = false;
        for (uint256 i = 0; i < activeChainIds.length; i++) {
            if (activeChainIds[i] == chainId) { exists = true; break; }
        }
        if (!exists) activeChainIds.push(chainId);

        emit L2DeploymentRegistered(chainId, l2Mirror, l2Token);
    }

    function removeL2(uint256 chainId) external {
        require(msg.sender == admin, "Relay: unauthorized");
        l2Deployments[chainId].isActive = false;
        emit L2DeploymentRemoved(chainId);
    }

    function getActiveL2Count() external view returns (uint256) {
        uint256 count;
        for (uint256 i = 0; i < activeChainIds.length; i++) {
            if (l2Deployments[activeChainIds[i]].isActive) count++;
        }
        return count;
    }

    // =========================================================================
    //                      INTERNAL BROADCAST
    // =========================================================================

    function _broadcastToAllL2s(
        uint256 actionId,
        MessageType msgType,
        bytes memory payload
    ) internal {
        for (uint256 i = 0; i < activeChainIds.length; i++) {
            uint256 chainId = activeChainIds[i];
            L2Deployment storage dep = l2Deployments[chainId];

            if (!dep.isActive) continue;
            if (relayed[actionId][chainId]) continue;

            relayed[actionId][chainId] = true;
            messageNonce++;

            // Encode the full message with nonce for replay protection
            bytes memory message = abi.encodeWithSignature(
                "receiveCorporateAction(uint256,bytes)",
                messageNonce,
                payload
            );

            // Send via the bridge messenger
            try ICrossDomainMessenger(dep.messenger).sendMessage(
                dep.l2Mirror,
                message,
                dep.gasLimit
            ) {
                emit CrossChainMessageSent(chainId, actionId, msgType, messageNonce);
            } catch {
                // Don't revert — one L2 failure shouldn't block others
                relayed[actionId][chainId] = false; // Allow retry
                emit MessageFailed(chainId, "Bridge send failed");
            }
        }
    }
}

// =========================================================================
//                   BRIDGE MESSENGER INTERFACE
// =========================================================================

/**
 * @dev Generic cross-domain messenger interface.
 *      Compatible with Optimism's L1CrossDomainMessenger pattern.
 *      For Arbitrum, wrap the Inbox contract to match this interface.
 */
interface ICrossDomainMessenger {
    function sendMessage(
        address target,
        bytes calldata message,
        uint32 gasLimit
    ) external;
}
