# ERC-CA: Corporate Actions Token Standard

**A new ERC token standard enabling tokenized equities to handle corporate actions seamlessly across DeFi protocols.**

> **Status:** Research & Reference Implementation (Draft EIP)
> **Contracts:** 19 Solidity files · 6,600+ lines
> **Spec:** [EIP-XXXX Draft](./spec/EIP-XXXX-corporate-actions.md)

---

## The Problem

Tokenized equities are moving on-chain — platforms like Dinari, Backed Finance, and Ondo Finance issue tokens backed 1:1 by real shares. But **no existing token standard handles corporate actions** in a way that's compatible with DeFi.

Consider what happens today when a 2:1 stock split occurs on a tokenized stock sitting in a Uniswap pool:

1. Every holder's token quantity doubles
2. The AMM pool's internal reserves don't update
3. The price ratio breaks
4. Arbitrageurs drain liquidity providers

The same class of problems exists for **dividends** (who receives them when tokens are in a lending pool?), **mergers** (how do you convert every token across every protocol atomically?), **spin-offs** (how do you distribute a new child token to LPs inside an AMM pool?), and more.

### Why Existing Standards Fall Short

| Feature | ERC-20 | ERC-1400 | ERC-3643 | **ERC-CA (Ours)** |
|---------|--------|----------|----------|-------------------|
| Transfer restrictions | ❌ | ✅ | ✅ | ✅ |
| KYC/AML compliance | ❌ | ✅ | ✅ | ✅ |
| Stock splits / rebasing | ❌ | ❌ | ❌ | ✅ |
| Dividend distribution | ❌ | ❌ | ⚠️ External | ✅ |
| Merger / conversion | ❌ | ❌ | ❌ | ✅ |
| DeFi protocol callbacks | ❌ | ❌ | ❌ | ✅ |
| Beneficial ownership resolution | ❌ | ❌ | ❌ | ✅ |
| Cross-chain propagation | ❌ | ❌ | ❌ | ✅ |
| Timelocked actions | ❌ | ❌ | ❌ | ✅ |
| UniV4 hook compatible | N/A | N/A | N/A | ✅ |

---

## Architecture

![ERC-CA Architecture](./assets/architecture.svg)

### Design Principle: Standard Interface, Modular Implementation

The core insight is separating two concerns:

- **DeFi-facing side (monolith):** One stable interface (`ICorporateActionReceiver`) that all DeFi protocols implement once. Covers all corporate action types. Never changes.
- **Issuer-facing side (modular):** Pluggable action modules (`SplitModule`, `DividendModule`, etc.) that issuers deploy as needed. New action types don't require redeploying the token or updating DeFi integrations.

```
DeFi Protocols (AMMs, Lending, Perps, Vaults, Bridges)
        │
        ▼
┌─────────────────────────────────────┐
│   ICorporateActionReceiver          │  ← Monolith interface
│   (onSplit, onDividend, onMerger,   │     All protocols implement
│    onSpinoff, onRights, onTender)   │     this ONE interface
└─────────────────┬───────────────────┘
                  │
┌─────────────────▼───────────────────┐
│   ERC-CA Token Contract             │
│   ┌─────────────────────────────┐   │
│   │  Corporate Action Dispatcher│   │
│   │  + Timelock + Registry      │   │
│   └─────────────┬───────────────┘   │
│   ┌─────┬───────┼───────┬───────┐   │
│   │Split│ Divd  │ Merge │ Spin  │   │  ← Modular execution
│   │ Mod │  Mod  │  Mod  │  Mod  │   │     Deploy as needed
│   └─────┴───────┴───────┴───────┘   │
│   ┌─────────────────────────────┐   │
│   │  ERC-20 + scaleFactor rebase│   │
│   └─────────────────────────────┘   │
└─────────────────────────────────────┘
```

### Scale Factor Mechanism

The token decouples internal "shares" from external "amounts":

```
balanceOf(account) = sharesOf(account) × scaleFactor / 1e18
```

When a 2:1 split occurs, `scaleFactor` doubles. Every `balanceOf()` call instantly returns the correct post-split value — no iteration over holders, no gas-intensive batch updates. This is the same proven pattern used by Aave's aTokens for interest accrual, extended to handle arbitrary corporate actions.

### Timelocked Lifecycle

Every corporate action follows a mandatory lifecycle:

```
ANNOUNCED ──[timelock]──> PREPARING ──> EXECUTING ──> SETTLED
                                                  ──> CANCELLED
```

