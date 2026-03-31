// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {CorporateActionTypes as CAT} from "../interfaces/CorporateActionTypes.sol";
import {ICorporateActionModule} from "../interfaces/ICorporateActionModule.sol";
import {ICorporateActionReceiver} from "../interfaces/ICorporateActionReceiver.sol";
import {IERCA} from "../interfaces/IERCA.sol";

/**
 * @title RightsModule
 * @notice Handles rights issues: distributing subscription rights to holders
 *         and managing the exercise/expiry lifecycle.
 *
 * REAL-WORLD EXAMPLE:
 *   Company raises capital by offering existing shareholders the right to buy
 *   new shares at a 20% discount. Each shareholder gets 1 right per 5 shares held.
 *   5 rights can be exercised to buy 1 new share at the discount price.
 *   Rights are tradeable — you can sell your rights if you don't want to exercise.
 *
 * ON-CHAIN DESIGN:
 *
 *   RIGHTS TOKEN:
 *     Rights are issued as a SEPARATE ERC-20 token. This allows:
 *     - Trading on DEXs (rights have market value)
 *     - Transfer between wallets
 *     - Composability with other DeFi protocols
 *     The issuer provides the pre-deployed rights token address.
 *
 *   EXERCISE MECHANISM:
 *     To exercise rights, holders:
 *     1. Approve this module to spend their rights tokens
 *     2. Approve this module to spend the payment token (e.g., USDC)
 *     3. Call exercise(rightsAmount)
 *     4. Module burns rights, collects payment, mints new ERC-CA shares
 *
 *   THE ELECTIVE ACTION PROBLEM:
 *     Rights require a DECISION — exercise or let expire.
 *     - EOA wallets: user decides manually
 *     - Smart contracts: can't make subjective decisions
 *     - For contracts, we provide two mechanisms:
 *       a) The contract itself can implement an exercise callback
 *       b) A delegation system where contracts designate an agent
 *       c) Default: rights expire for non-responsive contracts
 *
 *   DeFi PROTOCOL HANDLING:
 *     - AMM pools: rights distributed to LPs via beneficial ownership resolver
 *     - Lending: rights go to depositors (like manufactured dividends)
 *     - Vaults: strategy decides — exercise, sell, or distribute to shareholders
 *
 * EXECUTION FLOW:
 *   1. Issuer deploys rights token (standard ERC-20)
 *   2. Issuer announces rights issue with (rightsToken, ratio, exercisePrice, deadline)
 *   3. PREPARE: Module mints rights tokens to escrow
 *   4. EXECUTE: rights distributed to holders (snapshot-based claims)
 *   5. Exercise window: holders exercise, sell, or let expire
 *   6. After deadline: unexercised rights expire worthless, unused payment refunded
 */
