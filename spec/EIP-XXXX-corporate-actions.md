---
eip: XXXX
title: Corporate Actions Token Standard
description: A token standard enabling tokenized equities to handle corporate actions across DeFi protocols.
author: [Draft]
status: Draft
type: Standards Track
category: ERC
created: 2026-04-01
requires: 20
---

## Abstract

This ERC defines a standard interface for tokens that represent tokenized equities and need to handle corporate actions (stock splits, dividends, mergers, spin-offs, rights issues, tender offers) while maintaining composability with DeFi protocols. The standard introduces a **scale factor rebase mechanism** for transparent balance adjustments, a **corporate action lifecycle state machine** with mandatory timelocks, a **standard callback interface** (`ICorporateActionReceiver`) for DeFi protocol integration, and a **modular execution framework** allowing issuers to deploy action-specific logic without redeploying the token.

## Motivation

Tokenized equities are moving on-chain, with platforms like Dinari, Backed Finance, and Ondo Finance issuing tokens backed 1:1 by real shares. However, **no existing token standard handles corporate actions in a DeFi-compatible way**.

The problem is acute. Consider a 2:1 stock split on a token sitting in a Uniswap V4 pool: the token quantity doubles for every holder, but the AMM's internal reserves don't update. The price ratio breaks. Arbitrageurs drain liquidity providers. Similarly, when a cash dividend is declared, the "holder of record" for tokens in an Aave lending pool is the pool contract, not the depositor — the dividend goes nowhere useful.

**Existing standards are insufficient:**

- **ERC-20** provides no mechanism for balance rebasing, issuer-controlled actions, or DeFi protocol notification.
- **ERC-1400** (Security Token Standard by Polymath) focuses on partitioned ownership and transfer restrictions but includes no corporate action interfaces, no DeFi callback system, and no rebase mechanism.
- **ERC-3643** (T-REX, accepted as final) focuses on compliance and identity management via ONCHAINID. While it mentions corporate actions conceptually, it provides no standardized interfaces — issuers must build custom external contracts.

None of these standards define how a DeFi protocol should handle a stock split, process a dividend for beneficial owners behind a liquidity pool, or manage a merger that converts one token into another.

This ERC fills that gap by providing:

1. **A standard interface** (`ICorporateActionReceiver`) that all DeFi protocols implement once, covering all corporate action types. This is the **monolith interface** — stable and predictable.
2. **A modular execution framework** where issuers deploy action-specific modules as needed. This is the **modular implementation** — extensible and lightweight.
3. **A scale factor rebase** for transparent balance adjustment (splits, stock dividends) without breaking ERC-20 compatibility.
4. **A timelocked lifecycle** (announce → prepare → execute → settle) preventing flash-attack-style manipulation.
5. **A beneficial ownership resolver** pattern for distributing entitlements through DeFi protocol layers.

## Specification

The key words "MUST", "MUST NOT", "REQUIRED", "SHALL", "SHALL NOT", "SHOULD", "SHOULD NOT", "RECOMMENDED", "NOT RECOMMENDED", "MAY", and "OPTIONAL" in this document are to be interpreted as described in RFC 2119 and RFC 8174.

### 1. Token Interface (IERCA)

An ERC-CA token MUST implement the full ERC-20 interface AND the following extensions:

#### 1.1 Scale Factor Mechanism

The token MUST maintain a `scaleFactor` (initialized to `1e18`) that adjusts all external balance reads:

```
balanceOf(account) = sharesOf(account) × scaleFactor / SCALE_FACTOR_BASE
totalSupply()      = totalShares() × scaleFactor / SCALE_FACTOR_BASE
```

Where `sharesOf()` returns the internal, immutable share count that only changes on `transfer`, `mint`, and `burn`. The `scaleFactor` changes only during structural corporate actions (splits, stock dividends).