Minimum delays (configurable, recommended defaults):
- Split: 48h · Dividend: 24h · Spinoff: 72h · Merger: 7 days

This prevents flash-attack-style manipulation where a compromised key could execute a hostile split instantly and drain AMM pools before anyone reacts.

---

## Repository Structure

```
erc-ca/
├── spec/
│   └── EIP-XXXX-corporate-actions.md    # Full EIP specification
│
├── contracts/
│   ├── interfaces/                       # Standard interfaces
│   │   ├── ICorporateActionReceiver.sol  # Monolith DeFi callback interface
│   │   ├── IERCA.sol                     # Token standard interface
│   │   ├── ICorporateActionModule.sol    # Module execution interface
│   │   ├── IBeneficialOwnershipResolver.sol # Look-through ownership
│   │   └── CorporateActionTypes.sol      # Shared types, enums, events
│   │
│   ├── core/
│   │   └── ERCAToken.sol                 # Base token implementation (930 lines)
│   │
│   ├── modules/                          # Corporate action execution modules
│   │   ├── SplitModule.sol               # Stock splits & reverse splits
│   │   ├── DividendModule.sol            # Cash dividend distribution
│   │   ├── MergerModule.sol              # Token conversion for M&A
│   │   ├── SpinoffModule.sol             # Child token distribution
│   │   ├── RightsModule.sol              # Subscription rights & exercise
│   │   └── TenderModule.sol              # Share buyback with proration
│   │
│   ├── hooks/
│   │   └── CorporateActionHook.sol       # Uniswap V4 hook integration
│   │
│   ├── adapters/                         # Protocol-specific adapters
│   │   ├── LendingAdapter.sol            # Aave/Compound (manufactured dividends)
│   │   ├── VaultAdapter.sol              # ERC-4626 vaults
│   │   ├── DerivativesAdapter.sol        # Perps & options (strike adjustment)
│   │   ├── OracleWrapper.sol             # Chainlink wrapper (auto-adjust)
│   │   └── CrossChainRelay.sol           # L1→L2 action propagation
│   │
│   └── resolvers/
│       └── BeneficialOwnershipResolver.sol # Look-through for AMM LPs, depositors
│
├── artifacts/
│   └── corporate-actions-research.jsx    # Interactive research dashboard
│
└── assets/
    └── architecture.svg                  # System architecture diagram
```

---

## Corporate Actions × DeFi Grid

The fundamental challenge is a rectangular grid: **8 corporate action types × 8 DeFi protocol categories = 64 interaction cases**, each with unique problems and solutions.

| | AMM (V2) | AMM (V3/V4) | Lending | Perps | Options | Vaults | Bridges | Governance |
|---|---|---|---|---|---|---|---|---|
| **Split** | 🔴 Breaks | 🔴 Breaks | 🟠 Hard | 🔴 Breaks | 🔴 Breaks | 🟡 Medium | 🟠 Hard | 🟢 Easy |
| **Cash Dividend** | 🟠 Hard | 🟠 Hard | 🟠 Hard | 🟡 Medium | 🟡 Medium | 🟡 Medium | 🟠 Hard | 🟢 Easy |
| **Stock Dividend** | 🔴 Breaks | 🔴 Breaks | 🟠 Hard | 🔴 Breaks | 🔴 Breaks | 🟡 Medium | 🟠 Hard | 🟢 Easy |
| **Spin-off** | 🔴 Breaks | 🔴 Breaks | 🔴 Breaks | 🔴 Breaks | 🔴 Breaks | 🟠 Hard | 🔴 Breaks | 🟠 Hard |
| **Merger** | 🔴 Breaks | 🔴 Breaks | 🔴 Breaks | 🔴 Breaks | 🔴 Breaks | 🟠 Hard | 🔴 Breaks | 🟠 Hard |
| **Rights Issue** | 🟡 Medium | 🟡 Medium | 🟠 Hard | 🟢 Easy | 🟡 Medium | 🟡 Medium | 🟡 Medium | 🟢 Easy |
| **Tender/Buyback** | 🟡 Medium | 🟡 Medium | 🟡 Medium | 🟢 Easy | 🟢 Easy | 🟡 Medium | 🟢 Easy | 🟢 Easy |
| **Name Change** | 🟢 Easy | 🟢 Easy | 🟢 Easy | 🟢 Easy | 🟢 Easy | 🟢 Easy | 🟢 Easy | 🟢 Easy |

🔴 = Would break without ERC-CA · 🟠 = Hard to handle · 🟡 = Manageable · 🟢 = Trivial

