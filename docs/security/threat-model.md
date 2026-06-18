# TriLoop Vault — Threat Model

**Spec version**: aligned to tech-spec **v0.3 GTM** (fair live NAV + timelocked governance + two reserves)
**Date**: 2026-05-30 · synced to v0.3 2026-05-31
**Scope**: `triloop::*` Move modules (the part we control). External protocol risk (`iron_bank`, `deepbook_margin`, Predict) is treated as a trust boundary, not audited here.
**Companion**: [`../specs/2026-05-28-triloop-vault-tech-spec.md`](../specs/2026-05-28-triloop-vault-tech-spec.md), [`../review/2026-05-30-architect-review.md`](../review/2026-05-30-architect-review.md)
**Method**: STRIDE-lite + the 5 red-team vectors named in `BUSINESS_SPEC.md` §13.

---

## 1. Trust Boundaries

```mermaid
graph TD
    LP["LP (untrusted)"]
    Strategist["Strategist (semi-trusted, has StrategistCap — gates loop OPEN only)"]
    Keeper["Keeper / anyone (untrusted — permissionless settle/deleverage + tip)"]
    Admin["Admin (trusted, has AdminCap — config/kill only, no fund power)"]

    subgraph Ours["TriLoop trust zone (we audit)"]
        Vault["triloop::vault + ltv + fees + admin"]
    end

    subgraph External["External protocols (trust boundary — NOT audited)"]
        IB[iron_bank]
        DM[deepbook_margin]
        PR[predict + oracle]
    end

    LP -->|deposit/withdraw| Vault
    Strategist -->|open loop PTB| Vault
    Keeper -->|deleverage/settle anytime| Vault
    Admin -->|params/kill| Vault
    Vault <-->|funds via PTB legs| External
    PR -.->|oracle feed| Vault
```

**Core stance:** funds are only ever exposed outside the trust zone *during* a PTB, bracketed by `open_loop_begin` / `finalize_loop`. The hot-potato makes the bracket non-optional.

---

## 2. Attack Vectors (BUSINESS_SPEC §13 red team + expansion)

### V1 — Access control bypass on vault funds
**Threat:** attacker calls `borrow`/`mint`/trade against the vault's `BalanceManager` directly, or calls `finalize_loop` with a position they control to drain.
**Defense:**
- `TradeCap` for the `BalanceManager` is held *inside* the vault object; only `triloop::vault` functions generate trade proofs. No external module can authorize a trade. `[VERIFY]` DeepBook proof model.
- `open_loop_begin` is `StrategistCap`-gated and returns a hot-potato bound to `(vault_id, epoch)` carrying the expected manager IDs; `finalize_loop` asserts the returned objects' provenance matches (range manager == `expected_predict_manager`, debt refs `expected_balance_manager`) before consuming the potato (F3).
- `AdminCap` deliberately has **zero** fund-moving functions (separation of duties).
**Residual:** if DeepBook's own `BalanceManager` access model differs from assumed, plumbing must be re-checked → `[VERIFY]` gate before mainnet.

### V2 — Half-open loop / atomicity break
**Threat:** release funds via `begin`, skip the protocol calls, never `commit` → funds escape.
**Defense:** `LoopPosition` has **no abilities** (`key`/`store`/`copy`/`drop` all absent). The Move VM cannot end a PTB with an unconsumed hot-potato → the only way to discharge it is `finalize_loop`, which re-validates and stores the position. "Open but not committed" is structurally impossible.
**Test:** negative PTB test (begin without commit) MUST abort.

### V3 — Reentrancy / NAV manipulation across PTB legs
**Threat:** interleave a deposit/withdraw inside the loop PTB to mint/burn shares against a stale or inflated NAV.
**Defense (v0.3):**
- Sui object model prevents classical reentrancy (no shared mutable callback re-entry).
- deposit/withdraw compute **conservative live NAV on read** (spec §6.2): `idle + iron_bank_CF_value + payoff_floor − margin_debt`. Pricing uses the **floor**, not a mark, so there is no "inflated NAV" to mint cheap shares against — `live_nav_conservative ≤ true_nav` always.
- Round-down both directions ⇒ a depositor gets ≤ fair shares (can't dilute), a withdrawer gets ≤ fair assets (can't drain). Unrealized upside is crystallized only at `settle`, split pro-rata.
- Open/settle and deposit/withdraw mutate the same `&mut vault` → Sui's borrow rules serialize them within a PTB; you cannot splice a deposit *between* an open's begin/finalize because `finalize_loop` holds the only un-droppable hot potato and must run before the PTB ends.
- `reserve` balances (`keeper_reserve`, `insurance_fund`) are **excluded** from live NAV → donating to them cannot move share price.

