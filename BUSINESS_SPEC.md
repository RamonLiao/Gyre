# BUSINESS_SPEC — Three-Protocol Margin Loop Vault

**Track**: Sui Overflow 2026 · DeepBook & Prediction Markets
**Codename**: `MarginLoop` (a.k.a. **TriLoop Vault**)
**One-liner**: A tokenized vault that, in **one atomic PTB**, stakes USDsui in `iron_bank`, borrows dUSDC on `deepbook_margin`, and mints Predict ranges — turning Sui's three live DeFi primitives into a single leveraged yield product.

---

## 1. Executive Summary

Sui's marketing claim is **composability**: object model + Programmable Transaction Blocks (PTB) let multiple protocols be composed atomically without flash-loan callback contracts. Yet no shipped product visibly stacks **three** live mainnet protocols in one transaction. The HANDBOOK explicitly names this gap as the **"flagship Sui composability demo."**

**TriLoop Vault** is that demo, productized:
- LP deposits USDsui (Slush LST).
- Vault PTB: supply → `iron_bank` → borrow dUSDC on `deepbook_margin` → `predict::mint` ATM range → store position object.
- At expiry: `redeem_permissionless` → repay margin → return surplus to LP as yield.
- Auto-deleverage keeper enforces LTV against the **worst-case Predict payout** (not spot mark).

Net effect: **3–5× capital efficiency** vs. direct PLP supply, exposing LST staking yield + Predict range premia, with liquidation risk bounded by the option payoff floor — something only Sui's atomic PTB makes safe to implement.

---

## 2. Problem Statement

**For protocols**: DeepBook spot, `deepbook_margin`, `iron_bank`, and Predict are all live, but TVL flows to each silo separately. Composed strategies exist on EVM (Pendle×Aave, Gearbox×Curve) but require custom flash-loan adapters per pair. Sui ships PTB, yet nothing ships that uses it as the headline feature.

**For LPs**: Single-protocol yields on Sui are thin (USDsui staking ~4%, PLP ~8–15% but capacity-bounded). Leveraged composed yields exist on EVM at 15–40% but are inaccessible to Sui LPs without bridge risk.

**For judges**: The track explicitly rewards "Composition — Predict × `deepbook_margin` × `iron_bank` for yield/leverage/hedge stacks." Without a flagship submission, the track narrative is weaker.

**Root cause to attack**: there is no productized vault that (a) treats PTB atomicity as a first-class feature, (b) ties Predict's bounded payoff to a margin LTV formula, or (c) presents leveraged Predict yield as a one-click product.

---

## 3. Target Users & Personas

### Persona A — "Yumi the Yield Farmer" (Sui-native retail LP)
- Holds 5k–50k USD in USDsui / sSUI from Slush staking.
- Currently parks in `iron_bank` at 4–6% or PLP at 8–12%.
- Wants 15–25% APY without bridging or opening five wallets.
- Pain: hates manual looping; afraid of EVM-style liquidation surprise.
- Win: one deposit, one share token, transparent LTV gauge, leverage explained as "max loss = X%."

### Persona B — "Karim the Vault LP / DAO Treasurer"
- Manages 200k–2M for a small DAO / fund.
- Already allocating to Pendle PT loops, Ethena sUSDe, Aave looping on Arbitrum.
- Looking for **Sui beta** to capture early-protocol incentives and diversify chain risk.
- Pain: needs strategy doc, simulation backtest, audit story before allocating.
- Win: tokenized share = composable into his own portfolio dashboard, perf-fee transparency, governance over leverage cap.

### Persona C — "Sara the Structured Product Buyer" (later persona, v2)
- Wants packaged exposure: "leveraged range yield, capped downside."
- Doesn't understand `mint_range` but understands "12% target APY, max -8% drawdown."
- Pain: needs structured note wrapping. Met by v2 (sell vault shares as a fixed-tenor note).

---

## 4. Use Cases

### UC1 — Leveraged Range Yield (default strategy)
Yumi deposits 10k USDsui. PTB:
1. Supply 10k USDsui to `iron_bank` (collateral factor ~75%).
2. Borrow 7k dUSDC on `deepbook_margin`.
3. `predict::mint` ATM ±1σ range on 4-hour BTC oracle.
4. Mint vault share `vTriLoop`.

Outcome at expiry: BTC stays in range → full premium (~3% of notional) + LST yield on 10k → annualized ~22%. Out of range → partial loss bounded by range geometry; LTV stress-tested pre-trade.

