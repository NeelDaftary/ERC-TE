// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ICorporateActionReceiver} from "../interfaces/ICorporateActionReceiver.sol";
import {IERCA} from "../interfaces/IERCA.sol";

/**
 * @title DerivativesCorporateActionAdapter
 * @notice ICorporateActionReceiver for perpetual futures and options protocols.
 *
 * THE HARDEST DeFi INTEGRATION:
 *   Derivatives are the most complex case because a corporate action changes
 *   the MEANING of every open position:
 *
 *   PERPETUALS (GMX, dYdX, Synthetix):
 *     - Index price = price per token → changes with splits
 *     - Mark price = funding rate reference → must adjust
 *     - Position size = number of tokens → must adjust for splits
 *     - Liquidation price = based on entry price → must recalculate
 *     - Funding rate = based on deviation from index → transient disruption
 *
 *   OPTIONS (Opyn, Lyra, Hegic):
 *     - Strike price = fixed at creation → MUST adjust for splits/dividends
 *     - Contract multiplier = tokens per contract → must adjust
 *     - Greeks (delta, gamma) = based on spot/strike ratio → recalculate
 *     - Implied volatility = may spike around corporate actions
 *     - In TradFi, the OCC adjusts all option contracts. No on-chain equivalent.
 *
 * WHAT THIS ADAPTER DOES:
 *
 *   For SPLITS:
 *     1. Pause new position creation during execution window
 *     2. Adjust oracle feed via OracleWrapper (automatic via scaleFactor)
 *     3. Emit position adjustment parameters for the protocol:
 *        - New contract multiplier
 *        - New strike prices (options only)
 *        - New position sizes (all derivatives)
 *     4. The protocol applies these adjustments
 *     5. Resume trading
 *
 *   For DIVIDENDS:
 *     - Perps: ex-dividend price drop is natural → funding rate self-corrects
 *     - Options: forward price adjusts → IV may need recalibration
 *     - Cash dividend holders in a perp have no direct claim (perps are synthetic)
 *
 *   For MERGERS:
 *     - All positions must force-settle at the merger price
 *     - New positions can optionally open on the acquirer's token
 *
 *   For SPINOFFS:
 *     - Parent token price drops → existing positions affected
 *     - Options strikes may need adjustment if significant (>5% of value)
 *     - Perp positions: index adjusts via oracle, funding normalizes
 *
 * DEPLOYMENT:
 *   This adapter is GENERIC — it emits adjustment events and parameters
 *   that protocol-specific handlers consume. Each derivatives protocol
 *   will have a thin wrapper that translates these into protocol-specific calls.
 */
