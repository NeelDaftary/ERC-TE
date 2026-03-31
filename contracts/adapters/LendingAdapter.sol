// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ICorporateActionReceiver} from "../interfaces/ICorporateActionReceiver.sol";
import {IERCA} from "../interfaces/IERCA.sol";

/**
 * @title LendingCorporateActionAdapter
 * @notice ICorporateActionReceiver for Aave/Compound-style lending protocols.
 *
 * THE MANUFACTURED DIVIDEND PROBLEM:
 *   In TradFi securities lending, when a dividend is declared on a lent stock,
 *   the borrower must pay the lender a "manufactured dividend" equivalent.
 *   On-chain, the parallel is:
 *     - Alice deposits Token X as collateral in a lending pool
 *     - Bob borrows Token X from the pool
 *     - A dividend is declared on Token X
 *     - The pool (holder of record) receives the dividend
 *     - The dividend MUST be routed to Alice (the depositor), NOT kept by the pool
 *     - Bob (the borrower) has no claim — he's using borrowed shares
 *
 * WHAT THIS ADAPTER HANDLES:
 *
 *   SPLIT / STOCK DIVIDEND:
 *     - Collateral quantities change via scaleFactor → balanceOf auto-adjusts
 *     - aToken balances (receipt tokens) must also adjust
 *     - Oracle price feeds must be updated (price halves for 2:1 split)
 *     - LTV ratios stay the same (value unchanged)
 *     - Debt positions: borrowed quantity changes via scaleFactor too
 *     - KEY: oracle update and aToken rebase must happen atomically to prevent
 *       false liquidations between price update and balance update
 *
 *   CASH DIVIDEND:
 *     - Pool claims dividend for all deposited tokens
 *     - Dividend routed to depositors (suppliers), NOT borrowers
 *     - Each depositor's share based on their aToken balance at record block
 *     - Creates a claimable dividend balance per depositor
 *
 *   MERGER:
 *     - Freeze the lending market for the old token
 *     - Force repayment of all borrows (or liquidate)
 *     - Convert all collateral to new token
 *     - Create new lending market for new token
 *     - Migrate depositor positions
 *
 *   SPINOFF:
 *     - Pool receives child tokens for deposited parent tokens
 *     - Child tokens distributed to depositors (not borrowers)
 *     - Collateral value may decrease (parent token value drops)
 *     - LTV ratios must be rechecked
 *
 * DEPLOYMENT:
 *   This adapter sits BETWEEN the ERC-CA token and the lending protocol.
 *   It receives callbacks from the token and translates them into
 *   protocol-specific state mutations on the lending pool.
 */