### UC2 — Delta-Neutral PLP Boost
Vault variant: instead of `mint_range`, use the borrowed dUSDC for `predict::supply` (PLP). Net position = LST yield + leveraged PLP fees, hedged by buying tail binaries. Target APY ~18%, lower variance than UC1.

### UC3 — Strategist-Curated Vault
DAO treasurer (Karim) deposits 500k. Vault offers three sub-strategies (Conservative 2× / Balanced 3× / Aggressive 5×). Karim picks "Balanced", vault uses target-leverage rebalance keeper, exposes per-epoch attribution (LST / margin cost / Predict premium / fees).

### UC4 — Roll-Over Settlement (operational)
At expiry, `redeem_permissionless` keeper sweeps settled position → repays `deepbook_margin` debt → re-mints next range. LP never touches the loop; vault share NAV updates each cycle.

### UC5 — Emergency Deleverage
Oracle moves BTC near range edge → LTV monitor triggers partial unwind PTB: redeem position early (or hedge via DeepBook spot) → repay margin → mark down NAV. Liquidation is bounded because Predict payoff has a known floor, unlike spot collateral.

---

## 5. Market Analysis

### TAM / SAM / SOM
- **TAM** — Global leveraged DeFi vault / yield-bearing TVL adjacent to looping strategies: ~$22B (Aave V3+V4 $14.77B [defillama.com/protocol/aave], Ethena $5.80B [defillama.com/protocol/ethena], Pendle $1.60B [defillama.com/protocol/pendle], StakeDAO $0.16B, Gearbox $0.02B, Contango $0.01B) — DefiLlama 2026-05-26. Note: DefiLlama's TVL definition was updated 2026-04 to exclude circular/looped borrowing, so true gross leveraged exposure (Total Borrowed) is materially higher than TVL for Aave/Morpho-style venues. Sources: defillama.com per-protocol pages, Artemis Analytics, Portals DeFi Weekly 2026-05-26.
- **SAM** — Sui DeFi TVL addressable for leveraged products: $300–800M (Slush + DeepBook + iron_bank composite). Realistic 12-month capture: $30–80M.
- **SOM (hackathon → 6 months)**: $2–10M TVL — captured from (a) Slush stakers wanting more yield, (b) DeepBook traders idle capital, (c) early DAO allocations testing Sui beta.

### Competitive Table

| Protocol           | Chain | Strategy            | Leverage | Composability story        | Sui-native? |
|--------------------|-------|---------------------|----------|----------------------------|-------------|
| Pendle PT Loop     | ETH   | PT × Aave/Morpho    | 3–8×     | 2 protocols, callback      | No          |
| Ethena sUSDe       | ETH   | CEX basis           | ~1×      | CEX-dependent              | No          |
| Gearbox Leverage   | ETH   | Credit account      | up to 10×| Isolated margin            | No          |
| Contango           | Multi | Loop-as-perp        | 2–10×    | Aave/Morpho wrap           | No          |
| Stake DAO          | ETH   | Auto-compound       | 1–2×     | Curve+Convex               | No          |
| **TriLoop Vault**  | **Sui** | **LST + Margin + Predict** | **2–5×** | **3 protocols, single PTB** | **Yes**     |

No competitor combines a lending market, on-chain margin DEX, **and** a prediction/options primitive atomically. PTB makes it cheap to attempt; nobody on EVM can match without writing three callback adapters.

---

## 6. Differentiation — Why Sui

1. **Single-PTB atomicity, no flash-loan contract.** EVM equivalents need a deployed orchestrator contract; on Sui the vault module + a single client-side PTB compose all three protocols. Lower trust surface, lower audit cost.
2. **BalanceManager as shared collateral hub.** Funds remain inside DeepBook's `BalanceManager` across spot / margin / Predict — no inter-protocol `transfer` gas tax, no allowance bookkeeping.
3. **Bounded liquidation via Predict payoff floor.** Unlike spot collateral whose value can gap to zero, Predict ranges have a *known* worst-case payout at mint time. LTV can be computed against that floor, making leverage objectively safer.
4. **Object model = clean position accounting.** Each loop is one position object owned by the vault — no ERC-20 receipt-token confusion, no rebasing balance drift.
5. **Track-judge alignment.** HANDBOOK lists this strategy by name as flagship. Real-World 50% scores hard; Tech 20% maxes out.

---

## 7. Product Scope

### MVP (hackathon, 6 weeks)
- Move module: `vault::trilop` (deposit, withdraw, open_loop PTB helper, settle).
- Share token `vTriLoop` (one strategy, fixed 3× target leverage).
- Single-PTB open/close orchestrated client-side via TS SDK.
- Off-chain keeper: LTV monitor + auto-deleverage + `redeem_permissionless` on expiry.
- Frontend: deposit/withdraw, live position card, projected APY by strike width, LTV gauge.
- Demo script: 10k USDsui → open → fast-forward expiry → show repaid + NAV uptick.