contract DerivativesCorporateActionAdapter is ICorporateActionReceiver {

    // =========================================================================
    //                          TYPES
    // =========================================================================

    struct PositionAdjustment {
        uint256 actionId;
        uint8 actionType;
        uint256 sizeMultiplierNum;   // New size = old size × num / den
        uint256 sizeMultiplierDen;
        int256 strikeAdjustmentBps;  // Basis points change to strikes (negative = lower)
        uint256 newContractMultiplier; // New contracts per unit (for options)
        bool requiresForceSettle;    // Whether all positions must settle
    }

    // =========================================================================
    //                            STATE
    // =========================================================================

    address public immutable derivativesProtocol;
    address public immutable ercaToken;
    address public admin;
    address public oracleWrapper;

    /// @dev Whether new positions are blocked
    bool public isNewPositionsPaused;

    /// @dev Whether all positions must be force-settled (merger)
    bool public isForceSettleActive;

    /// @dev Pending adjustments by actionId
    mapping(uint256 => PositionAdjustment) public pendingAdjustments;

    /// @dev History of applied adjustments for audit trail
    uint256[] public adjustmentHistory;

    // =========================================================================
    //                           EVENTS
    // =========================================================================

    event PositionAdjustmentRequired(
        uint256 indexed actionId,
        uint256 sizeMultiplierNum,
        uint256 sizeMultiplierDen,
        int256 strikeAdjustmentBps,
        uint256 newContractMultiplier
    );
    event ForceSettlementTriggered(uint256 indexed actionId, address newToken, uint256 settlementPrice);
    event NewPositionsPaused(uint256 indexed actionId, uint8 actionType);
    event NewPositionsResumed(uint256 indexed actionId);
    event OracleAdjusted(uint256 indexed actionId, uint256 numerator, uint256 denominator);
    event DividendPriceImpact(uint256 indexed actionId, uint256 amountPerShare, string note);

    // =========================================================================
    //                        CONSTRUCTOR
    // =========================================================================

    constructor(
        address _derivativesProtocol,
        address _ercaToken,
        address _admin,
        address _oracleWrapper
    ) {
        derivativesProtocol = _derivativesProtocol;
        ercaToken = _ercaToken;
        admin = _admin;
        oracleWrapper = _oracleWrapper;
    }

    // =========================================================================
    //        ICorporateActionReceiver IMPLEMENTATION
    // =========================================================================

    function supportsCorporateActions() external pure override returns (bool) {
        return true;
    }

    /**
     * @notice Handle stock split — the most impactful action for derivatives.
     *
     * For a 2:1 split:
     *   - PERPS: position size doubles, entry price halves
     *     → P&L unchanged (which is correct)
     *   - OPTIONS: strike halves, contract multiplier doubles
     *     → Option value unchanged (which is correct)
     *   - Oracle price halves (via OracleWrapper scaleFactor)
     *
     * The adapter computes the adjustment params and emits them.
     * The derivatives protocol must apply them to all open positions.
     */
    function onSplit(
        address token,
        uint256 numerator,
        uint256 denominator,
        uint256 recordBlock,
        bytes calldata /* data */
    ) external override returns (bytes4) {
        require(token == ercaToken, "DerivAdapter: wrong token");

        uint256 actionId = IERCA(ercaToken).activeActionId();

        // Compute adjustment parameters
        // For 2:1 split (num=2, den=1):
        //   - Position sizes × 2 (more units at lower price)
        //   - Strike prices / 2 (lower price target)
        //   - Contract multiplier × 2 (more tokens per contract)
        int256 strikeAdjBps;
        if (numerator > denominator) {
            // Forward split: strikes decrease
            strikeAdjBps = -int256((numerator - denominator) * 10000 / numerator);
        } else {
            // Reverse split: strikes increase
            strikeAdjBps = int256((denominator - numerator) * 10000 / numerator);
        }

        PositionAdjustment memory adj = PositionAdjustment({
            actionId: actionId,
            actionType: 0, // SPLIT
            sizeMultiplierNum: numerator,
            sizeMultiplierDen: denominator,
            strikeAdjustmentBps: strikeAdjBps,
            newContractMultiplier: numerator, // Simplified: 1 old = numerator new
            requiresForceSettle: false
        });

        pendingAdjustments[actionId] = adj;
        adjustmentHistory.push(actionId);

        // Oracle auto-adjusts via scaleFactor in OracleWrapper
        emit OracleAdjusted(actionId, numerator, denominator);

        emit PositionAdjustmentRequired(
            actionId,
            numerator,
            denominator,
            strikeAdjBps,
            numerator
        );

        return ICorporateActionReceiver.onSplit.selector;
    }

    /**
     * @notice Handle cash dividend.
     * @dev For derivatives, dividends cause a predictable ex-dividend price drop.
     *
     *   PERPS: The index price drops by the dividend amount on ex-date.
     *     This is EXPECTED and the funding rate mechanism handles it naturally.
     *     No position adjustment needed — just ensure the oracle reflects
     *     the ex-dividend price and DON'T trigger liquidations from the drop.
     *
     *   OPTIONS: The forward price drops by the dividend amount.
     *     - European options: pricing models already account for known dividends
     *     - American options: early exercise may become optimal for deep-ITM calls
     *     - No structural adjustment needed, but IV surface may shift
     */
    function onCashDividend(
        address token,
        address /* distributionToken */,
        uint256 amountPerShare,
        uint256 /* recordBlock */,
        uint256 /* claimDeadline */,
        bytes calldata /* data */
    ) external override returns (bytes4) {
        require(token == ercaToken, "DerivAdapter: wrong token");

        uint256 actionId = IERCA(ercaToken).activeActionId();

        // Perp holders don't receive dividends (they hold synthetic exposure)
        // The price drop is natural and handled by the oracle
        // We emit an event so the protocol can flag the ex-date price drop
        // as a non-liquidatable event
        emit DividendPriceImpact(
            actionId,
            amountPerShare,
            "Ex-dividend price drop expected - do not liquidate on this drop"
        );

        return ICorporateActionReceiver.onCashDividend.selector;
    }

    function onStockDividend(
        address token,
        uint256 bonusNum,
        uint256 bonusDen,
        uint256 recordBlock,
        bytes calldata data
    ) external override returns (bytes4) {
        return this.onSplit(token, bonusNum + bonusDen, bonusDen, recordBlock, data);
    }

    function onSpinoff(
        address parentToken,
        address /* childToken */,
        uint256 ratioNum,
        uint256 ratioDen,
        uint256 /* recordBlock */,
        bytes calldata /* data */
    ) external override returns (bytes4) {
        require(parentToken == ercaToken, "DerivAdapter: wrong token");

        uint256 actionId = IERCA(ercaToken).activeActionId();

        // Parent value drops by spinoff percentage
        // For significant spinoffs (>5% of value), option strikes may need adjustment
        uint256 reductionBps = (ratioNum * 10000) / ratioDen;

        if (reductionBps > 500) { // > 5% — significant enough for strike adjustment
            int256 strikeAdj = -int256(reductionBps);

            pendingAdjustments[actionId] = PositionAdjustment({
                actionId: actionId,
                actionType: 3, // SPINOFF
                sizeMultiplierNum: 1,
                sizeMultiplierDen: 1, // No size change
                strikeAdjustmentBps: strikeAdj,
                newContractMultiplier: 1, // No multiplier change
                requiresForceSettle: false
            });

            emit PositionAdjustmentRequired(actionId, 1, 1, strikeAdj, 1);
        }

        return ICorporateActionReceiver.onSpinoff.selector;
    }

    /**
     * @notice Handle merger — force-settle all positions.
     * @dev All derivative positions referencing the old token must close.
     *      The settlement price is the merger conversion value.
     */
    function onMerger(
        address oldToken,
        address newToken,
        uint256 conversionNum,
        uint256 conversionDen,
        uint256 deadline,
        bytes calldata /* data */
    ) external override returns (bytes4) {
        require(oldToken == ercaToken, "DerivAdapter: wrong token");

        uint256 actionId = IERCA(ercaToken).activeActionId();

        isForceSettleActive = true;
        isNewPositionsPaused = true;

        pendingAdjustments[actionId] = PositionAdjustment({
            actionId: actionId,
            actionType: 4, // MERGER
            sizeMultiplierNum: 0,
            sizeMultiplierDen: 1, // Size → 0 (positions closed)
            strikeAdjustmentBps: 0,
            newContractMultiplier: 0,
            requiresForceSettle: true
        });

        // The settlement price = current oracle price (or specified merger price)
        // Protocol must settle all positions at this price
        emit ForceSettlementTriggered(actionId, newToken, 0);
        emit PositionAdjustmentRequired(actionId, 0, 1, 0, 0);

        return ICorporateActionReceiver.onMerger.selector;
    }

    function onRightsIssue(
        address, address, uint256, uint256, address, uint256, bytes calldata
    ) external override returns (bytes4) {
        // Rights have minimal impact on derivatives
        // Forward price may adjust slightly — handled by market
        return ICorporateActionReceiver.onRightsIssue.selector;
    }

    function onTenderOffer(
        address, uint256, address, uint256, uint256, bytes calldata
    ) external override returns (bytes4) {
        // Tender offers are informational for derivatives
        return ICorporateActionReceiver.onTenderOffer.selector;
    }

    function onMetadataChange(
        address, string calldata, string calldata
    ) external override returns (bytes4) {
        return ICorporateActionReceiver.onMetadataChange.selector;
    }

    function onActionAnnounced(
        address token,
        uint8 actionType,
        uint256 /* executeAt */,
        bytes calldata /* data */
    ) external override returns (bytes4) {
        require(token == ercaToken, "DerivAdapter: wrong token");

        // Pause new positions for splits and mergers
        if (actionType == 0 || actionType == 2 || actionType == 4) {
            isNewPositionsPaused = true;
            emit NewPositionsPaused(IERCA(ercaToken).activeActionId(), actionType);
        }

        return ICorporateActionReceiver.onActionAnnounced.selector;
    }

    function onTransferStateChange(
        address token,
        bool frozen
    ) external override returns (bytes4) {
        require(token == ercaToken, "DerivAdapter: wrong token");

        if (!frozen && !isForceSettleActive) {
            isNewPositionsPaused = false;
            emit NewPositionsResumed(IERCA(ercaToken).activeActionId());
        }

        return ICorporateActionReceiver.onTransferStateChange.selector;
    }

    // =========================================================================
    //                      PROTOCOL FUNCTIONS
    // =========================================================================

    /**
     * @notice Get the pending adjustment for an action.
     * @dev Derivatives protocols call this to get the parameters they need
     *      to adjust all open positions.
     */
    function getAdjustment(uint256 actionId) external view returns (PositionAdjustment memory) {
        return pendingAdjustments[actionId];
    }

    /**
     * @notice Confirm that the derivatives protocol has applied the adjustment.
     * @dev Called by the protocol after adjusting all positions.
     */
    function confirmAdjustmentApplied(uint256 actionId) external {
        require(msg.sender == derivativesProtocol || msg.sender == admin, "DerivAdapter: unauthorized");
        delete pendingAdjustments[actionId];
    }

    function setOracleWrapper(address _wrapper) external {
        require(msg.sender == admin, "DerivAdapter: unauthorized");
        oracleWrapper = _wrapper;
    }
}