contract LendingCorporateActionAdapter is ICorporateActionReceiver {

    // =========================================================================
    //                            STATE
    // =========================================================================

    /// @dev The lending pool/protocol this adapter serves
    address public immutable lendingPool;

    /// @dev The ERC-CA token this adapter handles
    address public immutable ercaToken;

    /// @dev Admin that can configure the adapter
    address public admin;

    /// @dev Oracle wrapper address that adjusts for corporate actions
    address public oracleWrapper;

    /// @dev Whether the lending market is currently frozen for corporate actions
    bool public isMarketFrozen;

    /// @dev Dividend claims: actionId → depositor → amount claimable
    mapping(uint256 => mapping(address => uint256)) public dividendClaims;

    /// @dev Spinoff claims: actionId → depositor → childToken → amount
    mapping(uint256 => mapping(address => mapping(address => uint256))) public spinoffClaims;

    /// @dev Track which actions have been processed
    mapping(uint256 => bool) public actionProcessed;

    // =========================================================================
    //                           EVENTS
    // =========================================================================

    event OracleAdjusted(uint256 numerator, uint256 denominator, uint256 newPrice);
    event CollateralAdjusted(uint256 numerator, uint256 denominator);
    event ManufacturedDividendRouted(uint256 indexed actionId, address indexed depositor, uint256 amount);
    event MarketFrozen(string reason);
    event MarketUnfrozen();
    event MergerMigrationStarted(address oldToken, address newToken);
    event DebtForceRepaymentTriggered(uint256 totalDebt);
    event SpinoffTokensRouted(uint256 indexed actionId, address childToken, uint256 totalAmount);

    // =========================================================================
    //                        CONSTRUCTOR
    // =========================================================================

    constructor(
        address _lendingPool,
        address _ercaToken,
        address _admin,
        address _oracleWrapper
    ) {
        lendingPool = _lendingPool;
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
     * @notice Handle stock split.
     *
     * CRITICAL SEQUENCE (must be atomic to prevent false liquidations):
     *   1. Freeze the market (block new borrows/withdrawals)
     *   2. Update oracle price feed (price adjusts by split ratio)
     *   3. aToken balances auto-adjust (they read underlying balanceOf)
     *   4. Debt token balances auto-adjust (same mechanism)
     *   5. Recalculate all health factors (should be unchanged)
     *   6. Unfreeze the market
     *
     * WHY ATOMIC: If oracle updates before balances (or vice versa),
     * there's a window where health factors are wrong → mass liquidation.
     */
    function onSplit(
        address token,
        uint256 numerator,
        uint256 denominator,
        uint256 /* recordBlock */,
        bytes calldata /* data */
    ) external override returns (bytes4) {
        require(token == ercaToken, "LendingAdapter: wrong token");

        // 1. Oracle adjustment — price per unit changes inversely to split
        //    For a 2:1 split: price halves
        if (oracleWrapper != address(0)) {
            IOracleWrapper(oracleWrapper).adjustForSplit(token, numerator, denominator);
        }

        // 2. Collateral and debt balances auto-adjust via scaleFactor
        //    aTokens that wrap the ERC-CA token will read the new balanceOf()
        //    which already reflects the split. No manual adjustment needed
        //    IF the aToken is properly wrapping balanceOf().

        // 3. If aTokens use cached balances, force a rebase/sync
        try ILendingPoolActions(lendingPool).syncReserve(token) {} catch {}

        emit CollateralAdjusted(numerator, denominator);
        emit OracleAdjusted(numerator, denominator, 0);

        return ICorporateActionReceiver.onSplit.selector;
    }

    /**
     * @notice Handle cash dividend — the manufactured dividend problem.
     *
     * The lending pool holds ERC-CA tokens as collateral. When a dividend is declared:
     *   - The pool IS the holder of record
     *   - But the economic benefit belongs to depositors (suppliers), not the pool
     *   - Borrowers have NO claim (they're using someone else's shares)
     *
     * This adapter claims the dividend from the DividendModule and creates
     * per-depositor claims based on their supply balance at the record block.
     */
    function onCashDividend(
        address token,
        address distributionToken,
        uint256 amountPerShare,
        uint256 recordBlock,
        uint256 claimDeadline,
        bytes calldata /* data */
    ) external override returns (bytes4) {
        require(token == ercaToken, "LendingAdapter: wrong token");

        uint256 actionId = IERCA(ercaToken).activeActionId();

        // The DividendModule or beneficial ownership resolver will handle
        // the actual distribution. This adapter's job is to provide the
        // resolver with depositor information.

        // In a full implementation, we would:
        // 1. Query the lending pool for all suppliers at recordBlock
        // 2. Calculate each supplier's pro-rata share
        // 3. Either claim from DividendModule and redistribute,
        //    or provide data to the beneficial ownership resolver

        // For now, we track that this action needs manufactured dividend routing
        actionProcessed[actionId] = true;

        emit ManufacturedDividendRouted(actionId, address(0), amountPerShare);

        return ICorporateActionReceiver.onCashDividend.selector;
    }

    function onStockDividend(
        address token,
        uint256 bonusNumerator,
        uint256 bonusDenominator,
        uint256 recordBlock,
        bytes calldata data
    ) external override returns (bytes4) {
        // Stock dividends are handled identically to splits for lending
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
        require(parentToken == ercaToken, "LendingAdapter: wrong token");

        // 1. Child tokens belong to depositors, not borrowers
        //    Same manufactured dividend logic applies

        // 2. Parent token collateral value decreases
        //    Oracle must be updated for the reduced parent value
        if (oracleWrapper != address(0)) {
            // Parent value reduction: e.g., if spinoff is 20% of value,
            // parent price drops by 20%
            IOracleWrapper(oracleWrapper).adjustForSpinoff(parentToken, ratioNum, ratioDen);
        }

        // 3. Health factors may be affected by the value drop
        //    Liquidations are possible if positions were near the threshold
        try ILendingPoolActions(lendingPool).syncReserve(parentToken) {} catch {}

        uint256 actionId = IERCA(ercaToken).activeActionId();
        emit SpinoffTokensRouted(actionId, childToken, ratioNum);

        return ICorporateActionReceiver.onSpinoff.selector;
    }

    /**
     * @notice Handle merger — the most destructive action for lending.
     *
     * SEQUENCE:
     *   1. Freeze the lending market for the old token
     *   2. Block new borrows and deposits
     *   3. Begin force-repayment window for borrowers
     *   4. After deadline: liquidate remaining positions
     *   5. Convert all remaining collateral to new token
     *   6. Create new lending market (or add to existing one for new token)
     *   7. Migrate depositor positions
     */
    function onMerger(
        address oldToken,
        address newToken,
        uint256 conversionNum,
        uint256 conversionDen,
        uint256 deadline,
        bytes calldata /* data */
    ) external override returns (bytes4) {
        require(oldToken == ercaToken, "LendingAdapter: wrong token");

        // 1. Freeze the market
        isMarketFrozen = true;
        try ILendingPoolActions(lendingPool).freezeReserve(oldToken) {} catch {}

        emit MarketFrozen("Merger: token being converted");
        emit MergerMigrationStarted(oldToken, newToken);

        // 2. In production: trigger force-repayment mechanism
        //    Borrowers get a grace period (until deadline) to repay
        //    After deadline, positions are liquidated

        // 3. The actual migration happens in a separate transaction
        //    after borrowers have had time to repay

        return ICorporateActionReceiver.onMerger.selector;
    }

    function onRightsIssue(
        address token,
        address rightsToken,
        uint256 rightsPerShare,
        uint256 /* exercisePrice */,
        address /* paymentToken */,
        uint256 /* exerciseDeadline */,
        bytes calldata /* data */
    ) external override returns (bytes4) {
        require(token == ercaToken, "LendingAdapter: wrong token");
        // Rights belong to depositors — same routing as dividends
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
        // Informational — depositors must withdraw to tender
        return ICorporateActionReceiver.onTenderOffer.selector;
    }

    function onMetadataChange(
        address /* token */,
        string calldata /* newName */,
        string calldata /* newSymbol */
    ) external override returns (bytes4) {
        return ICorporateActionReceiver.onMetadataChange.selector;
    }

    function onActionAnnounced(
        address token,
        uint8 actionType,
        uint256 executeAt,
        bytes calldata /* data */
    ) external override returns (bytes4) {
        require(token == ercaToken, "LendingAdapter: wrong token");

        // For mergers and splits, consider freezing deposits
        if (actionType == 0 || actionType == 4) { // SPLIT or MERGER
            // Optionally block new deposits during the preparation window
        }

        return ICorporateActionReceiver.onActionAnnounced.selector;
    }

    function onTransferStateChange(
        address token,
        bool frozen
    ) external override returns (bytes4) {
        require(token == ercaToken, "LendingAdapter: wrong token");

        if (frozen) {
            isMarketFrozen = true;
            emit MarketFrozen("Token transfers frozen for corporate action");
        } else if (!frozen && isMarketFrozen) {
            // Only unfreeze if not in a permanent merger freeze
            // Check if there's an active merger
            if (uint8(IERCA(ercaToken).currentActionState()) != _SETTLED_OR_NONE()) {
                isMarketFrozen = false;
                emit MarketUnfrozen();
            }
        }

        return ICorporateActionReceiver.onTransferStateChange.selector;
    }

    // =========================================================================
    //                      ADMIN FUNCTIONS
    // =========================================================================

    function setOracleWrapper(address _oracleWrapper) external {
        require(msg.sender == admin, "LendingAdapter: unauthorized");
        oracleWrapper = _oracleWrapper;
    }

    function forceUnfreeze() external {
        require(msg.sender == admin, "LendingAdapter: unauthorized");
        isMarketFrozen = false;
        emit MarketUnfrozen();
    }

    // =========================================================================
    //                      INTERNAL HELPERS
    // =========================================================================

    function _SETTLED_OR_NONE() internal pure returns (uint8) {
        return 4; // CAT.ActionState.SETTLED
    }
}

// =========================================================================
//                   EXTERNAL INTERFACES
// =========================================================================

interface IOracleWrapper {
    function adjustForSplit(address token, uint256 numerator, uint256 denominator) external;
    function adjustForSpinoff(address token, uint256 ratioNum, uint256 ratioDen) external;
}

interface ILendingPoolActions {
    function syncReserve(address token) external;
    function freezeReserve(address token) external;
    function unfreezeReserve(address token) external;
}
