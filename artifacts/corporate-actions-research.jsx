import { useState } from "react";

const CORP_ACTIONS = [
  {
    id: "split",
    name: "Stock Split / Reverse Split",
    icon: "⚡",
    desc: "Token quantity changes, value per unit changes inversely",
    examples: "2:1 split, 1:10 reverse split",
  },
  {
    id: "cash_div",
    name: "Cash Dividend",
    icon: "💵",
    desc: "Distribution of cash (stablecoin) to holders at record date",
    examples: "$0.50/share quarterly dividend",
  },
  {
    id: "stock_div",
    name: "Stock Dividend / Bonus Issue",
    icon: "🎁",
    desc: "Additional shares distributed to existing holders",
    examples: "10% stock dividend → 100 shares become 110",
  },
  {
    id: "spinoff",
    name: "Spin-off",
    icon: "🔀",
    desc: "New token created, distributed to holders of parent",
    examples: "Company A spins off Division B as new token",
  },
  {
    id: "merger",
    name: "Merger / Acquisition",
    icon: "🔗",
    desc: "Token converts to different token at fixed ratio",
    examples: "Token B → 0.7 Token A per share",
  },
  {
    id: "rights",
    name: "Rights Issue",
    icon: "📜",
    desc: "Holders get right (not obligation) to buy new shares at discount",
    examples: "1 right per share, 5 rights to buy 1 new share at 80%",
  },
  {
    id: "tender",
    name: "Tender Offer / Buyback",
    icon: "🏦",
    desc: "Issuer offers to buy back tokens at premium",
    examples: "Buyback at $105 when market is $100",
  },
  {
    id: "name_change",
    name: "Name/Symbol Change",
    icon: "🏷️",
    desc: "Token metadata changes, no economic impact",
    examples: "Facebook → Meta (FB → META)",
  },
];

const DEFI_CATS = [
  {
    id: "amm_v2",
    name: "AMM (Uni V2 style)",
    icon: "🌊",
    desc: "Constant product x*y=k pools",
  },
  {
    id: "amm_v3",
    name: "AMM (Uni V3/V4)",
    icon: "🎯",
    desc: "Concentrated liquidity + hooks",
  },
  {
    id: "lending",
    name: "Lending / Borrowing",
    icon: "🏛️",
    desc: "Aave/Compound style overcollateralized",
  },
  {
    id: "perps",
    name: "Perpetuals / Derivatives",
    icon: "📊",
    desc: "GMX, dYdX, Synthetix style",
  },
  {
    id: "options",
    name: "Options Protocols",
    icon: "📈",
    desc: "Opyn, Lyra, Hegic style",
  },
  {
    id: "vaults",
    name: "Vaults / Yield",
    icon: "🔒",
    desc: "ERC-4626 vaults, Yearn style",
  },
  {
    id: "bridges",
    name: "Bridges / L2s",
    icon: "🌉",
    desc: "Cross-chain canonical bridges",
  },
  {
    id: "governance",
    name: "Governance / Voting",
    icon: "🗳️",
    desc: "On-chain voting delegation",
  },
];

const SEVERITY = {
  critical: { label: "Breaks", color: "#ef4444", bg: "#fef2f2" },
  hard: { label: "Hard", color: "#f97316", bg: "#fff7ed" },
  medium: { label: "Medium", color: "#eab308", bg: "#fefce8" },
  easy: { label: "Easy", color: "#22c55e", bg: "#f0fdf4" },
  na: { label: "N/A", color: "#94a3b8", bg: "#f8fafc" },
};

