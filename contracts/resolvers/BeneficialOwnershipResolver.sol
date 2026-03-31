// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IBeneficialOwnershipResolver, IProtocolAdapter} from "../interfaces/IBeneficialOwnershipResolver.sol";

/**
 * @title BeneficialOwnershipResolver
 * @notice Resolves beneficial ownership of ERC-CA tokens held in DeFi protocols.
 *
 * This is arguably the most novel component of the ERC-CA standard.
 * In TradFi, the DTCC/Cede & Co system tracks beneficial ownership through
 * the chain: issuer → transfer agent → DTC → broker → customer.
 * On-chain, we need the equivalent: token → pool/vault/lending → LP/depositor.
 *
 * ARCHITECTURE:
 *   The resolver is a registry of protocol-specific adapters. Each adapter
 *   knows how to extract beneficial ownership from a specific protocol type:
 *
 *   - UniswapV4Adapter: reads LP positions from PoolManager
 *   - AaveAdapter: reads supplier balances from aToken contracts
 *   - ERC4626Adapter: reads vault share balances
 *   - CompoundAdapter: reads cToken supply balances
 *
 * TWO RESOLUTION MODES:
 *
 *   1. ON-CHAIN (small protocols, <100 beneficial owners):
 *      Returns full array of (address, shares) tuples.
 *      Used for vaults and small lending markets.
 *
 *   2. MERKLE (large protocols, >100 beneficial owners):
 *      Computes off-chain, posts merkle root on-chain.
 *      Beneficial owners claim with proofs.
 *      Used for large AMM pools and lending markets.
 *
 * CHAINED RESOLUTION:
 *   Tokens can be nested: an ERC-CA token in a vault that's deposited in Aave.
 *   The resolver supports chained lookups with a configurable depth limit
 *   to prevent gas exhaustion.
 *
 * LIMITATIONS:
 *   - Cannot resolve through unregistered/unknown protocols
 *   - Off-chain computation needed for large state (posted as merkle root)
 *   - Snapshot accuracy depends on block-level granularity
 */
