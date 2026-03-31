// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERCA} from "../interfaces/IERCA.sol";

/**
 * @title CorporateActionOracleWrapper
 * @notice Wraps a standard price oracle (Chainlink-style) to auto-adjust for corporate actions.
 *
 * THE ORACLE PROBLEM:
 *   When a 2:1 stock split occurs, the per-unit price halves. But the oracle
 *   (Chainlink, Pyth, etc.) reports the REAL market price, which may take time
 *   to update. During the gap between the split execution and oracle update:
 *
 *   - Lending protocols see DOUBLE the token quantity at the OLD price
 *   - This makes everyone's position look 2× overcollateralized
 *   - Borrowers could take out massive undercollateralized loans
 *   - OR: oracle updates first, and positions look undercollateralized → mass liquidation
 *
 * SOLUTION:
 *   This wrapper sits between DeFi protocols and the underlying oracle.
 *   It tracks the ERC-CA token's scaleFactor and adjusts the oracle price
 *   accordingly. When a split happens:
 *
 *   adjustedPrice = rawOraclePrice × (baseScaleFactor / currentScaleFactor)
 *
 *   For a 2:1 split: currentScaleFactor doubles, so adjustedPrice halves.
 *   This ensures the price-per-unit is always consistent with the token's balances.
 *
 * DUAL-SOURCE PRICING:
 *   The wrapper supports two price sources:
 *   1. Primary: raw oracle feed (Chainlink, etc.)
 *   2. Adjustment: scaleFactor from the ERC-CA token
 *   The adjustment is applied automatically and atomically.
 *
 * SPINOFF HANDLING:
 *   After a spinoff, the parent token's value decreases. The wrapper applies
 *   a value reduction percentage provided during the spinoff execution.
 */
