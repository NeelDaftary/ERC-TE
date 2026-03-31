// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/**
 * @title ICorporateActionReceiver
 * @notice Standard interface that DeFi protocols MUST implement to hold ERC-CA tokens.
 *
 * This is the MONOLITH INTERFACE — it covers all corporate action types so that
 * DeFi protocols integrate once and are automatically compatible with any future
 * corporate action a token issuer may execute.
 *
 * Protocols that do not implement this interface can be blocked from receiving
 * ERC-CA tokens (configurable by issuer via the transfer restriction layer).
 *
 * Each callback returns a bytes4 selector to confirm successful handling.
 * If a protocol cannot handle an action, it SHOULD revert, which the token
 * contract will interpret based on its configured failure mode (pause transfers
 * to that protocol, or proceed with degraded functionality).
 *
 * IMPORTANT: All callbacks are invoked during the EXECUTE phase of a corporate
 * action, after the ANNOUNCE and PREPARE phases have elapsed. Protocols have
 * the full timelock window to prepare (e.g., pause new deposits, adjust oracles).
 */
interface ICorporateActionReceiver {

    // =========================================================================
    //                          STRUCTURAL CHANGES
    // =========================================================================

    /**
     * @notice Called when a stock split or reverse split is executed.
     * @dev The token's scaleFactor has already been updated when this is called.
     *      `balanceOf(address(this))` already reflects the post-split balance.
     *      Protocols MUST adjust internal accounting (reserves, collateral records,
     *      oracle references, position sizes) to reflect the new per-unit price.
     *
     * @param token         Address of the ERC-CA token executing the split
     * @param numerator     Split ratio numerator (e.g., 2 for a 2:1 split)
     * @param denominator   Split ratio denominator (e.g., 1 for a 2:1 split)
     * @param recordBlock   Block number at which the split was snapshotted
     * @param data          Optional issuer-provided context (e.g., effective date)
     * @return selector     `ICorporateActionReceiver.onSplit.selector`
     */
    function onSplit(
        address token,
        uint256 numerator,
        uint256 denominator,
        uint256 recordBlock,
        bytes calldata data
    ) external returns (bytes4 selector);

    // =========================================================================
    //                            DISTRIBUTIONS
    // =========================================================================

    /**
     * @notice Called when a cash dividend is declared and the distribution is ready.
     * @dev The protocol is the holder of record for tokens it custodies. It MUST
     *      either: (a) claim the dividend and distribute to beneficial owners
     *      (LPs, depositors), or (b) delegate claiming to a BeneficialOwnership
     *      resolver that handles distribution directly.
     *
     *      `distributionToken` is the token being distributed (e.g., USDC).
     *      `amountPerShare` is denominated in distributionToken's decimals,
     *      scaled by 1e18 for precision.
     *
     * @param token              Address of the ERC-CA token
     * @param distributionToken  Address of the payout token (e.g., USDC)
     * @param amountPerShare     Amount per 1e18 shares (pre-scaleFactor)
     * @param recordBlock        Block at which balances were snapshotted
     * @param claimDeadline      Timestamp after which unclaimed dividends revert to issuer
     * @param data               Optional context
     * @return selector          `ICorporateActionReceiver.onCashDividend.selector`
     */
    function onCashDividend(
        address token,
        address distributionToken,
        uint256 amountPerShare,
        uint256 recordBlock,
        uint256 claimDeadline,
        bytes calldata data
    ) external returns (bytes4 selector);

    /**
     * @notice Called when a stock dividend or bonus issue is executed.
     * @dev Mechanically similar to a split — additional shares are distributed.
     *      The key difference: stock dividends are often smaller than splits
     *      (e.g., 5% bonus vs. 2:1 split) and may have different tax treatment.
     *      The token's scaleFactor is adjusted before this callback.
     *
     * @param token         Address of the ERC-CA token
     * @param bonusNumerator    Additional shares per denominator existing shares
     * @param bonusDenominator  Base shares (e.g., 5/100 = 5% stock dividend)
     * @param recordBlock   Block at which balances were snapshotted
     * @param data          Optional context
     * @return selector     `ICorporateActionReceiver.onStockDividend.selector`
     */
    function onStockDividend(
        address token,
        uint256 bonusNumerator,
        uint256 bonusDenominator,
        uint256 recordBlock,
        bytes calldata data
    ) external returns (bytes4 selector);

    /**
     * @notice Called when a spin-off distributes a new child token to holders.
     * @dev The protocol receives child tokens proportional to its holdings of
     *      the parent token. It MUST distribute child tokens to beneficial owners
     *      or make them claimable. Parent token value typically decreases.
     *
     * @param parentToken   Address of the parent ERC-CA token
     * @param childToken    Address of the newly created child token
     * @param ratioNum      Child tokens per ratioNum/ratioDen parent shares
     * @param ratioDen      Denominator of the distribution ratio
     * @param recordBlock   Block at which parent balances were snapshotted
     * @param data          Optional context (child token details, etc.)
     * @return selector     `ICorporateActionReceiver.onSpinoff.selector`
     */
    function onSpinoff(
        address parentToken,
        address childToken,
        uint256 ratioNum,
        uint256 ratioDen,
        uint256 recordBlock,
        bytes calldata data
    ) external returns (bytes4 selector);

