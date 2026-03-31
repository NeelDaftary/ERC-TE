// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {CorporateActionTypes as CAT} from "../interfaces/CorporateActionTypes.sol";
import {ICorporateActionModule} from "../interfaces/ICorporateActionModule.sol";
import {ICorporateActionReceiver} from "../interfaces/ICorporateActionReceiver.sol";
import {IBeneficialOwnershipResolver} from "../interfaces/IBeneficialOwnershipResolver.sol";
import {IERCA} from "../interfaces/IERCA.sol";

/**
 * @title SpinoffModule
 * @notice Handles corporate spin-offs: creating a new child token and distributing
 *         it to all holders of the parent ERC-CA token.
 *
 * REAL-WORLD EXAMPLE:
 *   eBay spun off PayPal in 2015. Every eBay shareholder received 1 PayPal share
 *   per eBay share. eBay's price dropped by ~30% (PayPal's value). PayPal started
 *   trading independently.
 *
 * ON-CHAIN CHALLENGES:
 *
 *   1. CHILD TOKEN DEPLOYMENT:
 *      The child token can be deployed as a new ERC-CA token (full corporate
 *      actions support) OR as a standard ERC-20 (simpler). The issuer provides
 *      the child token address — this module doesn't deploy it, because the
 *      child's configuration (compliance, governance) is issuer-specific.
 *
 *   2. DISTRIBUTION:
 *      - Direct holders: claim child tokens based on parent balance at record block
 *      - Protocols: receive bulk child tokens, must distribute to beneficial owners
 *      - Beneficial ownership resolver generates merkle trees for LP claims
 *      - This is the SAME pattern as DividendModule, but distributing a token
 *        instead of cash
 *
 *   3. PARENT VALUE REDUCTION:
 *      The parent token's market value drops by the spinoff's value.
 *      - Oracle must be adjusted (handled by OracleWrapper)
 *      - Lending collateral values change → health factors affected
 *      - AMM pools reflect the new price via market arb
 *
 *   4. AMM POOLS:
 *      The pool holds parent tokens. It receives child tokens.
 *      The pool can't hold both — child tokens go to LPs via resolver.
 *      Parent token pools see a price drop from market arbitrage.
 *
 * EXECUTION FLOW:
 *   1. Issuer deploys child token separately
 *   2. Issuer announces spinoff with (childToken, ratio, parentValueReduction)
 *   3. PREPARE: Issuer deposits child tokens into this module (escrow)
 *   4. EXECUTE: snapshot taken, protocols notified, claims opened
 *   5. Holders and beneficial owners claim child tokens
 *   6. After deadline, unclaimed child tokens return to issuer
 */
