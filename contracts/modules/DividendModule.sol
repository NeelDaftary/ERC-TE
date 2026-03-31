// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {CorporateActionTypes as CAT} from "../interfaces/CorporateActionTypes.sol";
import {ICorporateActionModule} from "../interfaces/ICorporateActionModule.sol";
import {ICorporateActionReceiver} from "../interfaces/ICorporateActionReceiver.sol";
import {IBeneficialOwnershipResolver} from "../interfaces/IBeneficialOwnershipResolver.sol";
import {IERCA} from "../interfaces/IERCA.sol";

/**
 * @title DividendModule
 * @notice Handles cash dividend declaration, snapshot, and distribution for ERC-CA tokens.
 *
 * THE HARDEST PROBLEM IN TOKENIZED EQUITIES:
 *   When tokens sit in AMM pools, lending protocols, and vaults, the "holder of record"
 *   is the contract — not the user. This module solves this via two distribution paths:
 *
 *   PATH A: Direct holders (EOAs, unregistered contracts)
 *     → Standard snapshot-and-claim: balance at record block determines entitlement.
 *     → Pull-based: holders call claim() after execution.
 *
 *   PATH B: Registered DeFi protocols
 *     → Protocol receives onCashDividend() callback.
 *     → Option 1: Protocol claims bulk dividend and distributes to its users internally.
 *     → Option 2: Beneficial Ownership Resolver generates a merkle tree of end-users,
 *       who claim directly from this module using merkle proofs.
 *
 *   The MANUFACTURED DIVIDEND problem (lending protocols):
 *     In TradFi, when you lend shares, the borrower owes you a "manufactured dividend"
 *     equivalent. On-chain: if Alice deposits tokens as collateral in Aave, and a dividend
 *     is declared, the dividend belongs to Alice (the depositor), NOT the protocol.
 *     The lending adapter must route the dividend claim to the original depositor.
 *
 * EXECUTION FLOW:
 *   1. Issuer announces dividend with (distributionToken, amountPerShare, totalAmount, claimDeadline)
 *   2. During PREPARE: module pulls totalAmount of distributionToken from issuer into escrow
 *   3. After timelock, execution: snapshot taken, protocols notified
 *   4. Holders and resolved beneficial owners claim via pull-based mechanism
 *   5. After claimDeadline, unclaimed dividends return to issuer
 *
 * SAFETY:
 *   - Transfers are NOT frozen during dividends (unlike splits)
 *   - Snapshot at record block prevents double-claiming via transfers
 *   - Merkle proofs prevent beneficial ownership fraud
 *   - Claim deadline prevents indefinite fund lockup
 */