---

## Key Innovations

### 1. Beneficial Ownership Resolution
When tokens sit in AMM pools, lending protocols, or vaults, the "holder of record" is a smart contract — not the end user. Our `BeneficialOwnershipResolver` looks through these protocols to find the actual humans who should receive dividends, rights, and spin-off tokens. This is the on-chain equivalent of the DTCC/Cede & Co chain in TradFi.

### 2. Manufactured Dividends for Lending
In TradFi securities lending, when a borrower holds shares over a dividend date, they owe the lender a "manufactured dividend." The `LendingAdapter` implements this: dividends on collateral are routed to depositors (suppliers), never to borrowers.

### 3. UniV4 Hook Integration
Uniswap V4's hook architecture + singleton PoolManager means `balanceOf()` reads flow through our `scaleFactor`, so **pool reserves auto-adjust after a split with zero manual intervention**. The hook handles pausing swaps during execution and position rebalancing notifications.

### 4. Oracle Wrapper
The `OracleWrapper` wraps Chainlink-style feeds and auto-adjusts prices based on the token's `scaleFactor`. Formula: `adjustedPrice = rawPrice × (baseScale / currentScale)`. Prevents false liquidations during the gap between a corporate action and oracle feed updates.

---

## Getting Started

> ⚠️ **This is a research implementation.** The contracts have not been audited and should not be used in production.

```bash
# Clone the repository
git clone https://github.com/<your-org>/erc-ca.git
cd erc-ca

# Install dependencies (if using Foundry)
forge install

# Run tests (coming in Phase 4)
forge test
```

---

## Roadmap

- [x] **Phase 1:** Core token standard design (interfaces, ERCAToken, SplitModule)
- [x] **Phase 2:** DeFi integration layer (DividendModule, MergerModule, UniV4 Hook, Lending/Vault adapters, OracleWrapper, Resolver)
- [x] **Phase 3:** Remaining modules (SpinoffModule, RightsModule, TenderModule, CrossChainRelay, DerivativesAdapter)
- [ ] **Phase 4:** Testing & security (invariant tests, forked integration tests, gas optimization, formal verification)
- [ ] **Phase 5:** Mainnet pilot (deploy with a test token, integrate with Uniswap V4 testnet pool)

---

## How to Integrate

### For DeFi Protocol Developers

Implement `ICorporateActionReceiver` in your protocol. Your contract will receive callbacks for all corporate action types:

```solidity
import {ICorporateActionReceiver} from "./interfaces/ICorporateActionReceiver.sol";

contract MyProtocol is ICorporateActionReceiver {
    function onSplit(
        address token, uint256 numerator, uint256 denominator,
        uint256 recordBlock, bytes calldata data
    ) external returns (bytes4) {
        // Adjust internal reserves, oracles, position sizes
        _syncReserves(token);
        return ICorporateActionReceiver.onSplit.selector;
    }

    // Implement other callbacks...

    function supportsCorporateActions() external pure returns (bool) {
        return true;
    }
}
```

### For Token Issuers

Deploy an `ERCAToken`, register the modules you need, and execute corporate actions via the timelocked lifecycle:

```solidity
// Deploy token
ERCAToken token = new ERCAToken("Acme Corp", "ACME", issuerAddress, transferAgentAddress);

// Register modules
token.registerModule(ActionType.SPLIT, address(splitModule));
token.registerModule(ActionType.CASH_DIVIDEND, address(dividendModule));

// Execute a 2:1 split
bytes memory params = abi.encode(SplitParams({numerator: 2, denominator: 1}));
uint256 actionId = token.announceAction(ActionType.SPLIT, params);
// ... wait for timelock ...
token.executeAction(actionId);
```

---

## Contributing

This is an early-stage research project. Contributions are welcome in the following areas:

- **Security review** of the smart contracts
- **Gas optimization** (especially the callback iteration pattern)
- **Additional protocol adapters** (Morpho, Euler, Curve, Balancer)
- **Formal verification** of critical invariants
- **L2-specific implementations** (Arbitrum Stylus, Optimism fault proofs)
- **Economic analysis** of MEV risks around corporate action announcements

---

## License

MIT — See [LICENSE](./LICENSE)

---

## Acknowledgments

Built on research into ERC-1400 (Polymath), ERC-3643 (Tokeny/T-REX), Uniswap V4 hooks architecture, Aave V3 rebasing token patterns, and the SEC's Crypto Task Force discussions on tokenized equity standards.