The token MUST expose:
- `scaleFactor() → uint256` — current scale factor
- `sharesOf(address) → uint256` — raw internal shares
- `totalShares() → uint256` — total internal shares
- `amountToShares(uint256) → uint256` — convert external amount to internal shares
- `sharesToAmount(uint256) → uint256` — convert internal shares to external amount

#### 1.2 Historical Balance Snapshots

The token MUST support historical balance queries for record-date-based distributions:

- `balanceOfAt(address, blockNumber) → uint256` — balance at historical block
- `totalSupplyAt(blockNumber) → uint256` — total supply at historical block

These MUST account for historical scale factor values.

#### 1.3 Corporate Action Lifecycle

The token MUST enforce a sequential lifecycle for all corporate actions:

```
ANNOUNCED → PREPARING → EXECUTING → SETTLED
                                   → CANCELLED (from ANNOUNCED or PREPARING only)
```

Only ONE corporate action MAY be active at any time.

The token MUST expose:
- `currentActionState() → ActionState`
- `activeActionId() → uint256`
- `actionCount() → uint256`
- `getAction(uint256 actionId) → ActionRecord`
- `isTransferFrozen() → bool`

The token MUST enforce minimum timelock delays between ANNOUNCED and EXECUTING states. The RECOMMENDED minimum delays are:

| Action Type      | Minimum Delay |
|-----------------|---------------|
| Split           | 48 hours      |
| Cash Dividend   | 24 hours      |
| Stock Dividend  | 48 hours      |
| Spin-off        | 72 hours      |
| Merger          | 168 hours     |
| Rights Issue    | 72 hours      |
| Tender Offer    | 48 hours      |
| Metadata Change | 24 hours      |

#### 1.4 Protocol Registry

The token MUST maintain a registry of DeFi protocols that hold the token and support callbacks:

- `registerProtocol(address, bytes32 protocolType)` — register a protocol
- `unregisterProtocol(address)` — remove a protocol
- `getRegisteredProtocols() → address[]` — list all registered protocols
- `isRegisteredProtocol(address) → bool` — check if registered with callback support

Protocols MAY self-register if they implement `ICorporateActionReceiver`.

#### 1.5 Module Management

The token MUST support pluggable corporate action modules:

- `registerModule(ActionType, address)` — register a module for an action type
- `getModule(ActionType) → address` — get the module for an action type

Modules MUST implement `ICorporateActionModule`.

### 2. Corporate Action Receiver Interface (ICorporateActionReceiver)

DeFi protocols that hold ERC-CA tokens SHOULD implement `ICorporateActionReceiver` to receive corporate action callbacks. Protocols that do not implement this interface MAY be restricted from holding ERC-CA tokens (configurable by issuer).

```solidity
interface ICorporateActionReceiver {
    // Structural
    function onSplit(address token, uint256 numerator, uint256 denominator,
                     uint256 recordBlock, bytes calldata data) external returns (bytes4);

    // Distributions
    function onCashDividend(address token, address distributionToken,
                           uint256 amountPerShare, uint256 recordBlock,
                           uint256 claimDeadline, bytes calldata data) external returns (bytes4);
    function onStockDividend(address token, uint256 bonusNum, uint256 bonusDen,
                            uint256 recordBlock, bytes calldata data) external returns (bytes4);
    function onSpinoff(address parentToken, address childToken,
                      uint256 ratioNum, uint256 ratioDen,
                      uint256 recordBlock, bytes calldata data) external returns (bytes4);

    // Reorganizations
    function onMerger(address oldToken, address newToken,
                     uint256 convNum, uint256 convDen,
                     uint256 deadline, bytes calldata data) external returns (bytes4);

    // Rights
    function onRightsIssue(address token, address rightsToken,
                          uint256 rightsPerShare, uint256 exercisePrice,
                          address paymentToken, uint256 deadline,
                          bytes calldata data) external returns (bytes4);
    function onTenderOffer(address token, uint256 tenderPrice,
                          address paymentToken, uint256 deadline,
                          uint256 minAcceptance, bytes calldata data) external returns (bytes4);

    // Metadata
    function onMetadataChange(address token, string calldata newName,
                             string calldata newSymbol) external returns (bytes4);

    // Lifecycle
    function onActionAnnounced(address token, uint8 actionType,
                              uint256 executeAt, bytes calldata data) external returns (bytes4);
    function onTransferStateChange(address token, bool frozen) external returns (bytes4);

    // Introspection
    function supportsCorporateActions() external view returns (bool);
}
```

