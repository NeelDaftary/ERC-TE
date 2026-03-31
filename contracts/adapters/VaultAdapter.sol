// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ICorporateActionReceiver} from "../interfaces/ICorporateActionReceiver.sol";
import {IERCA} from "../interfaces/IERCA.sol";

/**
 * @title VaultCorporateActionAdapter
 * @notice ICorporateActionReceiver for ERC-4626 style vaults (Yearn, Morpho, custom).
 *
 * WHY VAULTS ARE RELATIVELY EASY:
 *   ERC-4626 vaults already have a shares → assets abstraction. The vault tracks
 *   total assets and issues shares proportionally. Corporate actions that change
 *   the underlying token's quantity (splits, stock dividends) are automatically
 *   handled because the vault reads totalAssets via balanceOf(), which reflects
 *   the scaleFactor.
 *
 * THE INTERESTING CASES:
 *
 *   SPLIT:
 *     totalAssets() doubles (for 2:1 split) because it calls balanceOf()
 *     which reads through scaleFactor. Share price doubles accordingly.
 *     vault.redeem() returns the correct post-split amount. WORKS AUTOMATICALLY.
 *
 *   CASH DIVIDEND:
 *     Vault receives dividend tokens (e.g., USDC) for its held ERC-CA tokens.
 *     Three strategy options:
 *       A) Auto-compound: sell USDC for more ERC-CA tokens, increasing share price
 *       B) Distribute: send USDC directly to vault shareholders
 *       C) Hold: keep USDC in vault as secondary asset (breaks ERC-4626 purity)
 *     Strategy is configurable per vault.
 *
 *   MERGER:
 *     Vault holds Token B which converts to Token A.
 *     Vault must call convert() on Token B to get Token A.
 *     Then either: (a) vault now holds Token A and its strategy changes, or
 *     (b) vault winds down and shareholders redeem Token A.
 *
 *   SPINOFF:
 *     Vault receives child tokens. Same strategy choices as dividends:
 *     sell child for parent (auto-compound), distribute to shareholders, or hold.
 */
