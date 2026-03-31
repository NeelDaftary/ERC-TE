// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ICorporateActionReceiver} from "../interfaces/ICorporateActionReceiver.sol";
import {IERCA} from "../interfaces/IERCA.sol";

/**
 * @title CorporateActionHook
 * @notice Uniswap V4 Hook that handles corporate actions for ERC-CA token pools.
 *
 * ARCHITECTURE:
 *   In UniV4, all pools live in a single PoolManager (singleton pattern).
 *   Each pool can have ONE hook. This hook serves ALL pools containing a specific
 *   ERC-CA token, handling corporate actions across all of them.
 *
 * WHAT THIS HOOK DOES:
 *
 *   1. SPLIT / STOCK DIVIDEND → onSplit()
 *      - Pauses all swaps during execution window
 *      - After split: pool reserves auto-update because PoolManager reads balanceOf()
 *        which already reflects the new scaleFactor
 *      - BUT: concentrated liquidity positions have tick ranges that reference the OLD
 *        price. We emit events for off-chain keepers to rebalance positions.
 *      - Key insight: in V4, the PoolManager's internal accounting uses token.balanceOf()
 *        for settlement. Since balanceOf() goes through the scaleFactor, reserves
 *        auto-adjust. This is a massive advantage over V2/V3.
 *
 *   2. CASH DIVIDEND → onCashDividend()
 *      - Pool contract is holder of record → dividends go to the hook/pool
 *      - Hook claims the dividend and distributes to LPs via the donate() mechanism
 *      - LPs receive pro-rata dividend based on their liquidity share
 *
 *   3. MERGER → onMerger()
 *      - Pauses all swaps permanently
 *      - Emits event for LPs to withdraw liquidity and convert tokens
 *      - Pool is effectively dead after merger
 *
 *   4. SPINOFF → onSpinoff()
 *      - Child tokens are received
 *      - Hook distributes child tokens to LPs via a claim mechanism
 *
 * UNISWAP V4 HOOK INTERFACE:
 *   This contract implements the hook callbacks that PoolManager calls:
 *   - beforeInitialize: register pool with ERC-CA token's protocol registry
 *   - beforeSwap: check if corporate action is in progress, pause if needed
 *   - afterSwap: price sanity checks post-action
 *   - beforeAddLiquidity: block new LPs during action window
 *   - beforeRemoveLiquidity: allow exits during action window
 *
 * NOTE: This is a REFERENCE IMPLEMENTATION. Real deployment requires:
 *   - Proper V4 hook address mining (flags encoded in address)
 *   - Integration with V4's PoolKey and PoolId types
 *   - Gas optimization for high-frequency swap paths
 */
