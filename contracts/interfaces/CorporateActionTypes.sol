// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/**
 * @title CorporateActionTypes
 * @notice Shared types, enums, and data structures for the ERC-CA standard.
 */
library CorporateActionTypes {

    // =========================================================================
    //                          ACTION CATEGORIES
    // =========================================================================

    /**
     * @notice Enumeration of all supported corporate action types.
     * @dev Used in the lifecycle state machine and event emissions.
     *      New action types can be added by deploying new modules —
     *      the enum is extensible via the CUSTOM range (128+).
     */
    enum ActionType {
        // Structural (0-15)
        SPLIT,              // 0: Stock split or reverse split
        // Distributions (16-31)
        CASH_DIVIDEND,      // 1: Cash distribution to holders
        STOCK_DIVIDEND,     // 2: Additional shares to holders
        SPINOFF,            // 3: New token distributed to holders
        // Reorganizations (32-47)
        MERGER,             // 4: Token conversion to another token
        // Rights (48-63)
        RIGHTS_ISSUE,       // 5: Subscription rights to holders
        TENDER_OFFER,       // 6: Buyback offer from issuer
        // Metadata (64-79)
        METADATA_CHANGE,    // 7: Name/symbol change
        // Reserved for future standard actions (8-127)
        // Custom actions (128+) — issuer-defined via modules
        CUSTOM              // 8: Placeholder for module-defined actions
    }

    // =========================================================================
    //                     ACTION LIFECYCLE STATES
    // =========================================================================

    /**
     * @notice Lifecycle states for a corporate action.
     * @dev Every action progresses through these states linearly.
     *      State transitions are enforced by the dispatcher.
     *
     *      ANNOUNCED → PREPARING → EXECUTING → SETTLED
     *                                        → CANCELLED (from ANNOUNCED or PREPARING only)
     */
    enum ActionState {
        NONE,           // 0: No action (default)
        ANNOUNCED,      // 1: Action declared, timelock countdown started
        PREPARING,      // 2: Preparation window — protocols adjusting
        EXECUTING,      // 3: Action is being executed (callbacks firing)
        SETTLED,        // 4: Action complete, all callbacks returned
        CANCELLED,      // 5: Action was cancelled before execution
        FAILED          // 6: Action execution failed (partial rollback)
    }

    // =========================================================================
    //                        ACTION DESCRIPTORS
    // =========================================================================

    /**
     * @notice Core metadata for any corporate action.
     */
    struct ActionRecord {
        uint256 actionId;           // Unique sequential ID
        ActionType actionType;      // Type of action
        ActionState state;          // Current lifecycle state
        uint256 announcedAt;        // Timestamp of announcement
        uint256 prepareAt;          // Timestamp when preparation begins
        uint256 executeAt;          // Timestamp when execution is permitted
        uint256 settledAt;          // Timestamp when settlement completed
        uint256 recordBlock;        // Block number for balance snapshots
        address initiator;          // Address that initiated the action
        bytes32 dataHash;           // Hash of the action parameters for verification
    }

    /**
     * @notice Parameters for a stock split.
     */
    struct SplitParams {
        uint256 numerator;      // New shares per denominator old shares
        uint256 denominator;    // Base (e.g., 2/1 = 2:1 forward split, 1/10 = 1:10 reverse)
    }

    /**
     * @notice Parameters for a cash dividend.
     */
    struct CashDividendParams {
        address distributionToken;  // Token being distributed (e.g., USDC)
        uint256 amountPerShare;     // Amount per 1e18 internal shares
        uint256 totalAmount;        // Total distribution pool
        uint256 claimDeadline;      // Expiry for claims
    }

    /**
     * @notice Parameters for a stock dividend / bonus issue.
     */
    struct StockDividendParams {
        uint256 bonusNumerator;     // Additional shares per denominator
        uint256 bonusDenominator;   // Base shares
    }

    /**
     * @notice Parameters for a spin-off.
     */
    struct SpinoffParams {
        address childToken;         // Newly created child token
        uint256 ratioNumerator;     // Child tokens per parent share
        uint256 ratioDenominator;   // Denominator
        uint256 parentValueReduction; // Basis points reduction in parent value (e.g., 2000 = 20%)
    }

    /**
     * @notice Parameters for a merger / acquisition.
     */
    struct MergerParams {
        address newToken;           // Replacement token
        uint256 conversionNum;      // New tokens per old token (numerator)
        uint256 conversionDen;      // Denominator
        address cashComponent;      // Optional cash component token (address(0) if none)
        uint256 cashPerShare;       // Cash per share (0 if pure stock merger)
        uint256 conversionDeadline; // Forced conversion after this timestamp
    }

    /**
     * @notice Parameters for a rights issue.
     */
    struct RightsIssueParams {
        address rightsToken;        // Separate ERC-20 representing the rights
        uint256 rightsPerShare;     // Rights per 1e18 shares
        uint256 exercisePrice;      // Price to exercise each right
        address paymentToken;       // Token to pay exercise price
        uint256 exerciseDeadline;   // Expiry for exercise
        uint256 subscriptionRatio;  // Rights needed to subscribe for 1 new share
    }

    /**
     * @notice Parameters for a tender offer / buyback.
     */
    struct TenderOfferParams {
        uint256 tenderPrice;        // Price per share offered
        address paymentToken;       // Payment token
        uint256 maxShares;          // Maximum shares the issuer will buy
        uint256 minAcceptance;      // Minimum shares for offer to succeed
        uint256 deadline;           // Offer expiry
        bool isProrated;            // Whether over-subscribed tenders are prorated
    }

    // =========================================================================
    //                        PROTOCOL REGISTRY
    // =========================================================================

    /**
     * @notice Registration record for a DeFi protocol that holds ERC-CA tokens.
     */
    struct ProtocolRecord {
        address protocol;           // Protocol contract address
        bool isRegistered;          // Whether currently registered
        bool supportsCallbacks;     // Whether protocol implements ICorporateActionReceiver
        uint256 registeredAt;       // Registration timestamp
        bytes32 protocolType;       // Identifier (e.g., keccak256("AMM"), keccak256("LENDING"))
    }

    // =========================================================================
    //                              EVENTS
    // =========================================================================

    // Lifecycle events
    event ActionAnnounced(uint256 indexed actionId, ActionType indexed actionType, uint256 executeAt, bytes32 dataHash);
    event ActionPreparing(uint256 indexed actionId, uint256 prepareAt);
    event ActionExecuted(uint256 indexed actionId, ActionType indexed actionType, uint256 settledAt);
    event ActionCancelled(uint256 indexed actionId, string reason);
    event ActionFailed(uint256 indexed actionId, address failedProtocol, bytes reason);

    // Protocol registry events
    event ProtocolRegistered(address indexed protocol, bytes32 protocolType);
    event ProtocolUnregistered(address indexed protocol);

    // Specific action events
    event SplitExecuted(uint256 indexed actionId, uint256 numerator, uint256 denominator, uint256 newScaleFactor);
    event DividendDeclared(uint256 indexed actionId, address distributionToken, uint256 amountPerShare, uint256 recordBlock);
    event DividendClaimed(uint256 indexed actionId, address indexed claimant, uint256 amount);
    event SpinoffExecuted(uint256 indexed actionId, address indexed childToken, uint256 ratioNum, uint256 ratioDen);
    event MergerExecuted(uint256 indexed actionId, address indexed newToken, uint256 convNum, uint256 convDen);
    event RightsIssued(uint256 indexed actionId, address indexed rightsToken, uint256 exercisePrice, uint256 deadline);
    event TenderOfferOpened(uint256 indexed actionId, uint256 tenderPrice, uint256 deadline);
    event TokensConverted(address indexed holder, uint256 oldAmount, uint256 newAmount);
    event MetadataChanged(string newName, string newSymbol);
}