### V4 — Economic exploit: 4626 inflation / donation / skim
**Threat:** first-depositor inflation attack; donate to `idle` to skew NAV; flash deposit→open→withdraw to skim a NAV jump (spec §13.4).
**Defense (v0.3):**
- Bootstrap **locked dead shares** on first deposit; round-down both directions (favors remaining LPs).
- Donation attack neutralized two ways: (a) share price uses the **floor**, not raw `idle` balance; (b) reserve balances are outside NAV. A donor cannot profit by inflating any balance the price reads.
- **Flash deposit→open→withdraw skim is impossible by construction**: opening is `StrategistCap`-gated, so an attacker cannot open a loop in their own flash PTB; and even if they could, both deposit and withdraw price off the *floor*, so there is no favorable mark to capture between them. Withdraw served from `idle` only + 0.1% anti-griefing fee.
- NAV upside is realized at `settle`, after which perf fee → (insurance_fund then treasury) and settle tip are taken *before* NAV-up → no un-fee'd surplus to skim.
**Test:** property test `Σ withdrawals ≤ Σ deposits + realized_yield`; flash-skim attempt (deposit+withdraw same PTB at in-loop floor) yields ≤ 0 to attacker.

### V5 — Integer overflow on leverage / payoff math
**Threat:** craft inputs so leverage or LTV math overflows and bypasses the cap (spec §13.3).
**Defense:** all intermediates `u128`; `worst_case_floor` uses **saturating** subtraction; final `u128→u64` cast asserts range (`EMathOverflow`). Leverage and LTV both scaled by `1e4` and checked in `finalize_loop`/`deleverage`.

### V6 — Oracle staleness / SVI feeder lag (spec §13 row 2)
**Threat:** stale BTC oracle lets a loop open at a mispriced LTV, or blocks deleverage at the worst moment.
**Defense:** kill switch on `OracleSVIUpdated` age > 90s; `finalize_loop` + `deleverage` + `mark_nav_conservative` (deposit/withdraw path) assert `now − last_oracle_ts ≤ 90s` (`EOracleStale`); cross-check Predict oracle vs Pyth on collateral side, divergence > threshold blocks new loops. Oracle stale on the entry path → deposit/withdraw **pause** (fail loud), not mis-price. `[VERIFY]` oracle event/struct.

### V7 — DoS via dust deposits (spec §13.5)
**Threat:** spam tiny deposits to bloat share accounting / `Table`.
**Defense:** `MIN_DEPOSIT` threshold (`EMinDeposit`); tuned share decimals (6); positions keyed by epoch (bounded count), not per-deposit.

### V8 — Double-settle race (two permissionless callers)
**Threat:** two keepers both submit settle for the same epoch → double payout / double tip.
**Defense:** `Position.settled` flag checked first; second caller aborts `EAlreadySettled`. Settle gate is simply `epoch expired` — no grace window (a grace window would be a liveness gap, ADR-4); permissionless from expiry.
**Test:** monkey test simultaneous settle.

### V9 — Liquidator/keeper MEV on deleverage (spec §13 row 8)
**Threat:** keeper front-runs its own deleverage or extracts the bounty unfairly.
**Defense (v0.3):** deleverage pays a **fixed `deleverage_bounty_usdsui` + gas reimbursement from `keeper_reserve`**, not a %-of-position — there is no attacker-tunable extraction. The unwind is bounded by `payoff_floor` (no large gap to capture). Sui has no public mempool front-running surface today.
**Note:** because the bounty is fixed and surplus-independent, the incentive holds even when the position is underwater (the whole point of F2) — this is what makes permissionless deleverage live in the dangerous case.