contract DividendModule is ICorporateActionModule {

    // =========================================================================
    //                          CONSTANTS
    // =========================================================================

    uint256 public constant AMOUNT_PRECISION = 1e18;

    // =========================================================================
    //                            STATE
    // =========================================================================

    /// @dev ActionId → dividend distribution state
    mapping(uint256 => DividendDistribution) public distributions;

    struct DividendDistribution {
        address token;              // ERC-CA token
        address distributionToken;  // Payout token (e.g., USDC)
        uint256 amountPerShare;     // Per 1e18 internal shares
        uint256 totalAmount;        // Total in escrow
        uint256 totalClaimed;       // Amount claimed so far
        uint256 recordBlock;        // Snapshot block
        uint256 claimDeadline;      // Expiry for claims
        address issuer;             // Who funded it (for refund)
        bool isExecuted;            // Whether execution completed
        bool isRefunded;            // Whether unclaimed was refunded
    }

    /// @dev ActionId → claimant → whether they've claimed
    mapping(uint256 => mapping(address => bool)) public hasClaimed;

    /// @dev ActionId → protocol → merkle root for beneficial owners
    mapping(uint256 => mapping(address => bytes32)) public protocolMerkleRoots;

    /// @dev ActionId → protocol → total shares covered by merkle root
    mapping(uint256 => mapping(address => uint256)) public protocolMerkleShares;

    // =========================================================================
    //                           EVENTS
    // =========================================================================

    event DividendPrepared(uint256 indexed actionId, address distributionToken, uint256 totalAmount);
    event DividendClaimed(uint256 indexed actionId, address indexed claimant, uint256 amount);
    event DividendClaimedViaMerkle(uint256 indexed actionId, address indexed claimant, address indexed protocol, uint256 amount);
    event MerkleRootPosted(uint256 indexed actionId, address indexed protocol, bytes32 merkleRoot, uint256 totalShares);
    event UnclaimedRefunded(uint256 indexed actionId, address indexed issuer, uint256 amount);

    // =========================================================================
    //                   ICorporateActionModule
    // =========================================================================

    function actionType() external pure override returns (CAT.ActionType) {
        return CAT.ActionType.CASH_DIVIDEND;
    }

    function validate(
        address token,
        bytes calldata params
    ) external view override returns (bool) {
        CAT.CashDividendParams memory p = abi.decode(params, (CAT.CashDividendParams));

        require(p.distributionToken != address(0), "DividendModule: zero distribution token");
        require(p.amountPerShare > 0, "DividendModule: zero amount per share");
        require(p.totalAmount > 0, "DividendModule: zero total amount");
        require(p.claimDeadline > block.timestamp + 7 days, "DividendModule: deadline too soon");

        // Verify total amount is sufficient for all shares
        uint256 totalShares = IERCA(token).totalShares();
        uint256 requiredAmount = (totalShares * p.amountPerShare) / AMOUNT_PRECISION;
        require(p.totalAmount >= requiredAmount, "DividendModule: insufficient total for all shares");

        return true;
    }

    function prepare(
        address token,
        uint256 actionId,
        bytes calldata params
    ) external override {
        CAT.CashDividendParams memory p = abi.decode(params, (CAT.CashDividendParams));

        // Pull distribution tokens from the issuer into this contract (escrow)
        // The issuer must have approved this contract for totalAmount
        bool success = _transferFrom(
            p.distributionToken,
            msg.sender, // Issuer calling via token contract
            address(this),
            p.totalAmount
        );
        require(success, "DividendModule: failed to escrow distribution tokens");

        distributions[actionId] = DividendDistribution({
            token: token,
            distributionToken: p.distributionToken,
            amountPerShare: p.amountPerShare,
            totalAmount: p.totalAmount,
            totalClaimed: 0,
            recordBlock: 0, // Set during execute
            claimDeadline: p.claimDeadline,
            issuer: tx.origin, // The actual human issuer
            isExecuted: false,
            isRefunded: false
        });

        emit DividendPrepared(actionId, p.distributionToken, p.totalAmount);
    }

    function execute(
        address token,
        uint256 actionId,
        bytes calldata params
    ) external override returns (bool) {
        CAT.CashDividendParams memory p = abi.decode(params, (CAT.CashDividendParams));
        DividendDistribution storage dist = distributions[actionId];

        require(!dist.isExecuted, "DividendModule: already executed");

        // 1. Set the record block (current block = snapshot point)
        CAT.ActionRecord memory action = IERCA(token).getAction(actionId);
        dist.recordBlock = action.recordBlock;
        dist.isExecuted = true;

        // 2. Notify all registered protocols
        address[] memory protocols = ERCATokenInterface(token).getCallbackProtocols();
        bytes memory callbackData = abi.encode(p);

        for (uint256 i = 0; i < protocols.length; i++) {
            try ICorporateActionReceiver(protocols[i]).onCashDividend(
                token,
                p.distributionToken,
                p.amountPerShare,
                dist.recordBlock,
                p.claimDeadline,
                callbackData
            ) returns (bytes4 selector) {
                require(
                    selector == ICorporateActionReceiver.onCashDividend.selector,
                    "DividendModule: invalid callback return"
                );
            } catch (bytes memory reason) {
                emit CAT.ActionFailed(actionId, protocols[i], reason);
            }
        }

        // 3. If there's a beneficial ownership resolver, generate merkle roots
        //    for each protocol that holds tokens
        address resolver = IERCA(token).beneficialOwnershipResolver();
        if (resolver != address(0)) {
            _generateMerkleRoots(actionId, token, resolver, protocols, dist.recordBlock);
        }

        emit CAT.DividendDeclared(actionId, p.distributionToken, p.amountPerShare, dist.recordBlock);

        return true;
    }

    function cancel(
        address /* token */,
        uint256 actionId,
        bytes calldata /* params */
    ) external override {
        DividendDistribution storage dist = distributions[actionId];

        // Return escrowed funds to issuer
        if (dist.totalAmount > 0 && !dist.isRefunded) {
            _transfer(dist.distributionToken, dist.issuer, dist.totalAmount);
            dist.isRefunded = true;
        }
    }

    function requiresTransferFreeze() external pure override returns (bool) {
        return false; // Dividends do NOT freeze transfers
    }

    function recommendedDelay() external pure override returns (uint256) {
        return 24 hours;
    }

    function description() external pure override returns (string memory) {
        return "ERC-CA Dividend Module: Snapshot-based cash dividend distribution with beneficial ownership resolution";
    }

    // =========================================================================
    //                     CLAIM FUNCTIONS (public)
    // =========================================================================

    /**
     * @notice Claim dividend as a direct holder (EOA or unregistered contract).
     * @dev Uses balanceOfAt() to determine entitlement at the record block.
     *
     * @param actionId  The dividend action ID
     */
    function claim(uint256 actionId) external {
        DividendDistribution storage dist = distributions[actionId];
        require(dist.isExecuted, "DividendModule: not executed");
        require(block.timestamp <= dist.claimDeadline, "DividendModule: claim deadline passed");
        require(!hasClaimed[actionId][msg.sender], "DividendModule: already claimed");

        // Get balance at record block
        uint256 balanceAtRecord = IERCA(dist.token).balanceOfAt(msg.sender, dist.recordBlock);
        require(balanceAtRecord > 0, "DividendModule: no balance at record date");

        // Ensure this isn't a registered protocol (they use claimForProtocol or merkle)
        require(
            !IERCA(dist.token).isRegisteredProtocol(msg.sender),
            "DividendModule: protocol must use claimForProtocol()"
        );

        // Calculate dividend amount
        uint256 shares = IERCA(dist.token).amountToShares(balanceAtRecord);
        uint256 dividendAmount = (shares * dist.amountPerShare) / AMOUNT_PRECISION;

        require(dividendAmount > 0, "DividendModule: zero dividend");
        require(dist.totalClaimed + dividendAmount <= dist.totalAmount, "DividendModule: escrow exhausted");

        hasClaimed[actionId][msg.sender] = true;
        dist.totalClaimed += dividendAmount;

        _transfer(dist.distributionToken, msg.sender, dividendAmount);

        emit DividendClaimed(actionId, msg.sender, dividendAmount);
    }

    /**
     * @notice Claim dividend for a registered protocol (bulk claim).
     * @dev The protocol itself calls this to claim the total dividend for all
     *      tokens it held at the record block. Protocol is then responsible
     *      for internal distribution to its users.
     *
     * @param actionId  The dividend action ID
     * @param protocol  The registered protocol address
     */
    function claimForProtocol(uint256 actionId, address protocol) external {
        DividendDistribution storage dist = distributions[actionId];
        require(dist.isExecuted, "DividendModule: not executed");
        require(block.timestamp <= dist.claimDeadline, "DividendModule: deadline passed");
        require(!hasClaimed[actionId][protocol], "DividendModule: already claimed");
        require(
            IERCA(dist.token).isRegisteredProtocol(protocol),
            "DividendModule: not a registered protocol"
        );

        // Only the protocol itself or the issuer can trigger this
        require(
            msg.sender == protocol || _isIssuer(dist.token, msg.sender),
            "DividendModule: unauthorized"
        );

        // Get protocol's balance at record block
        uint256 balanceAtRecord = IERCA(dist.token).balanceOfAt(protocol, dist.recordBlock);
        require(balanceAtRecord > 0, "DividendModule: no balance at record date");

        uint256 shares = IERCA(dist.token).amountToShares(balanceAtRecord);
        uint256 dividendAmount = (shares * dist.amountPerShare) / AMOUNT_PRECISION;

        require(dist.totalClaimed + dividendAmount <= dist.totalAmount, "DividendModule: escrow exhausted");

        hasClaimed[actionId][protocol] = true;
        dist.totalClaimed += dividendAmount;

        // Send to the protocol — it handles internal distribution
        _transfer(dist.distributionToken, protocol, dividendAmount);

        emit DividendClaimed(actionId, protocol, dividendAmount);
    }

    /**
     * @notice Claim dividend as a beneficial owner via merkle proof.
     * @dev For users whose tokens were in a DeFi protocol at the record block.
     *      The beneficial ownership resolver generated a merkle tree of (address, shares)
     *      and the root was posted during execution.
     *
     * @param actionId  The dividend action ID
     * @param protocol  The protocol that held tokens on behalf of the claimant
     * @param shares    The claimant's share entitlement (from the merkle tree)
     * @param proof     Merkle proof
     */
    function claimViaMerkle(
        uint256 actionId,
        address protocol,
        uint256 shares,
        bytes32[] calldata proof
    ) external {
        DividendDistribution storage dist = distributions[actionId];
        require(dist.isExecuted, "DividendModule: not executed");
        require(block.timestamp <= dist.claimDeadline, "DividendModule: deadline passed");

        // Create a composite key: user can claim from multiple protocols
        bytes32 claimKey = keccak256(abi.encodePacked(actionId, msg.sender, protocol));
        require(!_merkleClaimed[claimKey], "DividendModule: already claimed from this protocol");

        // Verify merkle proof
        bytes32 merkleRoot = protocolMerkleRoots[actionId][protocol];
        require(merkleRoot != bytes32(0), "DividendModule: no merkle root for protocol");

        bytes32 leaf = keccak256(abi.encodePacked(msg.sender, shares));
        require(_verifyProof(proof, merkleRoot, leaf), "DividendModule: invalid merkle proof");

        // Calculate dividend
        uint256 dividendAmount = (shares * dist.amountPerShare) / AMOUNT_PRECISION;
        require(dividendAmount > 0, "DividendModule: zero dividend");
        require(dist.totalClaimed + dividendAmount <= dist.totalAmount, "DividendModule: escrow exhausted");

        _merkleClaimed[claimKey] = true;
        dist.totalClaimed += dividendAmount;

        _transfer(dist.distributionToken, msg.sender, dividendAmount);

        emit DividendClaimedViaMerkle(actionId, msg.sender, protocol, dividendAmount);
    }

    /// @dev Composite claim tracking for merkle claims
    mapping(bytes32 => bool) private _merkleClaimed;

    /**
     * @notice Refund unclaimed dividends to issuer after deadline.
     * @param actionId The dividend action ID
     */
    function refundUnclaimed(uint256 actionId) external {
        DividendDistribution storage dist = distributions[actionId];
        require(dist.isExecuted, "DividendModule: not executed");
        require(block.timestamp > dist.claimDeadline, "DividendModule: deadline not passed");
        require(!dist.isRefunded, "DividendModule: already refunded");

        uint256 unclaimed = dist.totalAmount - dist.totalClaimed;
        require(unclaimed > 0, "DividendModule: nothing to refund");

        dist.isRefunded = true;

        _transfer(dist.distributionToken, dist.issuer, unclaimed);

        emit UnclaimedRefunded(actionId, dist.issuer, unclaimed);
    }

    // =========================================================================
    //                      VIEW FUNCTIONS
    // =========================================================================

    /**
     * @notice Calculate the dividend amount a direct holder can claim.
     */
    function calculateDividend(uint256 actionId, address holder) external view returns (uint256) {
        DividendDistribution storage dist = distributions[actionId];
        if (!dist.isExecuted || hasClaimed[actionId][holder]) return 0;

        uint256 balanceAtRecord = IERCA(dist.token).balanceOfAt(holder, dist.recordBlock);
        if (balanceAtRecord == 0) return 0;

        uint256 shares = IERCA(dist.token).amountToShares(balanceAtRecord);
        return (shares * dist.amountPerShare) / AMOUNT_PRECISION;
    }

    /**
     * @notice Post a merkle root for beneficial owners of a specific protocol.
     * @dev Can be called by the issuer or the beneficial ownership resolver.
     *      In production, this would typically be called by an off-chain service
     *      that computes the merkle tree and posts the root on-chain.
     */
    function postMerkleRoot(
        uint256 actionId,
        address protocol,
        bytes32 merkleRoot,
        uint256 totalShares
    ) external {
        DividendDistribution storage dist = distributions[actionId];
        require(dist.isExecuted, "DividendModule: not executed");
        require(
            _isIssuer(dist.token, msg.sender) ||
            msg.sender == IERCA(dist.token).beneficialOwnershipResolver(),
            "DividendModule: unauthorized"
        );

        protocolMerkleRoots[actionId][protocol] = merkleRoot;
        protocolMerkleShares[actionId][protocol] = totalShares;

        emit MerkleRootPosted(actionId, protocol, merkleRoot, totalShares);
    }

    // =========================================================================
    //                      INTERNAL HELPERS
    // =========================================================================

    function _generateMerkleRoots(
        uint256 actionId,
        address token,
        address resolver,
        address[] memory protocols,
        uint256 recordBlock
    ) internal {
        for (uint256 i = 0; i < protocols.length; i++) {
            // Check if protocol holds any tokens
            uint256 protocolBalance = IERCA(token).balanceOfAt(protocols[i], recordBlock);
            if (protocolBalance == 0) continue;

            // Try to compute merkle root via resolver
            try IBeneficialOwnershipResolver(resolver).computeMerkleRoot(
                token, protocols[i], recordBlock
            ) returns (bytes32 root, uint256 totalShares) {
                if (root != bytes32(0)) {
                    protocolMerkleRoots[actionId][protocols[i]] = root;
                    protocolMerkleShares[actionId][protocols[i]] = totalShares;
                    emit MerkleRootPosted(actionId, protocols[i], root, totalShares);
                }
            } catch {
                // Resolver couldn't compute — protocol must distribute internally
            }
        }
    }

    function _verifyProof(
        bytes32[] calldata proof,
        bytes32 root,
        bytes32 leaf
    ) internal pure returns (bool) {
        bytes32 computedHash = leaf;
        for (uint256 i = 0; i < proof.length; i++) {
            if (computedHash <= proof[i]) {
                computedHash = keccak256(abi.encodePacked(computedHash, proof[i]));
            } else {
                computedHash = keccak256(abi.encodePacked(proof[i], computedHash));
            }
        }
        return computedHash == root;
    }

    function _isIssuer(address token, address account) internal view returns (bool) {
        try ERCATokenInterface(token).hasRole(
            keccak256("ISSUER_ROLE"),
            account
        ) returns (bool result) {
            return result;
        } catch {
            return false;
        }
    }

    function _transfer(address erc20, address to, uint256 amount) internal {
        (bool success, bytes memory data) = erc20.call(
            abi.encodeWithSignature("transfer(address,uint256)", to, amount)
        );
        require(success && (data.length == 0 || abi.decode(data, (bool))), "DividendModule: transfer failed");
    }

    function _transferFrom(address erc20, address from, address to, uint256 amount) internal returns (bool) {
        (bool success, bytes memory data) = erc20.call(
            abi.encodeWithSignature("transferFrom(address,address,uint256)", from, to, amount)
        );
        return success && (data.length == 0 || abi.decode(data, (bool)));
    }
}

interface ERCATokenInterface {
    function getCallbackProtocols() external view returns (address[] memory);
    function hasRole(bytes32 role, address account) external view returns (bool);
}