const GRID_DATA = {
  "split|amm_v2": {
    severity: "critical",
    problem: "Pool reserves become wrong. x*y=k breaks because one side's quantity changed but the pool's internal accounting didn't. Massive arbitrage opportunity drains LPs.",
    solution: "Token uses scaleFactor pattern so balanceOf() returns adjusted amounts. Pool needs sync() call post-action. Better: V4 hook pauses pool, adjusts reserves, resumes.",
    hooks: "beforeSwap hook to pause during action window. afterSwap hook for price sanity check.",
  },
  "split|amm_v3": {
    severity: "critical",
    problem: "Worse than V2: every concentrated liquidity position has hardcoded tick ranges. A split changes the price, making all positions out of range. Position NFTs become stale.",
    solution: "V4 hooks are key here. A corporateAction hook can: (1) pause the pool, (2) adjust tick spacing/ranges for all positions, (3) update price oracle. Requires position migration helper.",
    hooks: "beforeInitialize for registering action listener. beforeSwap/afterSwap for pause/resume. Custom hook for position range adjustment.",
  },
  "split|lending": {
    severity: "hard",
    problem: "Collateral quantity changes but value shouldn't. LTV ratios stay same but oracle price halves (for 2:1 split). If oracle updates before balance, instant mass liquidation risk.",
    solution: "Token notifies lending protocol of split via callback. Protocol updates internal accounting and oracle feed atomically. Manufactured dividend logic for borrowed shares.",
    hooks: "ICorporateActionReceiver.onSplit(ratio) callback. Protocol adjusts collateral factor and oracle in same tx.",
  },
  "split|perps": {
    severity: "critical",
    problem: "Funding rate, mark price, index price all reference the old per-unit price. Open positions would be instantly wrong. Liquidation cascades possible.",
    solution: "Perps protocol must adjust: contract multiplier, oracle feed, all open position sizes. Needs coordinated pause-adjust-resume with timelock.",
    hooks: "Oracle wrapper that detects split events and auto-adjusts. Position adjustment function callable by corporate action dispatcher.",
  },
  "split|options": {
    severity: "critical",
    problem: "Strike prices, contract multipliers, and greeks all invalid. In TradFi, the OCC adjusts all contracts — no equivalent exists on-chain.",
    solution: "Options protocol implements strike adjustment logic. For 2:1 split: strike halves, contracts double. Needs standardized adjustment oracle.",
    hooks: "onCorporateAction callback adjusts all open positions. New series minted with adjusted params.",
  },
  "split|vaults": {
    severity: "medium",
    problem: "ERC-4626 vaults track shares→assets ratio. If underlying rebases, vault's totalAssets() changes but share accounting may lag.",
    solution: "Vault's totalAssets() reads token.balanceOf() which auto-adjusts via scaleFactor. Minimal code change needed if token implements rebase correctly.",
    hooks: "Vault should implement asset change callback for internal cache invalidation.",
  },
  "split|bridges": {
    severity: "hard",
    problem: "Canonical bridge holds N tokens on L1, mints N on L2. After split, L1 has 2N but L2 still has N. Mismatch in backing.",
    solution: "Bridge contract implements ICorporateActionReceiver. On split event, sends message to L2 to mint additional tokens to mirror the action.",
    hooks: "Cross-chain message triggered by corporate action. L2 token contract must also support remote-triggered rebase.",
  },
  "split|governance": {
    severity: "easy",
    problem: "Voting power changes proportionally — each holder still has same % of total. Minimal direct impact unless vote snapshots are mid-action.",
    solution: "Governance snapshots should exclude the action window. Token's voting power reads through scaleFactor automatically.",
    hooks: "Snapshot mechanism should check for pending corporate actions and defer if needed.",
  },
  "cash_div|amm_v2": {
    severity: "hard",
    problem: "Pool contract is holder of record. Dividend goes to pool, not to LPs. No mechanism to distribute pro-rata to liquidity providers.",
    solution: "Two options: (1) Beneficial ownership resolver that looks through pool to LPs. (2) Pool claims dividend, wraps into LP rewards. Option 2 is more practical with V4 hooks.",
    hooks: "Dividend claim hook that auto-distributes to LPs based on their share. Requires LP registry.",
  },
  "cash_div|amm_v3": {
    severity: "hard",
    problem: "Same as V2 but worse: positions are NFTs with different ranges. In-range LPs should get more? Or all LPs equally? No TradFi precedent for this.",
    solution: "V4 hook claims dividend for the pool. Distribution based on LP share of total liquidity (not just in-range). Hook manages claim and distribute cycle.",
    hooks: "afterDonate hook pattern. Custom dividend distributor hook that tracks LP shares.",
  },
  "cash_div|lending": {
    severity: "hard",
    problem: "Borrower deposited collateral. Dividend declared. In TradFi, securities lender owes borrower a 'manufactured dividend'. Who pays here?",
    solution: "Lending protocol must implement manufactured dividend logic. When dividend is claimed on collateral, protocol routes it to the depositor, not keeps it. Critical for fairness.",
    hooks: "onDividend(token, amount) callback. Protocol routes to original depositor. Debt token holder has no claim.",
  },
  "cash_div|perps": {
    severity: "medium",
    problem: "Perp tracks price. On ex-dividend date, price drops by dividend amount. This is expected and already reflected in funding rate theory.",
    solution: "Mostly self-correcting via price oracle. But index price must use ex-dividend price. May need one-time funding rate adjustment.",
    hooks: "Oracle detects ex-date price drop and flags it as non-liquidatable event.",
  },
  "cash_div|options": {
    severity: "medium",
    problem: "Option pricing models (Black-Scholes) account for dividends. But on-chain options often don't adjust for declared dividends.",
    solution: "Protocol should adjust implied forward price when dividend is declared. European options less affected than American.",
    hooks: "Dividend oracle feed into options pricing engine.",
  },
  "cash_div|vaults": {
    severity: "medium",
    problem: "Vault holds tokens, receives dividend. Must convert and add to vault's total assets or distribute separately.",
    solution: "Vault claims dividend (in stablecoin), adds to vault's asset pool or distributes to share holders. ERC-4626 totalAssets() must include unclaimed dividends.",
    hooks: "Vault implements claimDividend() that auto-compounds or distributes.",
  },
  "cash_div|bridges": {
    severity: "hard",
    problem: "Dividend paid on L1 to bridge contract. L2 token holders can't claim. Need cross-chain dividend relay.",
    solution: "Bridge claims on L1, sends cross-chain message with merkle root of L2 balances at record date. L2 users claim from a distributor contract.",
    hooks: "Cross-chain dividend relay with snapshot at record block.",
  },
  "cash_div|governance": {
    severity: "easy",
    problem: "No direct governance impact from cash dividends.",
    solution: "No action needed unless dividend is conditional on governance vote.",
    hooks: "None required.",
  },
  "stock_div|amm_v2": {
    severity: "critical",
    problem: "Same as split — additional tokens appear for holders but pool reserves don't update. Effectively a fractional split problem.",
    solution: "Identical to split handling. ScaleFactor adjusts, pool syncs.",
    hooks: "Same as split hooks.",
  },
  "stock_div|amm_v3": {
    severity: "critical",
    problem: "Same as split for concentrated liquidity. Tick ranges affected.",
    solution: "Same as split — V4 hook adjusts positions.",
    hooks: "Same as split hooks.",
  },
  "stock_div|lending": {
    severity: "hard",
    problem: "Same as split for collateral. Plus manufactured dividend issue if shares are lent out.",
    solution: "Combination of split + cash dividend handling.",
    hooks: "onStockDividend(ratio) combines split and dividend callbacks.",
  },
  "stock_div|perps": {
    severity: "critical",
    problem: "Same as split for derivatives.",
    solution: "Same as split — adjust contract multiplier and oracle.",
    hooks: "Same as split hooks.",
  },
  "stock_div|options": {
    severity: "critical",
    problem: "Same as split — strike and multiplier adjustment.",
    solution: "Same as split.",
    hooks: "Same as split hooks.",
  },
  "stock_div|vaults": {
    severity: "medium",
    problem: "Same as split — vault totalAssets auto-adjusts if token rebases correctly.",
    solution: "Same as split.",
    hooks: "Same as split hooks.",
  },
  "stock_div|bridges": {
    severity: "hard",
    problem: "Same as split — L1/L2 quantity mismatch.",
    solution: "Same as split — cross-chain rebase relay.",
    hooks: "Same as split hooks.",
  },
  "stock_div|governance": {
    severity: "easy",
    problem: "Same as split — proportional, no impact.",
    solution: "Same as split.",
    hooks: "None.",
  },
  "spinoff|amm_v2": {
    severity: "critical",
    problem: "Pool holds parent token. New child token must be distributed to the pool (or its LPs). Pool can't hold two different tokens unless it's a new pair.",
    solution: "Extremely hard. Best approach: (1) snapshot LP positions, (2) new child token airdropped to LPs directly, bypassing pool. Pool's parent token value drops by spinoff value.",
    hooks: "Requires beneficial ownership resolver. Airdrop to LPs based on snapshot.",
  },
  "spinoff|amm_v3": {
    severity: "critical",
    problem: "Same as V2 but with NFT positions. Each position needs pro-rata child token allocation.",
    solution: "V4 hook snapshots all position NFTs, calculates pro-rata child token, enables LP claims from a distributor.",
    hooks: "Custom spinoff distributor hook with position-aware allocation.",
  },
  "spinoff|lending": {
    severity: "critical",
    problem: "Collateral is parent token. Post-spinoff, collateral value drops. Child token belongs to depositor. Protocol must handle two-token outcome.",
    solution: "Protocol receives child tokens for deposited collateral. Creates a claimable balance for depositors. Adjusts oracle for parent's reduced value. Must handle for borrowed shares too.",
    hooks: "onSpinoff(childToken, ratio) callback. Protocol creates claim mapping and adjusts collateral values.",
  },
  "spinoff|perps": {
    severity: "critical",
    problem: "Perp references parent price. Post-spinoff, parent price drops. Positions could be liquidated unless adjusted.",
    solution: "Index price must be adjusted to parent-only value. Open positions may need to spawn parallel positions on child token's perp (if one exists).",
    hooks: "Oracle adjustment + optional basket perp during transition period.",
  },
  "spinoff|options": {
    severity: "critical",
    problem: "In TradFi, OCC creates adjustment: options on parent become options on a basket of parent + child. No on-chain equivalent.",
    solution: "Options contracts must support 'basket delivery'. Strike stays same, but delivery includes both parent + child at defined ratio.",
    hooks: "Complex — requires basket settlement logic in options protocol.",
  },
  "spinoff|vaults": {
    severity: "hard",
    problem: "Vault holds parent. Receives child tokens. Must account for both or swap child for parent.",
    solution: "Vault claims child tokens. Strategy can either (a) hold both, (b) sell child for parent, or (c) distribute child to vault shareholders.",
    hooks: "Vault strategy layer handles spinoff asset management.",
  },
  "spinoff|bridges": {
    severity: "critical",
    problem: "Bridge holds parent on L1. Child tokens arrive. Bridge has no mechanism to mint a new child token on L2.",
    solution: "Bridge must support dynamic token registration. On spinoff event, register new child token and distribute to L2 holders based on L2 balance snapshot.",
    hooks: "Dynamic token registration + cross-chain airdrop based on snapshot.",
  },
  "spinoff|governance": {
    severity: "hard",
    problem: "Voting rights may split. Parent governance changes. New child governance created. Holders in DeFi protocols may lose governance rights in either.",
    solution: "Governance delegation must be updated. Token standard includes governance split event.",
    hooks: "Governance migration event with delegation transfer.",
  },
  "merger|amm_v2": {
    severity: "critical",
    problem: "Token B ceases to exist, converts to Token A. Any pool with Token B is now dead. Liquidity must be migrated.",
    solution: "Phased approach: (1) freeze Token B transfers, (2) LP withdrawal window, (3) convert Token B → A, (4) new pool with Token A. Timelock essential.",
    hooks: "Freeze hook → migration helper contract → new pool creation.",
  },
  "merger|amm_v3": {
    severity: "critical",
    problem: "Same as V2 but concentrated positions must be migrated individually.",
    solution: "V4 hook manages position migration. Each NFT position converted to equivalent in new token pair.",
    hooks: "Position migration hook with automatic conversion.",
  },
  "merger|lending": {
    severity: "critical",
    problem: "Token B collateral must convert to Token A. All debt positions, liquidation thresholds, and oracles must change atomically.",
    solution: "Lending protocol implements token migration: (1) freeze Token B market, (2) convert all positions at merger ratio, (3) enable Token A market with converted positions.",
    hooks: "onMerger(newToken, ratio) callback. Atomic position migration.",
  },
  "merger|perps": {
    severity: "critical",
    problem: "Perp on Token B must close or convert. All positions settle or migrate.",
    solution: "Protocol force-settles Token B perp at merger price, optionally opens equivalent Token A positions.",
    hooks: "Force settlement + optional position migration.",
  },
  "merger|options": {
    severity: "critical",
    problem: "All Token B options must convert to Token A options at adjusted terms.",
    solution: "Adjust strike by merger ratio. Change deliverable to Token A. May require force exercise of deep-ITM options.",
    hooks: "Full options chain migration with adjusted terms.",
  },
  "merger|vaults": {
    severity: "hard",
    problem: "Vault holding Token B must convert entire position to Token A.",
    solution: "Vault executes conversion via token's convert() function. Updates strategy and asset tracking.",
    hooks: "Vault conversion function triggered by merger event.",
  },
  "merger|bridges": {
    severity: "critical",
    problem: "Token B on L2 must cease and convert to Token A. Bridge must coordinate cross-chain token swap.",
    solution: "Bridge freezes Token B on L2, burns it, and mints Token A equivalent (if Token A exists on L2) or bridges Token A from L1.",
    hooks: "Cross-chain token conversion relay.",
  },
  "merger|governance": {
    severity: "hard",
    problem: "Token B governance ends. Holders must transition to Token A governance. Voting power recalculated.",
    solution: "Governance migration with voting power conversion at merger ratio.",
    hooks: "Governance migration event.",
  },
  "rights|amm_v2": {
    severity: "medium",
    problem: "Pool holds tokens but can't exercise rights. Rights belong to beneficial owners (LPs).",
    solution: "Rights issued as separate ERC-20. Distributed to LPs via beneficial ownership resolver. Pool itself doesn't exercise.",
    hooks: "Rights distribution via LP snapshot.",
  },
  "rights|amm_v3": {
    severity: "medium",
    problem: "Same as V2 — rights must go to position holders, not pool.",
    solution: "V4 hook distributes rights tokens to position NFT holders.",
    hooks: "Rights distribution hook with position awareness.",
  },
  "rights|lending": {
    severity: "hard",
    problem: "Who gets rights — depositor or protocol? If shares are borrowed, who exercises?",
    solution: "Rights go to original depositor (like manufactured dividends). Borrower has no claim unless explicitly agreed.",
    hooks: "onRightsIssue callback routes rights to depositor.",
  },
  "rights|perps": {
    severity: "easy",
    problem: "Perp holders don't own underlying — no rights apply directly. Price adjustment may be needed.",
    solution: "Index price may need adjustment for rights value. Theoretical ex-rights price calculation.",
    hooks: "Oracle adjustment for ex-rights pricing.",
  },
  "rights|options": {
    severity: "medium",
    problem: "Rights have value — options strike/multiplier may need adjustment depending on rights value.",
    solution: "If rights are significant (>5% of stock value), adjust strikes. Otherwise, no action.",
    hooks: "Conditional adjustment based on rights value.",
  },
  "rights|vaults": {
    severity: "medium",
    problem: "Vault receives rights. Must decide: exercise, sell, or distribute to shareholders.",
    solution: "Vault strategy decides. Most likely: exercise using vault cash, or sell rights and add proceeds to vault.",
    hooks: "Strategy callback for rights decision.",
  },
  "rights|bridges": {
    severity: "medium",
    problem: "Rights issued on L1. Must relay to L2 holders.",
    solution: "Rights token bridged separately or converted to cash equivalent and distributed on L2.",
    hooks: "Cross-chain rights relay or cash settlement.",
  },
  "rights|governance": {
    severity: "easy",
    problem: "Rights don't directly affect governance until exercised.",
    solution: "No immediate action. New shares from exercised rights gain voting power on mint.",
    hooks: "None until exercise.",
  },
  "tender|amm_v2": {
    severity: "medium",
    problem: "Pool can't tender shares. LPs must withdraw to participate.",
    solution: "Inform LPs of tender via event. Provide withdrawal-tender-redeposit helper contract.",
    hooks: "Notification event + helper contract.",
  },
  "tender|amm_v3": {
    severity: "medium",
    problem: "Same as V2. Position holders must exit to tender.",
    solution: "V4 hook can automate: withdraw → tender → redeposit remaining.",
    hooks: "Auto-tender hook for willing LPs.",
  },
  "tender|lending": {
    severity: "medium",
    problem: "Depositors may want to tender. Must withdraw collateral first (may require repaying loans).",
    solution: "Protocol provides tender-aware withdrawal. Flash loan to repay debt, withdraw collateral, tender, redeposit remainder.",
    hooks: "Tender helper with flash loan integration.",
  },
  "tender|perps": {
    severity: "easy",
    problem: "No direct impact on perps. Price may rise toward tender price.",
    solution: "No protocol change needed. Market dynamics handle this.",
    hooks: "None.",
  },
  "tender|options": {
    severity: "easy",
    problem: "Option pricing may be capped at tender price for calls. Limited impact.",
    solution: "Implied vol adjustment. No structural change.",
    hooks: "None required.",
  },
  "tender|vaults": {
    severity: "medium",
    problem: "Vault must decide whether to tender its holdings.",
    solution: "Governance/strategy decision. Auto-tender if price > market, hold if below.",
    hooks: "Strategy callback for tender decision.",
  },
  "tender|bridges": {
    severity: "easy",
    problem: "Tender on L1 only. L2 holders must bridge back to participate.",
    solution: "Notification on L2. Bridge-back helper for willing participants.",
    hooks: "L2 notification event.",
  },
  "tender|governance": {
    severity: "easy",
    problem: "Reduced supply post-buyback increases remaining holders' voting power.",
    solution: "Auto-adjusts with supply change. No action needed.",
    hooks: "None.",
  },
  "name_change|amm_v2": {
    severity: "easy",
    problem: "Pool references token address, not name. No functional impact.",
    solution: "Token updates name()/symbol() returns. UI updates. No pool changes.",
    hooks: "Event emission for UI indexers.",
  },
  "name_change|amm_v3": {
    severity: "easy",
    problem: "Same as V2.",
    solution: "Same as V2.",
    hooks: "Event emission.",
  },
  "name_change|lending": {
    severity: "easy",
    problem: "No impact on protocol logic.",
    solution: "UI update via event.",
    hooks: "MetadataChanged event.",
  },
  "name_change|perps": {
    severity: "easy",
    problem: "Market name may need updating.",
    solution: "Oracle and market metadata update.",
    hooks: "MetadataChanged event.",
  },
  "name_change|options": {
    severity: "easy",
    problem: "Option series naming may need update.",
    solution: "Metadata update only.",
    hooks: "MetadataChanged event.",
  },
  "name_change|vaults": {
    severity: "easy",
    problem: "No functional impact.",
    solution: "UI update.",
    hooks: "MetadataChanged event.",
  },
  "name_change|bridges": {
    severity: "easy",
    problem: "L2 token metadata should match L1.",
    solution: "Cross-chain metadata sync message.",
    hooks: "Metadata relay.",
  },
  "name_change|governance": {
    severity: "easy",
    problem: "No impact.",
    solution: "No action needed.",
    hooks: "None.",
  },
};