### v1 (post-hackathon, 3 months)
- Multiple strategy slots (Conservative / Balanced / Aggressive).
- PLP variant (UC2).
- Strategy parameter governance (DAO multisig).
- Audit + bug bounty.
- Mainnet redeploy (once Predict mainnet ships).

### v2 (6–12 months)
- Structured note wrapper (fixed tenor, transferable).
- BTC-collateral variant (xBTC/sBTC instead of USDsui).
- Cross-strategy keeper netting (one PTB rolls 50 positions).
- Vault token (governance + fee share).

---

## 8. User Flow

```
[LP] deposit USDsui
   │
   ▼
[Vault] mint vTriLoop shares (1:1 NAV) ── show projected APY
   │
   ▼
[PTB-open] iron_bank.supply → deepbook_margin.borrow → predict.mint_range
   │
   ▼
[Position object] held by vault, indexed by epoch
   │
   ├──(LTV breach)──► [Keeper] partial deleverage PTB → NAV mark
   │
   ▼
[Expiry] predict.redeem_permissionless → deepbook_margin.repay → surplus → NAV up
   │
   ▼
[LP] burn vTriLoop → withdraw USDsui + yield
```

Frontend states: *Deposit · In-Loop · Settling · Withdrawable*. One-click everywhere.

---

## 9. Technical Architecture (no code)

- **DeepBook V3 spot** — for any FX leg (e.g. dUSDC → USDsui slippage hedge on unwind).
- **`deepbook_margin`** — borrow dUSDC against `BalanceManager` collateral; uses pool depth for liquidation, lower latency than third-party lender.
- **`iron_bank`** — supplies USDsui (Slush LST) as collateral; CF~75%; mints iUSDsui receipt held by vault object.
- **DeepBook Predict** — `predict::mint` for range positions; `PredictManager` per vault (not per user); `redeem_permissionless` for settlement.
- **PTB orchestration** — client-side TS builds one `Transaction` that chains: object pulls from vault → calls to three protocols → result objects deposited back. Single signature, atomic revert.
- **Vault Move module** — holds the master `BalanceManager`, `PredictManager`, and iron_bank receipt objects. Exposes `deposit`, `withdraw`, internal `mark_nav`. Loop orchestration is **client-side** (PTB), not in Move — keeps Move surface auditable.
- **Keeper service (Node/Rust)** — subscribes to `oracle::OracleSVIUpdated`, recomputes LTV vs. range payoff floor, submits deleverage / redeem PTBs.
- **Oracle** — Predict's native BTC oracle (sub-hour); cross-checked vs. Pyth on `iron_bank` collateral side.

---

## 10. Business Model

- **Performance fee**: 15% of yield above hurdle (LST base rate).
- **Management fee**: 1% / year on TVL, streamed per block.
- **Withdrawal fee**: 0.1% during in-loop epoch (anti-griefing); 0 on `Withdrawable` state.
- **Keeper tip**: 5% of redeem surplus to the keeper that submits the settlement PTB (decentralizes operations).
- **Future token (v2)**: `TRILOOP` for governance + fee-share buyback. Not required for hackathon scoring.

Unit economics: at $5M TVL, 20% gross APY → $1M yield → ~$200k protocol revenue/year. Lean (1 dev + 1 keeper infra) is profitable above ~$2M TVL.

---

## 11. Go-to-Market

1. **Hackathon win** → judges & Mysten amplify on X/Discord.
2. **Slush partnership** — co-market to USDsui stakers ("3× your staking yield"). Slush has direct LP funnel.
3. **DeepBook Builder Telegram** — recruit keeper operators & strategy curators.
4. **DAO treasury pilot** — 1–2 Sui-native DAOs (e.g. Navi, Scallop community) for $200k–500k seed TVL.
5. **Content** — strategy explainer thread, weekly NAV report, attribution dashboard. Position as "the Pendle of Sui."
6. **Mainnet day-one redeploy** once Predict mainnet ships — capture first-mover narrative.

---

## 12. Hackathon Demo Plan & Judging Mapping