contract BeneficialOwnershipResolver is IBeneficialOwnershipResolver {

    // =========================================================================
    //                          CONSTANTS
    // =========================================================================

    uint256 public constant MAX_CHAIN_DEPTH = 3; // Max nesting levels
    uint256 public constant MAX_ONCHAIN_OWNERS = 200; // Beyond this, use merkle

    // =========================================================================
    //                            STATE
    // =========================================================================

    /// @dev Protocol type → adapter address
    mapping(bytes32 => address) private _adapters;

    /// @dev All registered adapter types
    bytes32[] private _adapterTypes;

    /// @dev Admin
    address public admin;

    /// @dev Posted merkle roots: hash(token, protocol, block) → root
    mapping(bytes32 => bytes32) public postedMerkleRoots;
    mapping(bytes32 => uint256) public postedMerkleTotalShares;

    // =========================================================================
    //                           EVENTS
    // =========================================================================

    event AdapterRegistered(bytes32 indexed protocolType, address adapter);
    event MerkleRootPosted(address indexed token, address indexed protocol, uint256 atBlock, bytes32 root);
    event ResolutionCompleted(address indexed token, address indexed protocol, uint256 ownerCount);

    // =========================================================================
    //                        CONSTRUCTOR
    // =========================================================================

    constructor(address _admin) {
        admin = _admin;
    }

    // =========================================================================
    //           IBeneficialOwnershipResolver IMPLEMENTATION
    // =========================================================================

    /**
     * @notice Resolve beneficial owners on-chain.
     * @dev Gas-intensive for large protocols. Use computeMerkleRoot for production.
     */
    function resolveBeneficialOwners(
        address token,
        address protocol,
        uint256 atBlock
    ) external view override returns (
        BeneficialOwner[] memory owners,
        uint256 totalShares
    ) {
        // Find the right adapter for this protocol
        address adapter = _findAdapter(protocol);
        require(adapter != address(0), "Resolver: no adapter for protocol");

        // Resolve via adapter
        (owners, totalShares) = IProtocolAdapter(adapter).resolve(token, protocol, atBlock);

        // Check for chained ownership (e.g., token in vault in lending)
        // For depth > 1, we'd recursively resolve each owner that is itself a protocol
        // Omitted here for gas safety — chained resolution is done off-chain
    }

    /**
     * @notice Compute and post a merkle root for beneficial ownership.
     * @dev In production, this is computed off-chain and posted here.
     *      The on-chain version is a simplified reference.
     */
    function computeMerkleRoot(
        address token,
        address protocol,
        uint256 atBlock
    ) external override returns (bytes32 merkleRoot, uint256 totalShares) {
        // Find adapter
        address adapter = _findAdapter(protocol);
        if (adapter == address(0)) return (bytes32(0), 0);

        // Try on-chain resolution
        try IProtocolAdapter(adapter).resolve(token, protocol, atBlock) returns (
            BeneficialOwner[] memory owners,
            uint256 resolvedShares
        ) {
            if (owners.length == 0) return (bytes32(0), 0);

            // Build merkle tree from owners
            merkleRoot = _buildMerkleRoot(owners);
            totalShares = resolvedShares;

            // Store the root
            bytes32 key = keccak256(abi.encodePacked(token, protocol, atBlock));
            postedMerkleRoots[key] = merkleRoot;
            postedMerkleTotalShares[key] = totalShares;

            emit MerkleRootPosted(token, protocol, atBlock, merkleRoot);
            emit ResolutionCompleted(token, protocol, owners.length);
        } catch {
            return (bytes32(0), 0);
        }
    }

    /**
     * @notice Verify a beneficial ownership claim against a merkle root.
     */
    function verifyOwnership(
        bytes32 merkleRoot,
        address owner,
        uint256 shares,
        bytes32[] calldata proof
    ) external pure override returns (bool) {
        bytes32 leaf = keccak256(abi.encodePacked(owner, shares));
        return _verifyProof(proof, merkleRoot, leaf);
    }

    /**
     * @notice Register a protocol adapter.
     */
    function registerAdapter(bytes32 protocolType, address adapter) external override {
        require(msg.sender == admin, "Resolver: unauthorized");
        require(adapter != address(0), "Resolver: zero adapter");

        if (_adapters[protocolType] == address(0)) {
            _adapterTypes.push(protocolType);
        }
        _adapters[protocolType] = adapter;

        emit AdapterRegistered(protocolType, adapter);
    }

    function getAdapter(bytes32 protocolType) external view override returns (address) {
        return _adapters[protocolType];
    }

    function hasAdapter(bytes32 protocolType) external view override returns (bool) {
        return _adapters[protocolType] != address(0);
    }

    /**
     * @notice Post a merkle root computed off-chain.
     * @dev For large protocols where on-chain computation is impractical.
     */
    function postExternalMerkleRoot(
        address token,
        address protocol,
        uint256 atBlock,
        bytes32 merkleRoot,
        uint256 totalShares
    ) external {
        require(msg.sender == admin, "Resolver: unauthorized");

        bytes32 key = keccak256(abi.encodePacked(token, protocol, atBlock));
        postedMerkleRoots[key] = merkleRoot;
        postedMerkleTotalShares[key] = totalShares;

        emit MerkleRootPosted(token, protocol, atBlock, merkleRoot);
    }

    /**
     * @notice Get a posted merkle root.
     */
    function getMerkleRoot(
        address token,
        address protocol,
        uint256 atBlock
    ) external view returns (bytes32, uint256) {
        bytes32 key = keccak256(abi.encodePacked(token, protocol, atBlock));
        return (postedMerkleRoots[key], postedMerkleTotalShares[key]);
    }

    // =========================================================================
    //                      INTERNAL HELPERS
    // =========================================================================

    /**
     * @dev Find the right adapter for a protocol by trying each registered adapter.
     */
    function _findAdapter(address protocol) internal view returns (address) {
        for (uint256 i = 0; i < _adapterTypes.length; i++) {
            address adapter = _adapters[_adapterTypes[i]];
            if (adapter != address(0)) {
                try IProtocolAdapter(adapter).canResolve(protocol) returns (bool can) {
                    if (can) return adapter;
                } catch {}
            }
        }
        return address(0);
    }

    /**
     * @dev Build a simple merkle root from an array of beneficial owners.
     *      In production, use a proper merkle library (OpenZeppelin).
     */
    function _buildMerkleRoot(BeneficialOwner[] memory owners) internal pure returns (bytes32) {
        if (owners.length == 0) return bytes32(0);
        if (owners.length == 1) {
            return keccak256(abi.encodePacked(owners[0].owner, owners[0].shares));
        }

        // Build leaf layer
        bytes32[] memory leaves = new bytes32[](owners.length);
        for (uint256 i = 0; i < owners.length; i++) {
            leaves[i] = keccak256(abi.encodePacked(owners[i].owner, owners[i].shares));
        }

        // Build tree bottom-up
        while (leaves.length > 1) {
            uint256 nextLevelSize = (leaves.length + 1) / 2;
            bytes32[] memory nextLevel = new bytes32[](nextLevelSize);

            for (uint256 i = 0; i < nextLevelSize; i++) {
                uint256 left = i * 2;
                uint256 right = left + 1;

                if (right < leaves.length) {
                    if (leaves[left] <= leaves[right]) {
                        nextLevel[i] = keccak256(abi.encodePacked(leaves[left], leaves[right]));
                    } else {
                        nextLevel[i] = keccak256(abi.encodePacked(leaves[right], leaves[left]));
                    }
                } else {
                    nextLevel[i] = leaves[left]; // Odd leaf promoted
                }
            }

            leaves = nextLevel;
        }

        return leaves[0];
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
}