    // =========================================================================
    //                          REORGANIZATIONS
    // =========================================================================

    /**
     * @notice Called when a merger/acquisition converts this token into another.
     * @dev After this callback, the old token will enter CONVERTED state and
     *      transfers will be disabled. The protocol MUST:
     *      1. Convert all internal positions from oldToken to newToken
     *      2. Update oracle references
     *      3. Adjust collateral/debt calculations for the new token
     *      4. The conversion itself is handled by calling oldToken.convert()
     *
     * @param oldToken      Address of the token being retired
     * @param newToken      Address of the replacement token
     * @param conversionNum Conversion ratio numerator (newToken per old)
     * @param conversionDen Conversion ratio denominator
     * @param deadline      Timestamp by which conversion must be completed
     * @param data          Optional context (acquirer info, cash component, etc.)
     * @return selector     `ICorporateActionReceiver.onMerger.selector`
     */
    function onMerger(
        address oldToken,
        address newToken,
        uint256 conversionNum,
        uint256 conversionDen,
        uint256 deadline,
        bytes calldata data
    ) external returns (bytes4 selector);

    // =========================================================================
    //                         RIGHTS-BASED ACTIONS
    // =========================================================================

    /**
     * @notice Called when a rights issue grants subscription rights to holders.
     * @dev Rights are issued as a separate ERC-20 token. The protocol MUST
     *      distribute rights tokens to beneficial owners (LPs, depositors).
     *      Rights may be exercisable or tradeable.
     *
     * @param token         Address of the ERC-CA token
     * @param rightsToken   Address of the rights token (ERC-20)
     * @param rightsPerShare Rights per 1e18 shares
     * @param exercisePrice Price to exercise each right (in payment token)
     * @param paymentToken  Token used to pay exercise price
     * @param exerciseDeadline Timestamp after which rights expire
     * @param data          Optional context
     * @return selector     `ICorporateActionReceiver.onRightsIssue.selector`
     */
    function onRightsIssue(
        address token,
        address rightsToken,
        uint256 rightsPerShare,
        uint256 exercisePrice,
        address paymentToken,
        uint256 exerciseDeadline,
        bytes calldata data
    ) external returns (bytes4 selector);

    /**
     * @notice Called when a tender offer / buyback is initiated.
     * @dev Informational — the protocol MAY choose to participate or ignore.
     *      Protocols that hold tokens on behalf of users SHOULD notify users
     *      and potentially provide a mechanism for users to tender.
     *
     * @param token         Address of the ERC-CA token
     * @param tenderPrice   Price offered per share (in payment token)
     * @param paymentToken  Token used for payment
     * @param deadline      Tender offer expiration
     * @param minAcceptance Minimum shares needed for offer to proceed
     * @param data          Optional context (offer conditions, proration rules)
     * @return selector     `ICorporateActionReceiver.onTenderOffer.selector`
     */
    function onTenderOffer(
        address token,
        uint256 tenderPrice,
        address paymentToken,
        uint256 deadline,
        uint256 minAcceptance,
        bytes calldata data
    ) external returns (bytes4 selector);

    // =========================================================================
    //                              METADATA
    // =========================================================================

    /**
     * @notice Called when token metadata (name, symbol) changes.
     * @dev Informational only. No accounting changes needed.
     *
     * @param token     Address of the ERC-CA token
     * @param newName   New token name
     * @param newSymbol New token symbol
     * @return selector `ICorporateActionReceiver.onMetadataChange.selector`
     */
    function onMetadataChange(
        address token,
        string calldata newName,
        string calldata newSymbol
    ) external returns (bytes4 selector);

    // =========================================================================
    //                          LIFECYCLE CONTROLS
    // =========================================================================

    /**
     * @notice Called when the token enters a preparation phase before a
     *         corporate action executes. Protocols SHOULD pause new deposits
     *         or take other preparatory measures.
     *
     * @param token      Address of the ERC-CA token
     * @param actionType Enum identifier for the upcoming action type
     * @param executeAt  Timestamp when the action will execute
     * @param data       Action-specific preparation data
     * @return selector  `ICorporateActionReceiver.onActionAnnounced.selector`
     */
    function onActionAnnounced(
        address token,
        uint8 actionType,
        uint256 executeAt,
        bytes calldata data
    ) external returns (bytes4 selector);

    /**
     * @notice Called when transfers are frozen/unfrozen during a corporate action.
     * @param token     Address of the ERC-CA token
     * @param frozen    True if transfers are now frozen, false if resumed
     * @return selector `ICorporateActionReceiver.onTransferStateChange.selector`
     */
    function onTransferStateChange(
        address token,
        bool frozen
    ) external returns (bytes4 selector);

    // =========================================================================
    //                          INTROSPECTION
    // =========================================================================

    /**
     * @notice Returns true if this contract supports the ICorporateActionReceiver interface.
     * @dev Used by the token to determine if a recipient can handle corporate actions.
     */
    function supportsCorporateActions() external view returns (bool);
}