### V10 — Admin key compromise / soft theft via fees
**Threat:** stolen `AdminCap` → attacker (a) grief-kills the vault, (b) sets `perf_fee=100%` to drain all yield (soft theft), or (c) rug-pulls params before LPs can react.
**Defense (v0.3):**
- `AdminCap` cannot move principal (worst case = halt, not theft); multisig holder; per-vault (`vault_id` scoped, F4).
- **All params hard-bounded in code** — `perf ≤ 2000bps`, `mgmt ≤ 300bps`, `leverage ≤ 5×` (`EFeeBoundExceeded` / `ELeverageBoundExceeded`). A stolen cap cannot set 100% fees; the soft-theft ceiling is the in-code bound, not the config value.
- **Timelock (ADR-6)**: `propose_params` stages `PendingParams` with `effective_at_ms`; `execute_params` aborts `ETimelockNotElapsed` before then. LPs see `ConfigProposed` and can withdraw (any-time, fair — V3) before any adverse change lands. → a compromised cap cannot rug instantly.
- Kill switch is reversible (`kill`/`unkill`).

### V11 — Reserve drain / misaccounting (NEW in v0.3)
**Threat:** attacker drains `keeper_reserve` via spurious deleverage calls, or causes `insurance_fund`/`keeper_reserve` to be counted as LP equity (inflating share price) or paid out as LP withdrawal.
**Defense:**
- Both reserves are **explicitly excluded** from `live_nav` (spec §6.2) → never priced into shares, never reachable by the `withdraw` payout path (withdraw pays from `idle_usdsui` only).
- Deleverage bounty is paid **only when the LTV-breach precondition holds** (`is_deleverage_trigger`), so it can't be called to repeatedly siphon the reserve on a healthy position — a no-op deleverage aborts before paying.
- Bounty is a fixed amount; reserve depletion is rate-limited by how often a real breach can occur. If `keeper_reserve` underfunds, deleverage **still executes** (safety first) and emits `KeeperReserveLow` for ops top-up.
**Test:** call deleverage on a healthy position → aborts, reserve unchanged; withdraw cannot exceed `idle` even if reserves are large.

### V12 — Version-gate bypass / upgrade desync (NEW in v0.3)
**Threat:** after a package upgrade, a stale client calls an old entry against a new-version object, or a half-migrated object is operated on inconsistently.
**Defense:** every entry asserts `vault.version == CURRENT_VERSION` (`EWrongVersion`, F5). Mismatched calls abort rather than operate on an inconsistent layout. Migration is an explicit admin step that bumps `version`.

---

## 3. STRIDE Summary

| Category | Primary risk | Control |
|---|---|---|
| **S**poofing | fake strategist/admin | capability objects (unforgeable); per-vault scoping |
| **T**ampering | NAV/share manipulation; param rug | floor-priced NAV, dead shares, round-down; timelock + in-code fee/leverage bounds |
| **R**epudiation | who settled/deleveraged? | events with caller address + bounty paid |
| **I**nfo disclosure | n/a (no private data on-chain) | — |
| **D**enial of service | dust spam, oracle freeze, reserve drain | min-deposit, kill switch, epoch-keyed table, deleverage precondition + reserve exclusion from NAV |
| **E**levation | borrow against vault BM; version desync | TradeCap held in vault + finalize provenance asserts; `version` gate |

---

## 4. Out-of-Scope (trust boundary)

- Correctness of `iron_bank` collateral factor / liquidation.
- `deepbook_margin` pool solvency / liquidation engine.
- Predict payoff settlement correctness / oracle honesty (we *bound* exposure via floor, but assume settlement executes).
- USDsui (Slush LST) de-peg — *mitigated* (cap single-asset, multi-LST v1) but not eliminated.

These are accepted risks documented in `BUSINESS_SPEC.md` §13 with their own mitigations (borrow cap ≤ 5% pool depth, oracle cross-check, single-asset cap).

---

## 5. Pre-Mainnet Security Gate

- [ ] All `[VERIFY]` integration assumptions confirmed against deployed testnet modules.
- [ ] `sui-red-team` run on `vault` + `ltv` modules.
- [ ] `sui-security-guard` + `move-code-quality` clean.
- [ ] Property tests (V4) + negative hot-potato tests (V2) + double-settle (V8) + reserve-drain (V11) + healthy-position deleverage no-op (V11) passing.
- [ ] Timelock bypass test (V10): `execute_params` before `effective_at` aborts; fee/leverage above bound aborts.
- [ ] Version-gate test (V12): stale-version entry aborts.
- [ ] External audit + bug bounty (spec §7 v1).
- [ ] Insurance fund cap `X` decided + funded; `keeper_reserve` seed + mgmt-fee split rate set (spec §15 #9/#17).