contract CorporateActionOracleWrapper {

    // =========================================================================
    //                            STATE
    // =========================================================================

    /// @dev The underlying price oracle (Chainlink AggregatorV3Interface compatible)
    address public immutable underlyingOracle;

    /// @dev The ERC-CA token whose scaleFactor we track
    address public immutable ercaToken;

    /// @dev The scaleFactor at deployment (baseline for adjustments)
    uint256 public immutable baseScaleFactor;

    /// @dev Admin that can apply manual adjustments
    address public admin;

    /// @dev Additional manual adjustment factor (basis points, 10000 = 100%)
    /// Used for spinoff value reductions that oracles don't capture immediately
    uint256 public manualAdjustmentBps = 10000; // starts at 100% (no adjustment)

    /// @dev Oracle decimals
    uint8 public immutable oracleDecimals;

    // =========================================================================
    //                           EVENTS
    // =========================================================================

    event ManualAdjustmentApplied(uint256 newBps, string reason);
    event SplitAdjustmentApplied(uint256 numerator, uint256 denominator);
    event SpinoffAdjustmentApplied(uint256 reductionBps);

    // =========================================================================
    //                        CONSTRUCTOR
    // =========================================================================

    constructor(
        address _underlyingOracle,
        address _ercaToken,
        address _admin,
        uint8 _oracleDecimals
    ) {
        underlyingOracle = _underlyingOracle;
        ercaToken = _ercaToken;
        admin = _admin;
        oracleDecimals = _oracleDecimals;
        baseScaleFactor = IERCA(_ercaToken).scaleFactor();
    }

    // =========================================================================
    //           CHAINLINK AGGREGATORV3 COMPATIBLE INTERFACE
    // =========================================================================

    /**
     * @notice Returns the latest adjusted price.
     * @dev DeFi protocols call this instead of the raw oracle.
     *      Returns: rawPrice × (baseScaleFactor / currentScaleFactor) × manualAdjustment
     */
    function latestRoundData() external view returns (
        uint80 roundId,
        int256 answer,
        uint256 startedAt,
        uint256 updatedAt,
        uint80 answeredInRound
    ) {
        // Get raw price from underlying oracle
        (roundId, answer, startedAt, updatedAt, answeredInRound) =
            IChainlinkAggregator(underlyingOracle).latestRoundData();

        // Apply scaleFactor adjustment
        uint256 currentScale = IERCA(ercaToken).scaleFactor();

        if (currentScale != baseScaleFactor && currentScale > 0) {
            // adjustedPrice = rawPrice × baseScale / currentScale
            // For 2:1 split: currentScale = 2×baseScale → price halves ✓
            // For 1:10 reverse: currentScale = baseScale/10 → price 10× ✓
            answer = int256(
                (uint256(answer) * baseScaleFactor * manualAdjustmentBps) /
                (currentScale * 10000)
            );
        } else if (manualAdjustmentBps != 10000) {
            answer = int256(uint256(answer) * manualAdjustmentBps / 10000);
        }

        return (roundId, answer, startedAt, updatedAt, answeredInRound);
    }

    /**
     * @notice Returns oracle decimals (passthrough).
     */
    function decimals() external view returns (uint8) {
        return oracleDecimals;
    }

    /**
     * @notice Returns oracle description with wrapper note.
     */
    function description() external view returns (string memory) {
        return string(abi.encodePacked(
            "ERC-CA Adjusted: ",
            IChainlinkAggregator(underlyingOracle).description()
        ));
    }

    // =========================================================================
    //               CORPORATE ACTION ADJUSTMENT FUNCTIONS
    //        (called by the LendingAdapter or directly by admin)
    // =========================================================================

    /**
     * @notice Adjust for a stock split.
     * @dev The scaleFactor-based adjustment is automatic via latestRoundData().
     *      This function is called to emit events and validate the adjustment.
     */
    function adjustForSplit(
        address token,
        uint256 numerator,
        uint256 denominator
    ) external {
        require(token == ercaToken, "OracleWrapper: wrong token");
        // The adjustment is automatic via scaleFactor in latestRoundData()
        // This call is for logging and validation
        emit SplitAdjustmentApplied(numerator, denominator);
    }

    /**
     * @notice Adjust for a spinoff value reduction.
     * @dev Spinoffs reduce the parent token's value by the spinoff's percentage.
     *      The oracle won't capture this immediately, so we apply a manual reduction.
     *
     * @param token     The ERC-CA token
     * @param ratioNum  Spinoff ratio numerator (value fraction going to child)
     * @param ratioDen  Spinoff ratio denominator
     */
    function adjustForSpinoff(
        address token,
        uint256 ratioNum,
        uint256 ratioDen
    ) external {
        require(token == ercaToken, "OracleWrapper: wrong token");

        // Calculate value reduction: if 20% of value goes to child,
        // parent retains 80% → manualAdjustmentBps = 8000
        uint256 reductionBps = (ratioNum * 10000) / ratioDen;
        manualAdjustmentBps = (manualAdjustmentBps * (10000 - reductionBps)) / 10000;

        emit SpinoffAdjustmentApplied(reductionBps);
    }

    /**
     * @notice Reset manual adjustment once the real oracle catches up.
     * @dev Called by admin when the underlying oracle reflects the new price.
     */
    function resetManualAdjustment() external {
        require(msg.sender == admin, "OracleWrapper: unauthorized");
        manualAdjustmentBps = 10000;
        emit ManualAdjustmentApplied(10000, "Reset to 100%");
    }

    /**
     * @notice Apply an arbitrary manual adjustment.
     * @dev For edge cases not covered by automatic logic.
     */
    function setManualAdjustment(uint256 bps, string calldata reason) external {
        require(msg.sender == admin, "OracleWrapper: unauthorized");
        require(bps > 0 && bps <= 100000, "OracleWrapper: invalid bps");
        manualAdjustmentBps = bps;
        emit ManualAdjustmentApplied(bps, reason);
    }

    // =========================================================================
    //                      VIEW FUNCTIONS
    // =========================================================================

    /**
     * @notice Get the current effective adjustment multiplier.
     * @return scaleMult The scaleFactor-based multiplier (1e18 = no adjustment)
     * @return manualMult The manual adjustment in bps (10000 = no adjustment)
     */
    function getAdjustmentFactors() external view returns (uint256 scaleMult, uint256 manualMult) {
        uint256 currentScale = IERCA(ercaToken).scaleFactor();
        scaleMult = (baseScaleFactor * 1e18) / currentScale;
        manualMult = manualAdjustmentBps;
    }

    /**
     * @notice Get the raw unadjusted price from the underlying oracle.
     */
    function getRawPrice() external view returns (int256) {
        (, int256 answer,,,) = IChainlinkAggregator(underlyingOracle).latestRoundData();
        return answer;
    }

    /**
     * @notice Get the adjusted price.
     */
    function getAdjustedPrice() external view returns (int256) {
        (, int256 answer,,,) = this.latestRoundData();
        return answer;
    }
}

// =========================================================================
//                   EXTERNAL INTERFACES
// =========================================================================

interface IChainlinkAggregator {
    function latestRoundData() external view returns (
        uint80 roundId,
        int256 answer,
        uint256 startedAt,
        uint256 updatedAt,
        uint80 answeredInRound
    );
    function decimals() external view returns (uint8);
    function description() external view returns (string memory);
}