contract SpinoffModule is ICorporateActionModule {

    // =========================================================================
    //                          CONSTANTS
    // =========================================================================

    uint256 public constant SHARE_PRECISION = 1e18;
    uint256 public constant BPS_BASE = 10000;

    // =========================================================================
    //                            STATE
    // =========================================================================

    struct SpinoffDistribution {
        address parentToken;
        address childToken;
        uint256 ratioNumerator;     // Child tokens per parent share
        uint256 ratioDenominator;
        uint256 parentValueReductionBps; // e.g., 2000 = 20%
        uint256 totalChildTokens;   // Total in escrow
        uint256 totalClaimed;
        uint256 recordBlock;
        uint256 claimDeadline;
        address issuer;
        bool isExecuted;
        bool isRefunded;
    }

    mapping(uint256 => SpinoffDistribution) public spinoffs;
    mapping(uint256 => mapping(address => bool)) public hasClaimed;

    /// @dev Merkle roots for beneficial owners (same pattern as DividendModule)
    mapping(uint256 => mapping(address => bytes32)) public protocolMerkleRoots;
    mapping(bytes32 => bool) private _merkleClaimed;

    // =========================================================================
    //                           EVENTS
    // =========================================================================

    event SpinoffPrepared(uint256 indexed actionId, address childToken, uint256 totalChildTokens);
    event ChildTokensClaimed(uint256 indexed actionId, address indexed claimant, uint256 amount);
    event ChildTokensClaimedViaMerkle(uint256 indexed actionId, address indexed claimant, address indexed protocol, uint256 amount);
    event UnclaimedChildTokensRefunded(uint256 indexed actionId, uint256 amount);

    // =========================================================================
    //                   ICorporateActionModule
    // =========================================================================

    function actionType() external pure override returns (CAT.ActionType) {
        return CAT.ActionType.SPINOFF;
    }

    function validate(
        address token,
        bytes calldata params
    ) external view override returns (bool) {
        CAT.SpinoffParams memory p = abi.decode(params, (CAT.SpinoffParams));

        require(p.childToken != address(0), "SpinoffModule: zero child token");
        require(p.childToken != token, "SpinoffModule: child cannot be parent");
        require(p.ratioNumerator > 0, "SpinoffModule: zero ratio numerator");
        require(p.ratioDenominator > 0, "SpinoffModule: zero ratio denominator");
        require(
            p.parentValueReduction <= 5000,
            "SpinoffModule: value reduction > 50% (use merger instead)"
        );

        return true;
    }

    function prepare(
        address token,
        uint256 actionId,
        bytes calldata params
    ) external override {
        CAT.SpinoffParams memory p = abi.decode(params, (CAT.SpinoffParams));

        // Calculate total child tokens needed
        uint256 totalParentShares = IERCA(token).totalShares();
        uint256 totalChildNeeded = (totalParentShares * p.ratioNumerator) / p.ratioDenominator;

        // Pull child tokens from issuer into escrow
        bool success = _transferFrom(p.childToken, msg.sender, address(this), totalChildNeeded);
        require(success, "SpinoffModule: child token escrow failed");

        // Default claim deadline: 90 days from now
        uint256 claimDeadline = block.timestamp + 90 days;

        spinoffs[actionId] = SpinoffDistribution({
            parentToken: token,
            childToken: p.childToken,
            ratioNumerator: p.ratioNumerator,
            ratioDenominator: p.ratioDenominator,
            parentValueReductionBps: p.parentValueReduction,
            totalChildTokens: totalChildNeeded,
            totalClaimed: 0,
            recordBlock: 0,
            claimDeadline: claimDeadline,
            issuer: tx.origin,
            isExecuted: false,
            isRefunded: false
        });

        emit SpinoffPrepared(actionId, p.childToken, totalChildNeeded);
    }

    function execute(
        address token,
        uint256 actionId,
        bytes calldata params
    ) external override returns (bool) {
        CAT.SpinoffParams memory p = abi.decode(params, (CAT.SpinoffParams));
        SpinoffDistribution storage dist = spinoffs[actionId];
        require(!dist.isExecuted, "SpinoffModule: already executed");

        CAT.ActionRecord memory action = IERCA(token).getAction(actionId);
        dist.recordBlock = action.recordBlock;
        dist.isExecuted = true;

        // 1. Notify all registered protocols
        address[] memory protocols = ITokenMutations(token).getCallbackProtocols();

        for (uint256 i = 0; i < protocols.length; i++) {
            try ICorporateActionReceiver(protocols[i]).onSpinoff(
                token,
                p.childToken,
                p.ratioNumerator,
                p.ratioDenominator,
                dist.recordBlock,
                abi.encode(p)
            ) returns (bytes4 selector) {
                require(
                    selector == ICorporateActionReceiver.onSpinoff.selector,
                    "SpinoffModule: invalid callback return"
                );
            } catch (bytes memory reason) {
                emit CAT.ActionFailed(actionId, protocols[i], reason);
            }
        }

        // 2. Generate merkle roots for beneficial owners
        address resolver = IERCA(token).beneficialOwnershipResolver();
        if (resolver != address(0)) {
            for (uint256 i = 0; i < protocols.length; i++) {
                uint256 protocolBalance = IERCA(token).balanceOfAt(protocols[i], dist.recordBlock);
                if (protocolBalance == 0) continue;

                try IBeneficialOwnershipResolver(resolver).computeMerkleRoot(
                    token, protocols[i], dist.recordBlock
                ) returns (bytes32 root, uint256 /* totalShares */) {
                    if (root != bytes32(0)) {
                        protocolMerkleRoots[actionId][protocols[i]] = root;
                    }
                } catch {}
            }
        }

        emit CAT.SpinoffExecuted(actionId, p.childToken, p.ratioNumerator, p.ratioDenominator);
        return true;
    }

    function cancel(
        address /* token */,
        uint256 actionId,
        bytes calldata /* params */
    ) external override {
        SpinoffDistribution storage dist = spinoffs[actionId];
        if (dist.totalChildTokens > 0 && !dist.isRefunded) {
            _transfer(dist.childToken, dist.issuer, dist.totalChildTokens);
            dist.isRefunded = true;
        }
    }

    function requiresTransferFreeze() external pure override returns (bool) {
        return true; // Freeze during snapshot to prevent double-claiming
    }

    function recommendedDelay() external pure override returns (uint256) {
        return 72 hours;
    }

    function description() external pure override returns (string memory) {
        return "ERC-CA Spinoff Module: Child token creation and distribution to all holders";
    }

    // =========================================================================
    //                     CLAIM FUNCTIONS
    // =========================================================================

    /**
     * @notice Claim child tokens as a direct holder.
     */
    function claim(uint256 actionId) external {
        SpinoffDistribution storage dist = spinoffs[actionId];
        require(dist.isExecuted, "SpinoffModule: not executed");
        require(block.timestamp <= dist.claimDeadline, "SpinoffModule: deadline passed");
        require(!hasClaimed[actionId][msg.sender], "SpinoffModule: already claimed");
        require(
            !IERCA(dist.parentToken).isRegisteredProtocol(msg.sender),
            "SpinoffModule: protocols use claimForProtocol()"
        );

        uint256 parentBalance = IERCA(dist.parentToken).balanceOfAt(msg.sender, dist.recordBlock);
        require(parentBalance > 0, "SpinoffModule: no balance at record date");

        uint256 parentShares = IERCA(dist.parentToken).amountToShares(parentBalance);
        uint256 childAmount = (parentShares * dist.ratioNumerator) / dist.ratioDenominator;

        require(childAmount > 0, "SpinoffModule: zero child tokens");
        require(dist.totalClaimed + childAmount <= dist.totalChildTokens, "SpinoffModule: escrow exhausted");

        hasClaimed[actionId][msg.sender] = true;
        dist.totalClaimed += childAmount;

        _transfer(dist.childToken, msg.sender, childAmount);
        emit ChildTokensClaimed(actionId, msg.sender, childAmount);
    }

    /**
     * @notice Claim child tokens via merkle proof (beneficial owners).
     */
    function claimViaMerkle(
        uint256 actionId,
        address protocol,
        uint256 parentShares,
        bytes32[] calldata proof
    ) external {
        SpinoffDistribution storage dist = spinoffs[actionId];
        require(dist.isExecuted, "SpinoffModule: not executed");
        require(block.timestamp <= dist.claimDeadline, "SpinoffModule: deadline passed");

        bytes32 claimKey = keccak256(abi.encodePacked(actionId, msg.sender, protocol));
        require(!_merkleClaimed[claimKey], "SpinoffModule: already claimed");

        bytes32 merkleRoot = protocolMerkleRoots[actionId][protocol];
        require(merkleRoot != bytes32(0), "SpinoffModule: no merkle root");

        bytes32 leaf = keccak256(abi.encodePacked(msg.sender, parentShares));
        require(_verifyProof(proof, merkleRoot, leaf), "SpinoffModule: invalid proof");

        uint256 childAmount = (parentShares * dist.ratioNumerator) / dist.ratioDenominator;
        require(dist.totalClaimed + childAmount <= dist.totalChildTokens, "SpinoffModule: escrow exhausted");

        _merkleClaimed[claimKey] = true;
        dist.totalClaimed += childAmount;

        _transfer(dist.childToken, msg.sender, childAmount);
        emit ChildTokensClaimedViaMerkle(actionId, msg.sender, protocol, childAmount);
    }

    /**
     * @notice Refund unclaimed child tokens after deadline.
     */
    function refundUnclaimed(uint256 actionId) external {
        SpinoffDistribution storage dist = spinoffs[actionId];
        require(dist.isExecuted && block.timestamp > dist.claimDeadline, "SpinoffModule: not refundable");
        require(!dist.isRefunded, "SpinoffModule: already refunded");

        uint256 unclaimed = dist.totalChildTokens - dist.totalClaimed;
        require(unclaimed > 0, "SpinoffModule: nothing to refund");

        dist.isRefunded = true;
        _transfer(dist.childToken, dist.issuer, unclaimed);
        emit UnclaimedChildTokensRefunded(actionId, unclaimed);
    }

    /**
     * @notice Post a merkle root for a protocol's beneficial owners.
     */
    function postMerkleRoot(uint256 actionId, address protocol, bytes32 root) external {
        SpinoffDistribution storage dist = spinoffs[actionId];
        require(dist.isExecuted, "SpinoffModule: not executed");
        require(
            msg.sender == IERCA(dist.parentToken).beneficialOwnershipResolver() ||
            _isIssuer(dist.parentToken, msg.sender),
            "SpinoffModule: unauthorized"
        );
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

    function _isIssuer(address token, address account) internal view returns (bool) {
        try ITokenMutations(token).hasRole(keccak256("ISSUER_ROLE"), account) returns (bool r) { return r; }
        catch { return false; }
    }

    function _transfer(address erc20, address to, uint256 amount) internal {
        (bool s, bytes memory d) = erc20.call(abi.encodeWithSignature("transfer(address,uint256)", to, amount));
        require(s && (d.length == 0 || abi.decode(d, (bool))), "SpinoffModule: transfer failed");
    }

    function _transferFrom(address erc20, address from, address to, uint256 amount) internal returns (bool) {
        (bool s, bytes memory d) = erc20.call(abi.encodeWithSignature("transferFrom(address,address,uint256)", from, to, amount));
        return s && (d.length == 0 || abi.decode(d, (bool)));
    }
}

interface ITokenMutations {
    function getCallbackProtocols() external view returns (address[] memory);
    function hasRole(bytes32 role, address account) external view returns (bool);
}