Each callback MUST return its own function selector on success. A callback MAY revert to indicate it cannot handle the action, in which case the token contract SHOULD emit a failure event but SHOULD NOT revert the entire action (to prevent a single broken protocol from blocking all corporate actions).

### 3. Corporate Action Module Interface (ICorporateActionModule)

Modules contain the execution logic for specific action types. Each module MUST implement:

```solidity
interface ICorporateActionModule {
    function actionType() external pure returns (ActionType);
    function validate(address token, bytes calldata params) external view returns (bool);
    function prepare(address token, uint256 actionId, bytes calldata params) external;
    function execute(address token, uint256 actionId, bytes calldata params) external returns (bool);
    function cancel(address token, uint256 actionId, bytes calldata params) external;
    function requiresTransferFreeze() external pure returns (bool);
    function recommendedDelay() external pure returns (uint256);
}
```

### 4. Beneficial Ownership Resolution

The token SHOULD support a beneficial ownership resolver that can look through DeFi protocols to determine the end beneficiaries of tokens held by contracts.

This is REQUIRED for correct dividend, rights, and spin-off distribution to holders whose tokens are deposited in AMM pools, lending protocols, or vaults.

The resolver uses protocol-specific adapters (e.g., Uniswap V4 adapter, Aave adapter) that know how to extract LP positions, collateral balances, and vault shares.

### 5. UniswapV4 Hook Integration

For AMM integration, this standard RECOMMENDS implementing a Uniswap V4 hook that:

1. Implements `beforeSwap` to pause swaps during the corporate action execution window
2. Implements `afterInitialize` to register the pool with the token's protocol registry
3. Adjusts pool reserves after split/rebase actions
4. Distributes dividends and rights to LP position holders via the beneficial ownership resolver

### 6. Action Type Specifications

#### 6.1 Stock Split / Reverse Split

**Parameters:** `(uint256 numerator, uint256 denominator)`

**Execution:**
1. Token's `scaleFactor` MUST be updated: `newScale = oldScale × numerator / denominator`
2. All registered protocols MUST be notified via `onSplit()`
3. Transfers MUST be frozen during execution

**Post-conditions:**
- `balanceOf(x)` returns `previousBalance × numerator / denominator` for all holders
- `totalSupply()` returns `previousSupply × numerator / denominator`
- `sharesOf(x)` remains unchanged for all holders

#### 6.2 Cash Dividend

**Parameters:** `(address distributionToken, uint256 amountPerShare, uint256 totalAmount, uint256 claimDeadline)`

**Execution:**
1. Balance snapshot taken at record block
2. Distribution pool funded with `totalAmount` of `distributionToken`
3. Registered protocols notified via `onCashDividend()`
4. Individual holders claim via a pull-based mechanism
5. Protocol-held tokens: beneficial ownership resolver determines claimants

**Post-conditions:**
- Token balances do not change
- Claimable dividend balance created for each holder at record block

#### 6.3 Merger / Acquisition

**Parameters:** `(address newToken, uint256 conversionNum, uint256 conversionDen, address cashComponent, uint256 cashPerShare, uint256 conversionDeadline)`

**Execution:**
1. All registered protocols notified via `onMerger()` with conversion terms
2. Token enters CONVERTED state — transfers are permanently disabled
3. Holders call `convert()` to exchange old tokens for new tokens at the conversion ratio
4. After `conversionDeadline`, forced conversion MAY be triggered