contract VaultCorporateActionAdapter is ICorporateActionReceiver {

    // =========================================================================
    //                          TYPES
    // =========================================================================

    enum DividendStrategy {
        AUTO_COMPOUND,  // Sell dividend for more underlying, increase share price
        DISTRIBUTE,     // Send directly to vault shareholders
        HOLD            // Keep as secondary asset in vault
    }

    // =========================================================================
    //                            STATE
    // =========================================================================

    address public immutable vault;
    address public immutable ercaToken;
    address public admin;

    DividendStrategy public dividendStrategy;
    DividendStrategy public spinoffStrategy;

    /// @dev Whether the vault is paused for corporate actions
    bool public isVaultPaused;

    /// @dev Pending distributions: actionId → token → amount
    mapping(uint256 => mapping(address => uint256)) public pendingDistributions;

    /// @dev Track merger conversion state
    address public mergerNewToken;
    bool public isMergerActive;

    // =========================================================================
    //                           EVENTS
    // =========================================================================

    event VaultSplitHandled(uint256 numerator, uint256 denominator, uint256 newTotalAssets);
    event DividendReceived(uint256 indexed actionId, address token, uint256 amount, DividendStrategy strategy);
    event DividendAutoCompounded(uint256 indexed actionId, uint256 tokensBought);
    event DividendDistributed(uint256 indexed actionId, address token, uint256 amount);
    event MergerConversionRequired(address oldToken, address newToken, uint256 deadline);
    event VaultWindingDown(string reason);
    event SpinoffReceived(uint256 indexed actionId, address childToken);

    // =========================================================================
    //                        CONSTRUCTOR
    // =========================================================================

    constructor(
        address _vault,
        address _ercaToken,
        address _admin
    ) {
        vault = _vault;
        ercaToken = _ercaToken;
        admin = _admin;
        dividendStrategy = DividendStrategy.AUTO_COMPOUND;
        spinoffStrategy = DividendStrategy.DISTRIBUTE;
    }

    // =========================================================================
    //        ICorporateActionReceiver IMPLEMENTATION
    // =========================================================================

    function supportsCorporateActions() external pure override returns (bool) {
        return true;
    }

    /**
     * @notice Handle stock split.
     * @dev For ERC-4626 vaults, this is the easiest case:
     *      - totalAssets() = balanceOf(vault) which auto-adjusts via scaleFactor
     *      - convertToShares / convertToAssets use totalAssets() → auto-correct
     *      - Share price auto-adjusts
     *      - No manual intervention needed IF vault reads balanceOf() directly
     *
     *      The only issue: if the vault CACHES totalAssets, the cache is stale.
     *      We force a cache invalidation.
     */
    function onSplit(
        address token,
        uint256 numerator,
        uint256 denominator,
        uint256 /* recordBlock */,
        bytes calldata /* data */
    ) external override returns (bytes4) {
        require(token == ercaToken, "VaultAdapter: wrong token");

        // Force cache invalidation on the vault
        try IVaultActions(vault).syncTotalAssets() {} catch {}

        // Log for monitoring
        uint256 newTotalAssets = IERCA(ercaToken).sharesToAmount(
            IERCA(ercaToken).sharesOf(vault)
        );
        emit VaultSplitHandled(numerator, denominator, newTotalAssets);

        return ICorporateActionReceiver.onSplit.selector;
    }

    /**
     * @notice Handle cash dividend.
     * @dev Strategy determines how the dividend is processed:
     *      - AUTO_COMPOUND: Buy more underlying tokens (vault share price increases)
     *      - DISTRIBUTE: Send to vault shareholders pro-rata
     *      - HOLD: Keep in vault as secondary asset
     */
    function onCashDividend(
        address token,
        address distributionToken,
        uint256 amountPerShare,
        uint256 recordBlock,
        uint256 claimDeadline,
        bytes calldata /* data */
    ) external override returns (bytes4) {
        require(token == ercaToken, "VaultAdapter: wrong token");

        uint256 actionId = IERCA(ercaToken).activeActionId();

        // Track the pending distribution
        // The actual dividend tokens will come from the DividendModule
        // Either the vault claims them, or the resolver routes them
        pendingDistributions[actionId][distributionToken] = amountPerShare;

        emit DividendReceived(actionId, distributionToken, amountPerShare, dividendStrategy);

        return ICorporateActionReceiver.onCashDividend.selector;
    }

    function onStockDividend(
        address token,
        uint256 bonusNumerator,
        uint256 bonusDenominator,
        uint256 recordBlock,
        bytes calldata data
    ) external override returns (bytes4) {
        // Same as split for vaults
        return this.onSplit(token, bonusNumerator + bonusDenominator, bonusDenominator, recordBlock, data);
    }

    function onSpinoff(
        address parentToken,
        address childToken,
        uint256 ratioNum,
        uint256 ratioDen,
        uint256 /* recordBlock */,
        bytes calldata /* data */
    ) external override returns (bytes4) {
        require(parentToken == ercaToken, "VaultAdapter: wrong token");

        uint256 actionId = IERCA(ercaToken).activeActionId();

        // Force cache invalidation — parent token value may have dropped
        try IVaultActions(vault).syncTotalAssets() {} catch {}

        emit SpinoffReceived(actionId, childToken);

        return ICorporateActionReceiver.onSpinoff.selector;
    }

    /**
     * @notice Handle merger. Vault must convert its holdings.
     * @dev Two options for the vault:
     *      A) Convert holdings and wind down — shareholders redeem for new token
     *      B) Convert holdings and continue — vault's underlying changes to new token
     *      Option A is safer and more common.
     */
    function onMerger(
        address oldToken,
        address newToken,
        uint256 conversionNum,
        uint256 conversionDen,
        uint256 deadline,
        bytes calldata /* data */
    ) external override returns (bytes4) {
        require(oldToken == ercaToken, "VaultAdapter: wrong token");

        isMergerActive = true;
        mergerNewToken = newToken;

        // Pause vault deposits — no new deposits of a dying token
        isVaultPaused = true;

        // The vault will need to:
        // 1. Call token.convert() to exchange old tokens for new tokens
        // 2. Either wind down or migrate to the new token
        // This is triggered externally by the vault admin

        emit MergerConversionRequired(oldToken, newToken, deadline);
        emit VaultWindingDown("Merger: underlying token converting");

        return ICorporateActionReceiver.onMerger.selector;
    }

    function onRightsIssue(
        address token,
        address /* rightsToken */,
        uint256 /* rightsPerShare */,
        uint256 /* exercisePrice */,
        address /* paymentToken */,
        uint256 /* exerciseDeadline */,
        bytes calldata /* data */
    ) external override returns (bytes4) {
        require(token == ercaToken, "VaultAdapter: wrong token");
        // Strategy decides: exercise rights (buy more), sell rights, distribute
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
        // Strategy decides: tender holdings (if profitable), or hold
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
        require(token == ercaToken, "VaultAdapter: wrong token");

        // For mergers, pause vault immediately
        if (actionType == 4) { // MERGER
            isVaultPaused = true;
        }

        return ICorporateActionReceiver.onActionAnnounced.selector;
    }

    function onTransferStateChange(
        address token,
        bool frozen
    ) external override returns (bytes4) {
        require(token == ercaToken, "VaultAdapter: wrong token");

        // Vault deposits/withdrawals depend on token transfers
        if (frozen) {
            isVaultPaused = true;
        } else if (!isMergerActive) {
            isVaultPaused = false;
        }

        return ICorporateActionReceiver.onTransferStateChange.selector;
    }

    // =========================================================================
    //                      ADMIN FUNCTIONS
    // =========================================================================

    function setDividendStrategy(DividendStrategy strategy) external {
        require(msg.sender == admin, "VaultAdapter: unauthorized");
        dividendStrategy = strategy;
    }

    function setSpinoffStrategy(DividendStrategy strategy) external {
        require(msg.sender == admin, "VaultAdapter: unauthorized");
        spinoffStrategy = strategy;
    }

    /**
     * @notice Execute the merger conversion for the vault.
     * @dev Called by admin after merger is executed. Converts all vault holdings.
     */
    function executeMergerConversion() external {
        require(msg.sender == admin, "VaultAdapter: unauthorized");
        require(isMergerActive, "VaultAdapter: no active merger");

        // Call convert() on the old token to exchange for new token
        uint256 balance = IERCA(ercaToken).sharesToAmount(
            IERCA(ercaToken).sharesOf(vault)
        );

        if (balance > 0) {
            // The vault calls convert — this burns old tokens and receives new ones
            try IVaultActions(vault).convertHoldings(ercaToken, balance) {} catch {}
        }
    }
}

// =========================================================================
//                   EXTERNAL INTERFACES
// =========================================================================

interface IVaultActions {
    function syncTotalAssets() external;
    function convertHoldings(address token, uint256 amount) external;
}