const RESEARCH_PHASES = [
  {
    phase: 1,
    title: "Token Standard Core Design",
    duration: "Weeks 1-3",
    color: "#6366f1",
    tasks: [
      "Design the scaleFactor/rebase internal accounting model",
      "Define ICorporateActionReceiver interface (the monolith interface DeFi protocols implement)",
      "Design the corporate action module dispatcher (modular execution layer)",
      "Build the issuer authority model with role-based access + timelocks",
      "Define the corporate action lifecycle state machine (announce → prepare → execute → settle)",
      "Write EIP-style specification document",
    ],
  },
  {
    phase: 2,
    title: "DeFi Integration Interfaces",
    duration: "Weeks 3-5",
    color: "#8b5cf6",
    tasks: [
      "Design AMM integration layer — focus on UniV4 hooks for split/rebase handling",
      "Design lending protocol integration — manufactured dividends, collateral adjustment",
      "Design derivatives integration — oracle wrappers, position adjustment logic",
      "Design vault (ERC-4626) integration — totalAssets adjustment patterns",
      "Design bridge integration — cross-chain corporate action relay protocol",
      "Design beneficial ownership resolver — look-through for LPs in pools",
    ],
  },
  {
    phase: 3,
    title: "Corporate Action Modules",
    duration: "Weeks 5-8",
    color: "#a855f7",
    tasks: [
      "Implement SplitModule — scaleFactor adjustment + DeFi notifications",
      "Implement DividendModule — snapshot, claim, cross-protocol distribution",
      "Implement MergerModule — token conversion, position migration, lifecycle management",
      "Implement SpinoffModule — child token creation, airdrop, governance split",
      "Implement RightsModule — rights token issuance, election framework, deadlines",
      "Implement TenderModule — buyback coordination, helper contracts",
    ],
  },
  {
    phase: 4,
    title: "Testing & Security",
    duration: "Weeks 8-12",
    color: "#c084fc",
    tasks: [
      "Invariant testing — ensure no value leakage across all corporate actions",
      "Integration tests with forked Uniswap V4, Aave V3, and ERC-4626 vaults",
      "Timelock attack vectors — front-running corporate actions",
      "Cross-chain consistency testing with bridge protocols",
      "Gas optimization — minimize cost of corporate action execution",
      "Formal verification of critical paths (split, merger, dividend distribution)",
    ],
  },
];