**Post-conditions:**
- Old token is non-transferable
- `convert()` burns old tokens and delivers new tokens at stated ratio

## Rationale

### Standard Interface + Modular Execution

The design separates the DeFi-facing interface (monolith, stable) from the issuer-facing execution (modular, extensible). This means DeFi protocols integrate once against `ICorporateActionReceiver` and never need to update when new action types are added. Issuers deploy only the modules they need, reducing deployment costs and audit surface.

### Scale Factor vs. Direct Balance Mutation

We chose the scale factor approach over directly mutating balances because:
1. Gas efficiency: one state change (scaleFactor) vs. iterating all holders
2. ERC-20 compatibility: `balanceOf()` returns correct values without protocol upgrades
3. Audit simplicity: internal shares are immutable except on transfer, reducing attack surface

This is the same pattern proven by Aave's aTokens (interest accrual) and Compound's cTokens, extended to handle arbitrary corporate actions.

### Mandatory Timelocks

Timelocks prevent a compromised issuer key from executing hostile corporate actions instantly. A 2:1 split executed without warning would create massive arbitrage opportunities in AMM pools before protocols can adjust. The minimum delay gives markets time to prepare and allows protocols to take protective measures.

### Single Active Action Constraint

Allowing only one corporate action at a time prevents composability attacks where multiple simultaneous actions could create unexpected interactions (e.g., a split during a dividend record date).

### Non-Reverting Callback Failures

If one protocol's callback reverts, the entire corporate action should not fail. A single broken or malicious protocol contract should not have veto power over corporate actions. Instead, failures are logged and the protocol operator can address the issue post-settlement.

## Backwards Compatibility

ERC-CA tokens are fully ERC-20 compatible. All standard ERC-20 functions (`balanceOf`, `transfer`, `approve`, `transferFrom`, `allowance`, `totalSupply`) work as expected. The key difference is that `balanceOf()` reads through the scale factor, but this is transparent to callers.

Existing DeFi protocols that do not implement `ICorporateActionReceiver` can still hold ERC-CA tokens (if the issuer permits unrestricted transfers). They will see correct balances via `balanceOf()` but will not receive corporate action notifications. This means:
- AMM pools will see updated balances but may need manual `sync()` calls
- Lending protocols will see updated collateral values via oracle but may need parameter updates
- This degraded mode is acceptable for initial adoption before protocols add callback support

## Security Considerations

### Timelock Bypass Attacks
An attacker who compromises the issuer's key could announce a hostile action and wait for the timelock. Mitigation: use multisig for ISSUER_ROLE, implement a cancellation mechanism that any admin can trigger, and set timelocks appropriate to the action's severity.

### Callback Gas Griefing
A malicious registered protocol could implement callbacks that consume excessive gas, potentially DOSing the execution transaction. Mitigation: gas limits on callback calls, non-reverting callback pattern, and issuer ability to unregister protocols.

### Frontrunning Corporate Actions
Even with timelocks, traders can frontrun announced actions (e.g., buying before a dividend, selling before a reverse split). This mirrors TradFi behavior around ex-dates and is considered acceptable. The announcement is an intentional public signal.

### Scale Factor Overflow
Extreme split ratios (e.g., 1000:1 applied repeatedly) could overflow the scale factor. Mitigation: enforce maximum scale factor bounds and maximum per-action ratios.

### Beneficial Ownership Gaming
A sophisticated attacker could move tokens between protocols during the record date snapshot to claim dividends multiple times. Mitigation: use block-level snapshots (not timestamp), and ensure the record block is the execution block (not configurable).

## Reference Implementation

See `contracts/core/ERCAToken.sol` for the base token implementation and `contracts/modules/SplitModule.sol` for a reference split module.

## Copyright

Copyright and related rights waived via CC0.
