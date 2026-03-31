// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/**
 * @title IBeneficialOwnershipResolver
 * @notice Interface for resolving beneficial ownership of tokens held in DeFi protocols.
 *
 * PROBLEM:
 *   When tokens sit in AMM pools, lending protocols, or vaults, the "holder of record"
 *   is a smart contract — not the end user. Corporate actions like dividends, rights
 *   issues, and spin-offs need to reach the actual beneficial owners (LPs, depositors,
 *   vault shareholders).
 *
 * SOLUTION:
 *   The resolver "looks through" DeFi contracts to determine who the beneficial owners
 *   are and what their pro-rata entitlement is. This is analogous to how transfer agents
 *   in TradFi resolve beneficial ownership through the DTCC/Cede & Co chain.
 *
 * DESIGN:
 *   - Each DeFi protocol type has a resolver adapter (AMM adapter, lending adapter, etc.)
 *   - Adapters are registered with the main resolver
 *   - The resolver can chain lookups (e.g., a vault that deposits into a lending protocol)
 *   - Results are returned as a merkle tree for gas-efficient on-chain claims
 *
 * LIMITATIONS:
 *   - Cannot resolve ownership through unregistered/unknown protocols
 *   - Depth limit on chained lookups to prevent gas exhaustion
 *   - Off-chain computation may be needed for large protocol states (merkle root posted on-chain)
 */
interface IBeneficialOwnershipResolver {

    /**
     * @notice A single beneficial ownership record.
     */
    struct BeneficialOwner {
        address owner;          // The beneficial owner's address
        uint256 shares;         // Their pro-rata share amount (in internal shares)
        address holdingProtocol; // The protocol holding tokens on their behalf
    }

    /**
     * @notice Resolves beneficial owners for tokens held by a specific protocol.
     * @dev May be gas-intensive for large protocols. Consider off-chain computation
     *      with on-chain merkle root verification for production use.
     *
     * @param token         The ERC-CA token to resolve
     * @param protocol      The protocol contract holding the tokens
     * @param atBlock       The block number to snapshot (0 = current)
     * @return owners       Array of beneficial ownership records
     * @return totalShares  Total shares resolved (should match protocol's token balance)
     */
    function resolveBeneficialOwners(
        address token,
        address protocol,
        uint256 atBlock
    ) external view returns (
        BeneficialOwner[] memory owners,
        uint256 totalShares
    );

    /**
     * @notice Generates a merkle root of beneficial ownership for gas-efficient claims.
     * @dev For large protocols (e.g., Uniswap pools with thousands of LPs), full
     *      on-chain resolution is impractical. This function computes the merkle root
     *      off-chain and posts it for on-chain verification.
     *
     * @param token         The ERC-CA token
     * @param protocol      The protocol contract
     * @param atBlock       The snapshot block
     * @return merkleRoot   Root of the beneficial ownership merkle tree
     * @return totalShares  Total shares in the tree
     */
    function computeMerkleRoot(
        address token,
        address protocol,
        uint256 atBlock
    ) external returns (bytes32 merkleRoot, uint256 totalShares);

    /**
     * @notice Verifies a beneficial ownership claim against a posted merkle root.
     *
     * @param merkleRoot    The root to verify against
     * @param owner         The claiming address
     * @param shares        The claimed share amount
     * @param proof         The merkle proof
     * @return valid        True if the claim is valid
     */
    function verifyOwnership(
        bytes32 merkleRoot,
        address owner,
        uint256 shares,
        bytes32[] calldata proof
    ) external pure returns (bool valid);

    /**
     * @notice Registers an adapter for resolving a specific protocol type.
     * @dev Adapters know how to read LP positions, collateral balances, etc.
     *      from specific DeFi protocols.
     *
     * @param protocolType  Identifier (e.g., keccak256("UNISWAP_V4"))
     * @param adapter       Address of the resolver adapter
     */
    function registerAdapter(bytes32 protocolType, address adapter) external;

    /**
     * @notice Returns the adapter for a protocol type.
     */
    function getAdapter(bytes32 protocolType) external view returns (address);

    /**
     * @notice Returns whether a protocol type has a registered adapter.
     */
    function hasAdapter(bytes32 protocolType) external view returns (bool);
}

/**
 * @title IProtocolAdapter
 * @notice Interface for protocol-specific beneficial ownership resolution.
 *
 * Each DeFi protocol type (AMM, lending, vault, etc.) has a dedicated adapter
 * that knows how to extract beneficial ownership from that protocol's state.
 */
interface IProtocolAdapter {

    /**
     * @notice Returns the protocol type this adapter handles.
     */
    function protocolType() external pure returns (bytes32);

    /**
     * @notice Resolves beneficial owners for a specific protocol instance.
     *
     * @param token         The ERC-CA token
     * @param protocol      The specific protocol contract (e.g., a Uniswap pool)
     * @param atBlock       Block to snapshot (0 = current)
     * @return owners       Array of (address, shares) tuples
     * @return totalShares  Sum of all resolved shares
     */
    function resolve(
        address token,
        address protocol,
        uint256 atBlock
    ) external view returns (
        IBeneficialOwnershipResolver.BeneficialOwner[] memory owners,
        uint256 totalShares
    );

    /**
     * @notice Returns whether this adapter can handle a specific protocol instance.
     * @dev Used for auto-detection when a protocol self-registers.
     */
    function canResolve(address protocol) external view returns (bool);
}