const KEY_FINDINGS = [
  {
    title: "ERC-1400 / ERC-3643 gap",
    body: "Existing security token standards focus on compliance (KYC, transfer restrictions) but have zero infrastructure for corporate actions. ERC-3643 mentions corporate actions in passing but delegates to external contracts with no standard interface. This is the gap we fill.",
  },
  {
    title: "UniV4 hooks are a game-changer",
    body: "V4's hook architecture (beforeSwap, afterSwap, beforeInitialize, etc.) with the singleton PoolManager means we can build a corporate action hook that pauses pools, adjusts reserves, and resumes — all within the protocol. This wasn't possible with V2/V3's isolated pool contracts.",
  },
  {
    title: "Rebasing pattern is necessary but insufficient",
    body: "Aave's aToken and Compound's cToken prove rebasing works for interest accrual. But corporate actions need more: notifications to external contracts, timelocked execution, and beneficial ownership resolution. Pure rebase doesn't solve AMM pool breakage or cross-chain propagation.",
  },
  {
    title: "Beneficial ownership is the hardest problem",
    body: "When tokens sit in AMM pools, lending protocols, or vaults, the 'holder of record' is a contract — not the end user. Dividends, rights, and spin-offs need to reach beneficial owners. This requires a look-through mechanism that no current standard provides.",
  },
  {
    title: "Timelocks are non-negotiable",
    body: "Without timelocked corporate actions, an attacker (or compromised issuer key) could execute a hostile split/merger instantly, draining AMM pools and liquidating lending positions before anyone can react. Every action needs announce → prepare → execute with minimum delays.",
  },
];