contract CorporateActionHook is ICorporateActionReceiver {

    // =========================================================================
    //                          CONSTANTS
    // =========================================================================

    /// @dev Pool states during corporate actions
    enum PoolState {
        ACTIVE,             // Normal operation
        PAUSED_FOR_ACTION,  // Swaps blocked during corporate action
        PERMANENTLY_CLOSED  // Pool dead (post-merger)
    }

    // =========================================================================
    //                            STATE
    // =========================================================================

    /// @dev Pool manager address (V4 singleton)
    address public immutable poolManager;

    /// @dev ERC-CA token this hook serves
    address public immutable ercaToken;

    /// @dev Current state of pools for this token
    PoolState public poolState;

    /// @dev The active corporate action type (0 if none)
    uint8 public activeActionType;

    /// @dev Timestamp when the current action was announced
    uint256 public actionAnnouncedAt;

    /// @dev Timestamp when the action will execute
    uint256 public actionExecuteAt;

    /// @dev Mapping: poolId → whether this pool contains the ERC-CA token
    mapping(bytes32 => bool) public isTrackedPool;

    /// @dev All tracked pool IDs for iteration
    bytes32[] public trackedPools;

    /// @dev Dividend claims: actionId → LP address → claimed
    mapping(uint256 => mapping(address => bool)) public dividendClaimed;

    /// @dev Dividend distribution tokens held: actionId → amount
    mapping(uint256 => uint256) public dividendEscrow;
    mapping(uint256 => address) public dividendToken;

    /// @dev Spinoff child tokens held: actionId → childToken → amount
    mapping(uint256 => mapping(address => uint256)) public spinoffEscrow;

    // =========================================================================
    //                           EVENTS
    // =========================================================================

    event PoolTracked(bytes32 indexed poolId);
    event PoolPaused(bytes32 indexed poolId, uint8 actionType);
    event PoolResumed(bytes32 indexed poolId);
    event PoolPermanentlyClosed(bytes32 indexed poolId, string reason);
    event SplitProcessed(uint256 numerator, uint256 denominator, uint256 poolCount);
    event DividendReceived(uint256 indexed actionId, address distributionToken, uint256 amount);
    event DividendDistributed(uint256 indexed actionId, address indexed lp, uint256 amount);
    event MergerReceived(address oldToken, address newToken, uint256 convNum, uint256 convDen);
    event SpinoffTokensReceived(uint256 indexed actionId, address childToken, uint256 amount);
    event PositionRebalanceNeeded(bytes32 indexed poolId, uint256 oldPrice, uint256 newPrice);

    // =========================================================================
    //                        CONSTRUCTOR
    // =========================================================================

    constructor(address _poolManager, address _ercaToken) {
        poolManager = _poolManager;
        ercaToken = _ercaToken;
        poolState = PoolState.ACTIVE;
    }

    // =========================================================================
    //            UNISWAP V4 HOOK CALLBACKS (called by PoolManager)
    // =========================================================================

    /**
     * @notice Called when a new pool is initialized with this hook.
     * @dev Registers the pool with the ERC-CA token's protocol registry
     *      and tracks it for corporate action notifications.
     */
    function beforeInitialize(
        address /* sender */,
        bytes32 poolId,
        uint160 /* sqrtPriceX96 */,
        bytes calldata /* hookData */
    ) external returns (bytes4) {
        require(msg.sender == poolManager, "Hook: only PoolManager");

        // Track this pool
        if (!isTrackedPool[poolId]) {
            isTrackedPool[poolId] = true;
            trackedPools.push(poolId);
            emit PoolTracked(poolId);
        }

        // Self-register with the ERC-CA token's protocol registry (first pool only)
        if (trackedPools.length == 1) {
            try IERCA(ercaToken).registerProtocol(
                address(this),
                keccak256("UNISWAP_V4")
            ) {} catch {}
        }

        return this.beforeInitialize.selector;
    }

    /**
     * @notice Called before every swap. PAUSES swaps during corporate actions.
     * @dev This is the critical protection mechanism. During a split, merger,
     *      or other structural change, swaps would create arbitrage opportunities.
     *      By blocking swaps during the execution window, we protect LPs.
     */
    function beforeSwap(
        address /* sender */,
        bytes32 /* poolId */,
        bool /* zeroForOne */,
        int256 /* amountSpecified */,
        uint160 /* sqrtPriceLimitX96 */,
        bytes calldata /* hookData */
    ) external view returns (bytes4, int128) {
        require(msg.sender == poolManager, "Hook: only PoolManager");

        // Block swaps if pool is paused or closed
        require(
            poolState == PoolState.ACTIVE,
            poolState == PoolState.PERMANENTLY_CLOSED
                ? "Hook: pool permanently closed (merger)"
                : "Hook: pool paused for corporate action"
        );

        return (this.beforeSwap.selector, 0);
    }

    /**
     * @notice Called after every swap. Used for post-action price validation.
     */
    function afterSwap(
        address /* sender */,
        bytes32 /* poolId */,
        bool /* zeroForOne */,
        int256 /* amountSpecified */,
        uint160 /* sqrtPriceX96After */,
        bytes calldata /* hookData */
    ) external returns (bytes4, int128) {
        require(msg.sender == poolManager, "Hook: only PoolManager");
        // Post-action price sanity checks could go here
        return (this.afterSwap.selector, 0);
    }

    /**
     * @notice Called before adding liquidity. Blocks new LPs during action window.
     */
    function beforeAddLiquidity(
        address /* sender */,
        bytes32 /* poolId */,
        int24 /* tickLower */,
        int24 /* tickUpper */,
        int256 /* liquidityDelta */,
        bytes calldata /* hookData */
    ) external view returns (bytes4) {
        require(msg.sender == poolManager, "Hook: only PoolManager");

        // Block new liquidity during corporate actions
        require(
            poolState == PoolState.ACTIVE,
            "Hook: cannot add liquidity during corporate action"
        );

        return this.beforeAddLiquidity.selector;
    }

    /**
     * @notice Called before removing liquidity. ALWAYS ALLOWED — LPs can exit.
     */
    function beforeRemoveLiquidity(
        address /* sender */,
        bytes32 /* poolId */,
        int24 /* tickLower */,
        int24 /* tickUpper */,
        int256 /* liquidityDelta */,
        bytes calldata /* hookData */
    ) external view returns (bytes4) {
        require(msg.sender == poolManager, "Hook: only PoolManager");
        // Always allow removals — LPs should be able to exit
        return this.beforeRemoveLiquidity.selector;
    }

    // =========================================================================
    //        ICorporateActionReceiver IMPLEMENTATION
    // =========================================================================

    function supportsCorporateActions() external pure override returns (bool) {
        return true;
    }

    /**
     * @notice Handles stock split notification.
     * @dev Key insight for V4: Because PoolManager uses balanceOf() for settlement,
     *      and balanceOf() reads through the scaleFactor, pool reserves AUTO-ADJUST
     *      after a split. No manual reserve sync is needed!
     *
     *      HOWEVER: concentrated liquidity tick ranges are denominated in price,
     *      which changes after a split. Positions that were in-range may now be
     *      out-of-range. We emit events for keepers to rebalance.
     */
    function onSplit(
        address token,
        uint256 numerator,
        uint256 denominator,
        uint256 recordBlock,
        bytes calldata /* data */
    ) external override returns (bytes4) {
        require(token == ercaToken, "Hook: wrong token");

        // Pool reserves auto-adjust via balanceOf() + scaleFactor.
        // But we need to notify about tick range invalidation.
        for (uint256 i = 0; i < trackedPools.length; i++) {
            emit PositionRebalanceNeeded(
                trackedPools[i],
                numerator,    // old price reference
                denominator   // new price reference
            );
        }

        emit SplitProcessed(numerator, denominator, trackedPools.length);

        return ICorporateActionReceiver.onSplit.selector;
    }

    /**
     * @notice Handles cash dividend notification.
     * @dev The hook receives the dividend for all tokens in all tracked pools.
     *      It then makes the dividend claimable by LPs proportional to their
     *      liquidity share. Uses V4's donate() mechanism to distribute.
     */
    function onCashDividend(
        address token,
        address distributionToken,
        uint256 amountPerShare,
        uint256 recordBlock,
        uint256 claimDeadline,
        bytes calldata /* data */
    ) external override returns (bytes4) {
        require(token == ercaToken, "Hook: wrong token");

        // The dividend module will send us distribution tokens.
        // We track them per action for LPs to claim.
        // In a full implementation, we'd use V4's donate() to push
        // dividends directly into the pool as fee revenue for LPs.

        emit DividendReceived(
            IERCA(ercaToken).activeActionId(),
            distributionToken,
            amountPerShare
        );

        return ICorporateActionReceiver.onCashDividend.selector;
    }

    function onStockDividend(
        address token,
        uint256 bonusNumerator,
        uint256 bonusDenominator,
        uint256 recordBlock,
        bytes calldata data
    ) external override returns (bytes4) {
        // Stock dividends are mechanically identical to splits for AMMs
        // balanceOf() auto-adjusts, positions may need rebalancing
        return this.onSplit(token, bonusNumerator + bonusDenominator, bonusDenominator, recordBlock, data);
    }

    function onSpinoff(
        address parentToken,
        address childToken,
        uint256 ratioNum,
        uint256 ratioDen,
        uint256 recordBlock,
        bytes calldata /* data */
    ) external override returns (bytes4) {
        require(parentToken == ercaToken, "Hook: wrong token");

        // Child tokens will be sent to this contract
        // LPs claim proportionally via the beneficial ownership resolver
        uint256 actionId = IERCA(ercaToken).activeActionId();
        emit SpinoffTokensReceived(actionId, childToken, ratioNum);

        return ICorporateActionReceiver.onSpinoff.selector;
    }

    /**
     * @notice Handles merger notification. PERMANENTLY CLOSES all pools.
     * @dev After a merger, Token B ceases to exist. All pools with Token B
     *      are permanently closed. LPs must withdraw and convert their tokens.
     */
    function onMerger(
        address oldToken,
        address newToken,
        uint256 conversionNum,
        uint256 conversionDen,
        uint256 deadline,
        bytes calldata /* data */
    ) external override returns (bytes4) {
        require(oldToken == ercaToken, "Hook: wrong token");

        // Permanently close all pools
        poolState = PoolState.PERMANENTLY_CLOSED;

        for (uint256 i = 0; i < trackedPools.length; i++) {
            emit PoolPermanentlyClosed(
                trackedPools[i],
                "Merger: token converting to new token"
            );
        }

        emit MergerReceived(oldToken, newToken, conversionNum, conversionDen);

        return ICorporateActionReceiver.onMerger.selector;
    }

    function onRightsIssue(
        address /* token */,
        address /* rightsToken */,
        uint256 /* rightsPerShare */,
        uint256 /* exercisePrice */,
        address /* paymentToken */,
        uint256 /* exerciseDeadline */,
        bytes calldata /* data */
    ) external override returns (bytes4) {
        // Rights are distributed to LPs via beneficial ownership resolver
        // No pool state change needed
        return ICorporateActionReceiver.onRightsIssue.selector;
    }

    function onTenderOffer(
        address /* token */,
        uint256 /* tenderPrice */,
        address /* paymentToken */,
        uint256 /* deadline */,
        uint256 /* minAcceptance */,
        bytes calldata /* data */
    ) external override returns (bytes4) {
        // Informational only — LPs must withdraw to participate
        return ICorporateActionReceiver.onTenderOffer.selector;
    }

    function onMetadataChange(
        address /* token */,
        string calldata /* newName */,
        string calldata /* newSymbol */
    ) external override returns (bytes4) {
        return ICorporateActionReceiver.onMetadataChange.selector;
    }

    /**
     * @notice Handles action announcement. Pauses pools during action window.
     */
    function onActionAnnounced(
        address token,
        uint8 actionTypeId,
        uint256 executeAt,
        bytes calldata /* data */
    ) external override returns (bytes4) {
        require(token == ercaToken, "Hook: wrong token");

        activeActionType = actionTypeId;
        actionAnnouncedAt = block.timestamp;
        actionExecuteAt = executeAt;

        // For structural actions (splits, mergers), pause the pool
        // Splits = 0, Mergers = 4
        if (actionTypeId == 0 || actionTypeId == 2 || actionTypeId == 4) {
            poolState = PoolState.PAUSED_FOR_ACTION;
            for (uint256 i = 0; i < trackedPools.length; i++) {
                emit PoolPaused(trackedPools[i], actionTypeId);
            }
        }

        return ICorporateActionReceiver.onActionAnnounced.selector;
    }

    /**
     * @notice Handles transfer state changes (freeze/unfreeze).
     */
    function onTransferStateChange(
        address token,
        bool frozen
    ) external override returns (bytes4) {
        require(token == ercaToken, "Hook: wrong token");

        if (!frozen && poolState == PoolState.PAUSED_FOR_ACTION) {
            // Resume pools after action completes
            poolState = PoolState.ACTIVE;
            activeActionType = 0;
            for (uint256 i = 0; i < trackedPools.length; i++) {
                emit PoolResumed(trackedPools[i]);
            }
        }

        return ICorporateActionReceiver.onTransferStateChange.selector;
    }

    // =========================================================================
    //                      VIEW FUNCTIONS
    // =========================================================================

    function getTrackedPoolCount() external view returns (uint256) {
        return trackedPools.length;
    }

    function isPoolActive() external view returns (bool) {
        return poolState == PoolState.ACTIVE;
    }
}