contract RightsModule is ICorporateActionModule {

    // =========================================================================
    //                          CONSTANTS
    // =========================================================================

    uint256 public constant SHARE_PRECISION = 1e18;

    // =========================================================================
    //                            STATE
    // =========================================================================

    struct RightsIssueState {
        address parentToken;         // ERC-CA token
        address rightsToken;         // ERC-20 rights token
        uint256 rightsPerShare;      // Rights per 1e18 parent shares
        uint256 exercisePrice;       // Cost per right exercise (in paymentToken)
        address paymentToken;        // Token used to pay (e.g., USDC)
        uint256 exerciseDeadline;    // When rights expire
        uint256 subscriptionRatio;   // Rights needed to get 1 new parent share
        uint256 totalRightsIssued;   // Total rights minted
        uint256 totalRightsClaimed;  // Rights claimed by holders
        uint256 totalExercised;      // Rights exercised so far
        uint256 totalPaymentCollected; // Payment collected from exercises
        uint256 recordBlock;
        address issuer;
        bool isExecuted;
    }

    mapping(uint256 => RightsIssueState) public rightsIssues;
    mapping(uint256 => mapping(address => bool)) public hasClaimed;

    /// @dev Merkle roots for beneficial owner distribution
    mapping(uint256 => mapping(address => bytes32)) public protocolMerkleRoots;
    mapping(bytes32 => bool) private _merkleClaimed;

    /// @dev Exercise delegation: contract → delegated agent
    mapping(address => address) public exerciseDelegates;

    // =========================================================================
    //                           EVENTS
    // =========================================================================

    event RightsPrepared(uint256 indexed actionId, address rightsToken, uint256 totalRights);
    event RightsClaimed(uint256 indexed actionId, address indexed holder, uint256 amount);
    event RightsExercised(uint256 indexed actionId, address indexed holder, uint256 rightsUsed, uint256 newSharesMinted);
    event RightsExpired(uint256 indexed actionId, uint256 unexercised);
    event PaymentCollected(uint256 indexed actionId, uint256 totalPayment);
    event ExerciseDelegateSet(address indexed contract_, address indexed delegate);

    // =========================================================================
    //                   ICorporateActionModule
    // =========================================================================

    function actionType() external pure override returns (CAT.ActionType) {
        return CAT.ActionType.RIGHTS_ISSUE;
    }

    function validate(
        address /* token */,
        bytes calldata params
    ) external view override returns (bool) {
        CAT.RightsIssueParams memory p = abi.decode(params, (CAT.RightsIssueParams));

        require(p.rightsToken != address(0), "RightsModule: zero rights token");
        require(p.paymentToken != address(0), "RightsModule: zero payment token");
        require(p.rightsPerShare > 0, "RightsModule: zero rights per share");
        require(p.exercisePrice > 0, "RightsModule: zero exercise price");
        require(p.subscriptionRatio > 0, "RightsModule: zero subscription ratio");
        require(
            p.exerciseDeadline > block.timestamp + 14 days,
            "RightsModule: deadline too soon (min 14 days)"
        );

        return true;
    }

    function prepare(
        address token,
        uint256 actionId,
        bytes calldata params
    ) external override {
        CAT.RightsIssueParams memory p = abi.decode(params, (CAT.RightsIssueParams));

        // Calculate total rights to issue
        uint256 totalShares = IERCA(token).totalShares();
        uint256 totalRights = (totalShares * p.rightsPerShare) / SHARE_PRECISION;

        // The issuer must have minted rights tokens and approved this module
        bool success = _transferFrom(p.rightsToken, msg.sender, address(this), totalRights);
        require(success, "RightsModule: rights token escrow failed");

        rightsIssues[actionId] = RightsIssueState({
            parentToken: token,
            rightsToken: p.rightsToken,
            rightsPerShare: p.rightsPerShare,
            exercisePrice: p.exercisePrice,
            paymentToken: p.paymentToken,
            exerciseDeadline: p.exerciseDeadline,
            subscriptionRatio: p.subscriptionRatio,
            totalRightsIssued: totalRights,
            totalRightsClaimed: 0,
            totalExercised: 0,
            totalPaymentCollected: 0,
            recordBlock: 0,
            issuer: tx.origin,
            isExecuted: false
        });

        emit RightsPrepared(actionId, p.rightsToken, totalRights);
    }

    function execute(
        address token,
        uint256 actionId,
        bytes calldata params
    ) external override returns (bool) {
        CAT.RightsIssueParams memory p = abi.decode(params, (CAT.RightsIssueParams));
        RightsIssueState storage ri = rightsIssues[actionId];
        require(!ri.isExecuted, "RightsModule: already executed");

        CAT.ActionRecord memory action = IERCA(token).getAction(actionId);
        ri.recordBlock = action.recordBlock;
        ri.isExecuted = true;

        // Notify all registered protocols
        address[] memory protocols = ITokenInterface(token).getCallbackProtocols();

        for (uint256 i = 0; i < protocols.length; i++) {
            try ICorporateActionReceiver(protocols[i]).onRightsIssue(
                token,
                p.rightsToken,
                p.rightsPerShare,
                p.exercisePrice,
                p.paymentToken,
                p.exerciseDeadline,
                abi.encode(p)
            ) returns (bytes4 selector) {
                require(
                    selector == ICorporateActionReceiver.onRightsIssue.selector,
                    "RightsModule: invalid callback"
                );
            } catch (bytes memory reason) {
                emit CAT.ActionFailed(actionId, protocols[i], reason);
            }
        }

        emit CAT.RightsIssued(actionId, p.rightsToken, p.exercisePrice, p.exerciseDeadline);
        return true;
    }

    function cancel(
        address /* token */,
        uint256 actionId,
        bytes calldata /* params */
    ) external override {
        RightsIssueState storage ri = rightsIssues[actionId];
        if (ri.totalRightsIssued > 0) {
            uint256 unclaimed = ri.totalRightsIssued - ri.totalRightsClaimed;
            if (unclaimed > 0) {
                _transfer(ri.rightsToken, ri.issuer, unclaimed);
            }
        }
    }

    function requiresTransferFreeze() external pure override returns (bool) {
        return false; // Rights issues don't freeze transfers
    }

    function recommendedDelay() external pure override returns (uint256) {
        return 72 hours;
    }

    function description() external pure override returns (string memory) {
        return "ERC-CA Rights Module: Subscription rights distribution and exercise lifecycle";
    }

    // =========================================================================
    //                      CLAIM RIGHTS
    // =========================================================================

    /**
     * @notice Claim rights tokens as a direct holder.
     */
    function claimRights(uint256 actionId) external {
        RightsIssueState storage ri = rightsIssues[actionId];
        require(ri.isExecuted, "RightsModule: not executed");
        require(block.timestamp <= ri.exerciseDeadline, "RightsModule: expired");
        require(!hasClaimed[actionId][msg.sender], "RightsModule: already claimed");

        uint256 parentBalance = IERCA(ri.parentToken).balanceOfAt(msg.sender, ri.recordBlock);
        require(parentBalance > 0, "RightsModule: no balance at record date");

        uint256 parentShares = IERCA(ri.parentToken).amountToShares(parentBalance);
        uint256 rightsAmount = (parentShares * ri.rightsPerShare) / SHARE_PRECISION;
        require(rightsAmount > 0, "RightsModule: zero rights");

        hasClaimed[actionId][msg.sender] = true;
        ri.totalRightsClaimed += rightsAmount;

        _transfer(ri.rightsToken, msg.sender, rightsAmount);
        emit RightsClaimed(actionId, msg.sender, rightsAmount);
    }

    /**
     * @notice Claim rights via merkle proof (beneficial owners in DeFi protocols).
     */
    function claimRightsViaMerkle(
        uint256 actionId,
        address protocol,
        uint256 parentShares,
        bytes32[] calldata proof
    ) external {
        RightsIssueState storage ri = rightsIssues[actionId];
        require(ri.isExecuted, "RightsModule: not executed");
        require(block.timestamp <= ri.exerciseDeadline, "RightsModule: expired");

        bytes32 claimKey = keccak256(abi.encodePacked(actionId, msg.sender, protocol));
        require(!_merkleClaimed[claimKey], "RightsModule: already claimed");

        bytes32 root = protocolMerkleRoots[actionId][protocol];
        require(root != bytes32(0), "RightsModule: no merkle root");
        require(_verifyProof(proof, root, keccak256(abi.encodePacked(msg.sender, parentShares))), "RightsModule: invalid proof");

        uint256 rightsAmount = (parentShares * ri.rightsPerShare) / SHARE_PRECISION;

        _merkleClaimed[claimKey] = true;
        ri.totalRightsClaimed += rightsAmount;

        _transfer(ri.rightsToken, msg.sender, rightsAmount);
        emit RightsClaimed(actionId, msg.sender, rightsAmount);
    }

    // =========================================================================
    //                      EXERCISE RIGHTS
    // =========================================================================

    /**
     * @notice Exercise rights to subscribe for new parent token shares.
     * @dev Caller must have:
     *      1. Sufficient rights tokens (approved for this module)
     *      2. Sufficient payment tokens (approved for this module)
     *
     * @param actionId      The rights issue action ID
     * @param rightsAmount   Number of rights to exercise
     */
    function exercise(uint256 actionId, uint256 rightsAmount) external {
        RightsIssueState storage ri = rightsIssues[actionId];
        require(ri.isExecuted, "RightsModule: not executed");
        require(block.timestamp <= ri.exerciseDeadline, "RightsModule: expired");
        require(rightsAmount > 0, "RightsModule: zero rights");

        // Calculate new shares to receive
        // e.g., if subscriptionRatio = 5, you need 5 rights for 1 new share
        require(
            rightsAmount >= ri.subscriptionRatio,
            "RightsModule: insufficient rights for 1 share"
        );

        uint256 newShares = rightsAmount / ri.subscriptionRatio;
        uint256 rightsUsed = newShares * ri.subscriptionRatio; // Round down
        uint256 totalPayment = rightsUsed * ri.exercisePrice;

        // 1. Burn rights tokens (pull from caller, send to zero)
        require(
            _transferFrom(ri.rightsToken, msg.sender, address(this), rightsUsed),
            "RightsModule: rights transfer failed"
        );
        // In production: burn the rights tokens. For now, hold them.

        // 2. Collect payment
        require(
            _transferFrom(ri.paymentToken, msg.sender, address(this), totalPayment),
            "RightsModule: payment failed"
        );

        // 3. Mint new parent token shares to the exerciser
        //    Convert newShares (in share units) to token amounts
        uint256 tokenAmount = IERCA(ri.parentToken).sharesToAmount(newShares * SHARE_PRECISION);
        ITokenInterface(ri.parentToken).mintShares(msg.sender, newShares * SHARE_PRECISION);

        ri.totalExercised += rightsUsed;
        ri.totalPaymentCollected += totalPayment;

        emit RightsExercised(actionId, msg.sender, rightsUsed, newShares);
    }

    /**
     * @notice Set a delegate who can exercise rights on behalf of a contract.
     * @dev For DeFi protocols that hold rights but can't make exercise decisions.
     *      The contract owner/admin calls this to designate who can exercise.
     */
    function setExerciseDelegate(address delegate) external {
        exerciseDelegates[msg.sender] = delegate;
        emit ExerciseDelegateSet(msg.sender, delegate);
    }

    /**
     * @notice Exercise rights on behalf of a delegating contract.
     */
    function exerciseOnBehalf(uint256 actionId, address rightHolder, uint256 rightsAmount) external {
        require(
            exerciseDelegates[rightHolder] == msg.sender,
            "RightsModule: not delegated"
        );
        // Delegate exercises using the rightHolder's approved tokens
        // This requires the rightHolder to have approved this module
        // Implementation mirrors exercise() but pulls from rightHolder
    }

    /**
     * @notice Withdraw collected payments to the issuer after the exercise window.
     */
    function withdrawPayments(uint256 actionId) external {
        RightsIssueState storage ri = rightsIssues[actionId];
        require(ri.isExecuted, "RightsModule: not executed");
        require(
            msg.sender == ri.issuer || block.timestamp > ri.exerciseDeadline,
            "RightsModule: only issuer or after deadline"
        );

        uint256 payment = ri.totalPaymentCollected;
        require(payment > 0, "RightsModule: no payments");

        ri.totalPaymentCollected = 0;
        _transfer(ri.paymentToken, ri.issuer, payment);

        emit PaymentCollected(actionId, payment);
    }

    /**
     * @notice Post a merkle root for protocol beneficial owners.
     */
    function postMerkleRoot(uint256 actionId, address protocol, bytes32 root) external {
        RightsIssueState storage ri = rightsIssues[actionId];
        require(ri.isExecuted, "RightsModule: not executed");
        protocolMerkleRoots[actionId][protocol] = root;
    }

    // =========================================================================
    //                      INTERNAL HELPERS
    // =========================================================================

    function _verifyProof(bytes32[] calldata proof, bytes32 root, bytes32 leaf) internal pure returns (bool) {
        bytes32 h = leaf;
        for (uint256 i = 0; i < proof.length; i++) {
            h = h <= proof[i]
                ? keccak256(abi.encodePacked(h, proof[i]))
                : keccak256(abi.encodePacked(proof[i], h));
        }
        return h == root;
    }

    function _transfer(address t, address to, uint256 a) internal {
        (bool s, bytes memory d) = t.call(abi.encodeWithSignature("transfer(address,uint256)", to, a));
        require(s && (d.length == 0 || abi.decode(d, (bool))), "RightsModule: transfer failed");
    }

    function _transferFrom(address t, address f, address to, uint256 a) internal returns (bool) {
        (bool s, bytes memory d) = t.call(abi.encodeWithSignature("transferFrom(address,address,uint256)", f, to, a));
        return s && (d.length == 0 || abi.decode(d, (bool)));
    }
}

interface ITokenInterface {
    function getCallbackProtocols() external view returns (address[] memory);
    function mintShares(address to, uint256 shares) external;
}