### Demo (5 min)
1. **0:00** — Show three live testnet protocols on dashboard (iron_bank balance, deepbook_margin pool, Predict market).
2. **0:30** — Connect wallet, deposit 10k USDsui, mint vTriLoop. Show NAV.
3. **1:00** — Click "Open Loop." **One signature.** Show explorer: single PTB with 3 protocol calls highlighted.
4. **2:00** — Live LTV gauge, projected APY by strike width slider.
5. **3:00** — Fast-forward (testnet oracle hack) to expiry. Keeper auto-redeems. NAV ticks up.
6. **4:00** — Withdraw. LP receives USDsui + yield. Show attribution: LST yield + range premium − margin cost − fees.
7. **4:30** — Edge case demo: simulate BTC spike → keeper auto-deleverages → NAV protected.

### Judging Mapping
- **Real-World Impact 50%** — solves a named track gap (composability flagship), uses every primitive HANDBOOK lists, monetizable on day one. Target: 45/50.
- **Technical Excellence 20%** — single-PTB orchestration across 3 protocols, bounded-LTV math, keeper infra. Target: 17–18/20.
- **Innovation 15%** — first composed leveraged Predict vault; bounded-payoff LTV is a novel safety primitive. Target: 13/15.
- **UX 10%** — one-click leverage, live LTV gauge, plain-English APY. Target: 8/10.
- **Presentation 5%** — clean demo, NAV ticks on stage. Target: 4–5/5.

**Projected total: ~87/100** (consistent with IDEA_REPORT 78% win probability; upside if demo lands clean).

---

## 13. Risks & Mitigations

| Risk                                  | Severity | Mitigation                                                                 |
|---------------------------------------|----------|-----------------------------------------------------------------------------|
| Liquidation cascade on oracle gap     | High     | LTV computed vs. **worst-case Predict payoff**, not mark; pre-trade simulation; max leverage 5×. |
| Oracle stale / SVI feeder lag         | High     | Kill switch on `OracleSVIUpdated` age > 90s; cross-check Pyth on collateral side. |
| USDsui de-peg (Slush LST)             | Medium   | Cap single-asset collateral; v1 adds multi-LST diversification.            |
| `deepbook_margin` pool depth thin     | Medium   | Cap vault borrow ≤ 5% of pool depth; route unwind via DeepBook spot.       |
| One protocol downtime kills demo      | Medium   | Pre-recorded fallback video; testnet sandbox redundant deploy.             |
| PTB size limit (gas / object count)   | Low      | Pre-flight simulate; split open/settle into 2 PTBs if needed.              |
| Bug in single Move module             | Critical | Minimal Move surface (deposit/withdraw only); orchestration client-side; audit before mainnet. |
| Liquidator MEV on deleverage          | Low      | Permissionless keeper with tip; private-mempool not needed on Sui yet.     |

### Red Team Vectors (pre-implementation)
1. **Access control** — only vault module can call `borrow` against vault's `BalanceManager`. Capability object pattern.
2. **Reentrancy across PTB** — Sui object model prevents classical reentry; still assert NAV monotonic per epoch.
3. **Integer overflow on leverage math** — use `u128` intermediate; saturating arithmetic on payoff floor.
4. **Economic exploit** — flash deposit/withdraw to skim NAV jumps → withdrawal fee + 1-block delay.
5. **DoS via spam tiny deposits** — min-deposit threshold; share decimals tuned.

---

## 14. Open Questions

1. **Leverage cap** — fixed 3× or governable? MVP: fixed. v1: per-strategy.
2. **PredictManager scope** — one per vault, or one per epoch? Affects how cleanly we can isolate accounting. Tradeoff: per-vault simpler to implement, per-epoch cleaner for audit/settlement isolation.
3. **Settlement timing** — auto-roll vs. user-trigger? Auto-roll has better UX but worse legal posture (programmatic discretion).
4. **Withdraw queue** — needed if in-loop liquidity is thin; adds UX friction. Skip for MVP, add v1.
5. **Cross-strategy keeper** — share one keeper across all 03/05/07/08 vaults? Operationally cheap, single-point-of-failure.
6. **Mainnet timing dependency** — Predict mainnet date unknown; do we ship testnet-only for hackathon and announce mainnet "day one"? Likely yes.
7. **Fee accrual UX** — stream per block (gas heavy on Move) vs. checkpoint at settle. Likely checkpoint.
8. **Regulatory framing** — is the share a security in any jurisdiction? Treat as DeFi LP token, no marketing to US persons.
9. **Insurance fund** — bootstrap from perf fee (10% of perf goes to insurance until $X). Define X.
10. **Composability with other vaults in this track** — could 07-range-ladder or 08-PLP-hedge consume vTriLoop as a leveraged building block? Worth a v2 conversation.

---

*Spec status: ready for plan-track brainstorming → writing-plans → implementation. Recommend separate technical SPEC before code.*