export default function CorporateActionsResearch() {
  const [selectedAction, setSelectedAction] = useState(null);
  const [selectedProtocol, setSelectedProtocol] = useState(null);
  const [activeTab, setActiveTab] = useState("grid");
  const [expandedPhase, setExpandedPhase] = useState(0);

  const selectedCell = selectedAction && selectedProtocol ? GRID_DATA[`${selectedAction}|${selectedProtocol}`] : null;

  const getSeverityCounts = () => {
    const counts = { critical: 0, hard: 0, medium: 0, easy: 0, na: 0 };
    Object.values(GRID_DATA).forEach((cell) => {
      counts[cell.severity]++;
    });
    return counts;
  };

  const counts = getSeverityCounts();

  return (
    <div style={{
      fontFamily: "'IBM Plex Mono', 'JetBrains Mono', monospace",
      background: "#0a0a0f",
      color: "#e2e8f0",
      minHeight: "100vh",
      padding: "24px",
    }}>
      <link href="https://fonts.googleapis.com/css2?family=IBM+Plex+Mono:wght@300;400;500;600;700&family=Space+Grotesk:wght@400;500;600;700&display=swap" rel="stylesheet" />

      {/* Header */}
      <div style={{ marginBottom: 32, borderBottom: "1px solid #1e293b", paddingBottom: 24 }}>
        <div style={{ display: "flex", alignItems: "baseline", gap: 12, marginBottom: 8 }}>
          <h1 style={{
            fontFamily: "'Space Grotesk', sans-serif",
            fontSize: 28,
            fontWeight: 700,
            color: "#f8fafc",
            margin: 0,
            letterSpacing: "-0.02em",
          }}>
            ERC-CA: Corporate Actions Token Standard
          </h1>
          <span style={{
            fontSize: 11,
            color: "#6366f1",
            background: "#6366f120",
            padding: "2px 8px",
            borderRadius: 4,
            fontWeight: 600,
          }}>RESEARCH PHASE</span>
        </div>
        <p style={{ color: "#64748b", fontSize: 13, margin: 0, maxWidth: 700, lineHeight: 1.6 }}>
          A new token standard enabling tokenized equities to handle corporate actions across DeFi protocols.
          Standard interface (monolith) for DeFi integrations · Modular execution for issuers · Timelocked governance.
        </p>
      </div>

      {/* Tab Navigation */}
      <div style={{ display: "flex", gap: 2, marginBottom: 24 }}>
        {[
          { id: "grid", label: "Action × Protocol Grid" },
          { id: "findings", label: "Research Findings" },
          { id: "plan", label: "Research Plan" },
          { id: "architecture", label: "Architecture" },
        ].map((tab) => (
          <button
            key={tab.id}
            onClick={() => setActiveTab(tab.id)}
            style={{
              padding: "8px 16px",
              fontSize: 12,
              fontWeight: 600,
              fontFamily: "'IBM Plex Mono', monospace",
              background: activeTab === tab.id ? "#6366f1" : "#1e1e2e",
              color: activeTab === tab.id ? "#fff" : "#94a3b8",
              border: "1px solid",
              borderColor: activeTab === tab.id ? "#6366f1" : "#2d2d3d",
              borderRadius: 4,
              cursor: "pointer",
              transition: "all 0.15s",
            }}
          >
            {tab.label}
          </button>
        ))}
      </div>

      {/* GRID TAB */}
      {activeTab === "grid" && (
        <div>
          {/* Severity Legend */}
          <div style={{ display: "flex", gap: 16, marginBottom: 16, alignItems: "center" }}>
            <span style={{ fontSize: 11, color: "#64748b" }}>SEVERITY:</span>
            {Object.entries(SEVERITY).filter(([k]) => k !== "na").map(([key, val]) => (
              <div key={key} style={{ display: "flex", alignItems: "center", gap: 6 }}>
                <div style={{
                  width: 10, height: 10, borderRadius: 2,
                  background: val.color,
                }} />
                <span style={{ fontSize: 11, color: "#94a3b8" }}>
                  {val.label} ({counts[key]})
                </span>
              </div>
            ))}
          </div>

          {/* Grid */}
          <div style={{ overflowX: "auto" }}>
            <table style={{ borderCollapse: "collapse", width: "100%", fontSize: 11 }}>
              <thead>
                <tr>
                  <th style={{
                    padding: "8px 12px", textAlign: "left", color: "#64748b",
                    borderBottom: "1px solid #1e293b", fontWeight: 600,
                    position: "sticky", left: 0, background: "#0a0a0f", zIndex: 2,
                    minWidth: 180,
                  }}>
                    CORP ACTION ↓ &nbsp;|&nbsp; DEFI →
                  </th>
                  {DEFI_CATS.map((cat) => (
                    <th
                      key={cat.id}
                      onClick={() => setSelectedProtocol(selectedProtocol === cat.id ? null : cat.id)}
                      style={{
                        padding: "8px 6px", textAlign: "center",
                        borderBottom: "1px solid #1e293b",
                        color: selectedProtocol === cat.id ? "#f8fafc" : "#94a3b8",
                        background: selectedProtocol === cat.id ? "#1e1e2e" : "transparent",
                        cursor: "pointer", fontWeight: 500, minWidth: 90,
                        transition: "all 0.15s",
                      }}
                    >
                      <div>{cat.icon}</div>
                      <div style={{ fontSize: 10, marginTop: 2 }}>{cat.name}</div>
                    </th>
                  ))}
                </tr>
              </thead>
              <tbody>
                {CORP_ACTIONS.map((action) => (
                  <tr key={action.id}>
                    <td
                      onClick={() => setSelectedAction(selectedAction === action.id ? null : action.id)}
                      style={{
                        padding: "10px 12px",
                        borderBottom: "1px solid #111827",
                        position: "sticky", left: 0, background: "#0a0a0f", zIndex: 1,
                        cursor: "pointer",
                        color: selectedAction === action.id ? "#f8fafc" : "#cbd5e1",
                        fontWeight: selectedAction === action.id ? 600 : 400,
                        transition: "all 0.15s",
                      }}
                    >
                      <span style={{ marginRight: 6 }}>{action.icon}</span>
                      {action.name}
                    </td>
                    {DEFI_CATS.map((cat) => {
                      const cell = GRID_DATA[`${action.id}|${cat.id}`];
                      if (!cell) return <td key={cat.id} />;
                      const sev = SEVERITY[cell.severity];
                      const isSelected = selectedAction === action.id && selectedProtocol === cat.id;
                      return (
                        <td
                          key={cat.id}
                          onClick={() => {
                            setSelectedAction(action.id);
                            setSelectedProtocol(cat.id);
                          }}
                          style={{
                            padding: "6px 4px",
                            borderBottom: "1px solid #111827",
                            textAlign: "center",
                            cursor: "pointer",
                            background: isSelected ? "#1e1e2e" : "transparent",
                            transition: "all 0.15s",
                          }}
                        >
                          <div style={{
                            display: "inline-block",
                            padding: "3px 8px",
                            borderRadius: 3,
                            fontSize: 10,
                            fontWeight: 600,
                            color: sev.color,
                            background: `${sev.color}15`,
                            border: `1px solid ${sev.color}30`,
                          }}>
                            {sev.label}
                          </div>
                        </td>
                      );
                    })}
                  </tr>
                ))}
              </tbody>
            </table>
          </div>

          {/* Detail Panel */}
          {selectedCell && (
            <div style={{
              marginTop: 24,
              background: "#111827",
              border: "1px solid #1e293b",
              borderRadius: 8,
              padding: 20,
            }}>
              <div style={{ display: "flex", justifyContent: "space-between", alignItems: "center", marginBottom: 16 }}>
                <div>
                  <span style={{ fontSize: 12, color: "#6366f1", fontWeight: 600 }}>
                    {CORP_ACTIONS.find((a) => a.id === selectedAction)?.icon}{" "}
                    {CORP_ACTIONS.find((a) => a.id === selectedAction)?.name}
                  </span>
                  <span style={{ color: "#475569", margin: "0 8px" }}>×</span>
                  <span style={{ fontSize: 12, color: "#8b5cf6", fontWeight: 600 }}>
                    {DEFI_CATS.find((c) => c.id === selectedProtocol)?.icon}{" "}
                    {DEFI_CATS.find((c) => c.id === selectedProtocol)?.name}
                  </span>
                </div>
                <div style={{
                  padding: "3px 10px", borderRadius: 4, fontSize: 11, fontWeight: 600,
                  color: SEVERITY[selectedCell.severity].color,
                  background: `${SEVERITY[selectedCell.severity].color}20`,
                  border: `1px solid ${SEVERITY[selectedCell.severity].color}40`,
                }}>
                  {SEVERITY[selectedCell.severity].label}
                </div>
              </div>
              <div style={{ display: "grid", gap: 16 }}>
                <div>
                  <div style={{ fontSize: 10, fontWeight: 600, color: "#ef4444", marginBottom: 4, textTransform: "uppercase", letterSpacing: "0.05em" }}>Problem</div>
                  <div style={{ fontSize: 12, color: "#cbd5e1", lineHeight: 1.6 }}>{selectedCell.problem}</div>
                </div>
                <div>
                  <div style={{ fontSize: 10, fontWeight: 600, color: "#22c55e", marginBottom: 4, textTransform: "uppercase", letterSpacing: "0.05em" }}>Solution</div>
                  <div style={{ fontSize: 12, color: "#cbd5e1", lineHeight: 1.6 }}>{selectedCell.solution}</div>
                </div>
                <div>
                  <div style={{ fontSize: 10, fontWeight: 600, color: "#6366f1", marginBottom: 4, textTransform: "uppercase", letterSpacing: "0.05em" }}>Hooks / Integration Points</div>
                  <div style={{ fontSize: 12, color: "#cbd5e1", lineHeight: 1.6 }}>{selectedCell.hooks}</div>
                </div>
              </div>
            </div>
          )}
        </div>
      )}

      {/* FINDINGS TAB */}
      {activeTab === "findings" && (
        <div style={{ display: "grid", gap: 16, maxWidth: 800 }}>
          <h2 style={{ fontFamily: "'Space Grotesk', sans-serif", fontSize: 20, fontWeight: 600, margin: 0, color: "#f8fafc" }}>
            Key Research Findings
          </h2>
          {KEY_FINDINGS.map((finding, i) => (
            <div key={i} style={{
              background: "#111827",
              border: "1px solid #1e293b",
              borderRadius: 8,
              padding: 20,
              borderLeft: "3px solid #6366f1",
            }}>
              <h3 style={{
                fontFamily: "'Space Grotesk', sans-serif",
                fontSize: 14, fontWeight: 600, color: "#f8fafc",
                margin: "0 0 8px 0",
              }}>
                {finding.title}
              </h3>
              <p style={{ fontSize: 12, color: "#94a3b8", margin: 0, lineHeight: 1.7 }}>
                {finding.body}
              </p>
            </div>
          ))}

          <div style={{
            background: "#111827",
            border: "1px solid #1e293b",
            borderRadius: 8,
            padding: 20,
            marginTop: 8,
          }}>
            <h3 style={{ fontFamily: "'Space Grotesk', sans-serif", fontSize: 14, fontWeight: 600, color: "#f8fafc", margin: "0 0 12px 0" }}>
              Existing Standards Comparison
            </h3>
            <table style={{ width: "100%", fontSize: 11, borderCollapse: "collapse" }}>
              <thead>
                <tr style={{ borderBottom: "1px solid #1e293b" }}>
                  <th style={{ textAlign: "left", padding: "8px 0", color: "#64748b" }}>Feature</th>
                  <th style={{ textAlign: "center", padding: "8px 0", color: "#64748b" }}>ERC-20</th>
                  <th style={{ textAlign: "center", padding: "8px 0", color: "#64748b" }}>ERC-1400</th>
                  <th style={{ textAlign: "center", padding: "8px 0", color: "#64748b" }}>ERC-3643</th>
                  <th style={{ textAlign: "center", padding: "8px 0", color: "#6366f1", fontWeight: 700 }}>ERC-CA (Ours)</th>
                </tr>
              </thead>
              <tbody>
                {[
                  ["Transfer restrictions", "❌", "✅", "✅", "✅"],
                  ["KYC/AML compliance", "❌", "✅", "✅", "✅"],
                  ["Stock splits / rebasing", "❌", "❌", "❌", "✅"],
                  ["Dividend distribution", "❌", "❌", "⚠️ External", "✅"],
                  ["Merger / conversion", "❌", "❌", "❌", "✅"],
                  ["DeFi protocol callbacks", "❌", "❌", "❌", "✅"],
                  ["Beneficial ownership", "❌", "❌", "❌", "✅"],
                  ["Cross-chain propagation", "❌", "❌", "❌", "✅"],
                  ["Timelocked actions", "❌", "❌", "❌", "✅"],
                  ["UniV4 hook compatible", "N/A", "N/A", "N/A", "✅"],
                ].map(([feature, ...vals], i) => (
                  <tr key={i} style={{ borderBottom: "1px solid #111827" }}>
                    <td style={{ padding: "6px 0", color: "#cbd5e1" }}>{feature}</td>
                    {vals.map((v, j) => (
                      <td key={j} style={{ textAlign: "center", padding: "6px 0" }}>{v}</td>
                    ))}
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        </div>
      )}

      {/* PLAN TAB */}
      {activeTab === "plan" && (
        <div style={{ maxWidth: 800 }}>
          <h2 style={{ fontFamily: "'Space Grotesk', sans-serif", fontSize: 20, fontWeight: 600, margin: "0 0 20px 0", color: "#f8fafc" }}>
            Research & Development Plan
          </h2>
          <div style={{ display: "grid", gap: 12 }}>
            {RESEARCH_PHASES.map((phase, i) => (
              <div key={i} style={{
                background: "#111827",
                border: "1px solid #1e293b",
                borderRadius: 8,
                overflow: "hidden",
              }}>
                <div
                  onClick={() => setExpandedPhase(expandedPhase === i ? -1 : i)}
                  style={{
                    padding: "16px 20px",
                    cursor: "pointer",
                    display: "flex",
                    justifyContent: "space-between",
                    alignItems: "center",
                    borderLeft: `3px solid ${phase.color}`,
                  }}
                >
                  <div>
                    <span style={{
                      fontSize: 10, fontWeight: 700, color: phase.color,
                      textTransform: "uppercase", letterSpacing: "0.08em",
                    }}>
                      Phase {phase.phase}
                    </span>
                    <h3 style={{
                      fontFamily: "'Space Grotesk', sans-serif",
                      fontSize: 15, fontWeight: 600, color: "#f8fafc",
                      margin: "4px 0 0 0",
                    }}>
                      {phase.title}
                    </h3>
                  </div>
                  <div style={{ display: "flex", alignItems: "center", gap: 12 }}>
                    <span style={{
                      fontSize: 11, color: "#64748b",
                      background: "#1e1e2e", padding: "3px 10px", borderRadius: 4,
                    }}>
                      {phase.duration}
                    </span>
                    <span style={{
                      color: "#64748b", fontSize: 14,
                      transform: expandedPhase === i ? "rotate(180deg)" : "rotate(0deg)",
                      transition: "transform 0.2s",
                    }}>▼</span>
                  </div>
                </div>
                {expandedPhase === i && (
                  <div style={{
                    padding: "0 20px 16px 23px",
                    borderLeft: `3px solid ${phase.color}`,
                  }}>
                    <div style={{ display: "grid", gap: 8 }}>
                      {phase.tasks.map((task, j) => (
                        <div key={j} style={{
                          display: "flex", alignItems: "flex-start", gap: 8,
                          fontSize: 12, color: "#94a3b8", lineHeight: 1.5,
                        }}>
                          <span style={{
                            color: phase.color, fontSize: 8, marginTop: 5,
                            flexShrink: 0,
                          }}>●</span>
                          {task}
                        </div>
                      ))}
                    </div>
                  </div>
                )}
              </div>
            ))}
          </div>
        </div>
      )}

      {/* ARCHITECTURE TAB */}
      {activeTab === "architecture" && (
        <div style={{ maxWidth: 800 }}>
          <h2 style={{ fontFamily: "'Space Grotesk', sans-serif", fontSize: 20, fontWeight: 600, margin: "0 0 20px 0", color: "#f8fafc" }}>
            Proposed Architecture
          </h2>

          <div style={{
            background: "#111827",
            border: "1px solid #1e293b",
            borderRadius: 8,
            padding: 24,
            marginBottom: 16,
          }}>
            <h3 style={{ fontFamily: "'Space Grotesk', sans-serif", fontSize: 14, fontWeight: 600, color: "#6366f1", margin: "0 0 16px 0" }}>
              Design Principle: Standard Interface, Modular Implementation
            </h3>
            <pre style={{
              fontSize: 11,
              color: "#94a3b8",
              background: "#0a0a0f",
              padding: 16,
              borderRadius: 6,
              overflow: "auto",
              border: "1px solid #1e293b",
              lineHeight: 1.7,
            }}>{`┌─────────────────────────────────────────────────────────┐
│                    DeFi Protocols                        │
│  ┌──────┐  ┌──────┐  ┌──────┐  ┌──────┐  ┌──────────┐  │
│  │AMM   │  │Lend  │  │Perps │  │Vaults│  │Bridges   │  │
│  │(V4   │  │(Aave │  │(GMX) │  │(4626)│  │(Canonical│  │
│  │Hooks)│  │/Comp)│  │      │  │      │  │  Bridge) │  │
│  └──┬───┘  └──┬───┘  └──┬───┘  └──┬───┘  └────┬─────┘  │
│     └─────────┴─────────┴─────────┴────────────┘        │
│                         │                                │
│          ┌──────────────▼──────────────┐                 │
│          │  ICorporateActionReceiver   │  ← MONOLITH     │
│          │  (Standard Interface)       │    INTERFACE     │
│          │                             │    All DeFi      │
│          │  onSplit(ratio)             │    implements    │
│          │  onDividend(token, amount)  │    this ONE      │
│          │  onMerger(newToken, ratio)  │    interface     │
│          │  onSpinoff(childToken)      │                  │
│          │  onRights(rightsToken)      │                  │
│          │  onMetadataChange()        │                  │
│          │  onFreeze() / onUnfreeze() │                  │
│          └──────────────▲──────────────┘                 │
│                         │                                │
└─────────────────────────┼────────────────────────────────┘
                          │
┌─────────────────────────┼────────────────────────────────┐
│                 ERC-CA Token Contract                     │
│  ┌──────────────────────┴──────────────────────┐         │
│  │        Corporate Action Dispatcher           │         │
│  │  - Timelock enforcement                      │         │
│  │  - Protocol registry (who to notify)         │         │
│  │  - Action lifecycle state machine            │         │
│  │  - Beneficial ownership resolver             │         │
│  └─────────┬───────┬───────┬───────┬───────────┘         │
│            │       │       │       │                      │
│  ┌─────┐ ┌─────┐ ┌─────┐ ┌─────┐ ┌─────┐  ← MODULAR    │
│  │Split│ │Divd │ │Merge│ │Spin │ │Right│    EXECUTION    │
│  │Mod  │ │Mod  │ │Mod  │ │Mod  │ │Mod  │    Issuer       │
│  └─────┘ └─────┘ └─────┘ └─────┘ └─────┘    deploys as   │
│                                               needed      │
│  ┌────────────────────────────────────────┐              │
│  │  Base: ERC-20 + scaleFactor rebase     │              │
│  │  + ERC-1400 compliance (partitions)    │              │
│  │  + ERC-3643 identity (ONCHAINID)       │              │
│  └────────────────────────────────────────┘              │
│                                                          │
│  ┌────────────────────────────────────────┐              │
│  │  Issuer Authority Layer                │              │
│  │  - Roles: Issuer, TransferAgent, Admin │              │
│  │  - Timelock: min 48h for critical      │              │
│  │  - Multisig: 2-of-3 for execution     │              │
│  └────────────────────────────────────────┘              │
└──────────────────────────────────────────────────────────┘`}</pre>
          </div>

          <div style={{ display: "grid", gap: 12 }}>
            {[
              {
                title: "Why standard interface + modular execution?",
                body: "DeFi protocols implement ONE interface (ICorporateActionReceiver) and never change it. The token side deploys action modules as needed. This means any DeFi protocol that integrates once is automatically compatible with future corporate action types — no upgrades needed on the DeFi side.",
              },
              {
                title: "How does the scaleFactor work?",
                body: "Internally, balances are stored as 'shares' (immutable). balanceOf() returns shares × scaleFactor. When a 2:1 split occurs, scaleFactor doubles. All external reads automatically see the new balance. This is the same pattern as Aave's aToken, but generalized for arbitrary corporate actions.",
              },
              {
                title: "How do timelocks prevent attacks?",
                body: "Every corporate action follows: ANNOUNCE (on-chain event, minimum 48h before execution) → PREPARE (protocols adjust, LPs can exit) → EXECUTE (action takes effect) → SETTLE (claims distributed). The minimum delay gives markets time to adjust and prevents flash-loan-style manipulation.",
              },
              {
                title: "What about UniV4 specifically?",
                body: "We build a CorporateActionHook that implements beforeSwap (to pause during action window), afterInitialize (to register the pool with the token's protocol registry), and custom hooks for reserve adjustment. The singleton PoolManager makes this tractable — one hook serves all pools of this token.",
              },
            ].map((item, i) => (
              <div key={i} style={{
                background: "#111827",
                border: "1px solid #1e293b",
                borderRadius: 8,
                padding: 16,
              }}>
                <h4 style={{ fontFamily: "'Space Grotesk', sans-serif", fontSize: 13, fontWeight: 600, color: "#f8fafc", margin: "0 0 8px 0" }}>
                  {item.title}
                </h4>
                <p style={{ fontSize: 12, color: "#94a3b8", margin: 0, lineHeight: 1.7 }}>
                  {item.body}
                </p>
              </div>
            ))}
          </div>
        </div>
      )}
    </div>
  );
}
