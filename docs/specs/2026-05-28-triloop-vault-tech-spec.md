# TECH_SPEC — TriLoop Vault (Three-Protocol Margin Loop)

**Version**: 0.3 (GTM-grade architecture: fair live NAV + flexible governance)
**Date**: 2026-05-28 · revised 2026-05-30 (v0.2 mainnet review → v0.3 GTM)
**Network target**: Sui testnet (Protocol 124, v1.72.2) → mainnet day-one when Predict mainnet ships
**Status**: Draft, ready for `sui-developer` Phase 2 (blocked on Predict API `[VERIFY]`)

> **v0.3 GTM target architecture.** The design target is the **GTM version**: any LP (incl. Persona B DAO treasurers, BUSINESS_SPEC §3) can deposit/withdraw **at any time** at a **provably fair price**, with **governance LPs can trust** (timelocked, bounded params). The cheaper "Idle-only deposit" is a *valid hackathon-demo fallback* but is NOT the target — storage layout is designed for GTM so no layout migration is needed to switch on full GTM behavior. Decisions locked 2026-05-30:
> 1. **No Move adapter modules.** Three protocol calls live **entirely in the client PTB**; Move does **not** import/call `iron_bank`/`deepbook_margin`/`predict` entry functions (types only — see §3 caveat). Move owns custody + `begin`/`commit` hot-potato + invariants. Minimizes audit surface; decouples from per-protocol upgrades.
> 2. **Keeper trust split by discretion AND by funding source (v0.3 fix to F2).** Loop **open** (discretionary: strikes/leverage) is `StrategistCap`-gated. **settle** (usually has surplus) is permissionless, tip from surplus. **deleverage** (triggers in loss → usually NO surplus) is permissionless but paid a **fixed gas-reimbursement + bounty from a dedicated `keeper_reserve`** (funded by management fee), NOT from surplus — so liveness holds exactly when the position is underwater. No grace window.
> 3. **Fair live NAV (v0.3 fix to F1).** deposit/withdraw run `mark_nav` first and price against a **conservative lower-bound NAV** built on the Predict `payoff_floor`. Depositing at the floor gives the entrant *fewer* shares than fair → can never dilute existing LPs; withdrawing at the floor returns *no more* than fair → can never drain. Unrealized upside (floor→true mark gap) is only realized at settle, split pro-rata among whoever holds shares then. No lock-out, no punitive fee. (Old 0.1% in-loop withdraw fee demoted to pure anti-griefing.)
> 4. **Manager scope = per-vault** for both `BalanceManager` and `PredictManager` — pending Predict-API verification (§3.1). Epoch isolation via bookkeeping (immutable per-epoch `payoff_floor`, conservative mark), not a new shared object per roll.
> 5. **Flexible, trustable governance.** All `admin::set_*` go through a **timelock** (pending + `effective_at`, emits `ConfigUpdated`) and are **hard-bounded in code** (fee/leverage ceilings the timelock cannot exceed). `StrategyParams` is a separable struct (dynamic field) so strategy slots (Conservative/Balanced/Aggressive) can be added post-launch without a storage migration.
>
> ⚠️ **`[VERIFY]` — Predict Move API is UNVERIFIED.** As of 2026-05-30, neither gemini (quota-throttled, vague sources) nor codex (no network) could confirm `PredictManager`'s object model or the `mint_range` / `redeem_permissionless` signatures against the actual `MystenLabs/deepbookv3` `packages/predict` source. The per-vault decision assumes `PredictManager` is a **per-account container** (like `BalanceManager`). **Confirm against deployed testnet source before writing any PTB code** (`sui-decompile` the deployed package or read the repo directly). If Predict forces a manager-per-market/epoch, decision #3 flips and §3/§4 must be revised.

---

## 1. Executive Summary

TriLoop Vault is a tokenized Sui vault that composes three live testnet primitives — `iron_bank` (lending), `deepbook_margin` (margin DEX), and DeepBook Predict (ranges/binaries) — in **a single client-built PTB**. The Move surface is intentionally minimal: it owns shared collateral objects (`BalanceManager`, `PredictManager`, iron_bank receipts), mints/burns `vTriLoop` share tokens, marks NAV, and gates loop opening behind a `StrategistCap` (settle/deleverage are permissionless). All multi-protocol orchestration lives in the TypeScript SDK / keeper, so atomicity is enforced by Sui's PTB semantics rather than by an on-chain orchestrator contract.

Two architectural bets carry the GTM thesis:
1. **Bounded LTV against Predict's worst-case payoff floor** is encoded as an on-chain invariant checked at the end of every loop-mutating PTB. If the post-condition fails, the PTB aborts atomically — no spot-style liquidation cascade is possible.
2. **The same `payoff_floor` doubles as a fair-pricing primitive.** Because the floor is a *trustless conservative lower bound* on position value, deposit/withdraw can mark NAV live against it and let LPs enter/exit at any time without diluting each other — solving the stale-NAV fairness problem that forces other vaults to lock deposits during a position. This is what makes the vault safe to market to large allocators.

---

## 2. System Overview

```
                 ┌───────────────────────────────────┐
   LP ─deposit──▶│ Vault<USDsui>  (shared object)    │──mint──▶ vTriLoop (Coin)
                 │  • BalanceManager (DeepBook)      │
                 │  • PredictManager                 │
                 │  • iron_bank receipt (iUSDsui)    │
                 │  • NAV checkpoint                 │
                 │  • Config (leverage cap, fees)    │
                 └────────────┬──────────────────────┘
                              │ open: StrategistCap · settle/deleverage: permissionless
       ┌──────────────────────┼──────────────────────┐
       ▼                      ▼                      ▼
  iron_bank.supply     deepbook_margin.borrow   predict.mint_range
  iron_bank.withdraw   deepbook_margin.repay    predict.redeem_permissionless
                              │
                              ▼
                       ┌──────────────┐
                       │  Keeper (TS) │  oracle subscribe → LTV check → PTB
                       └──────────────┘
```

**Trust boundaries**
- On-chain (Move): asset custody, share accounting, NAV, LTV invariant, capability gating.
- Off-chain (TS): PTB composition, oracle subscription, deleverage trigger, settlement keeper.
- Atomicity: single PTB groups all 3 protocol calls + invariant assertion → revert on any failure.

---

## 3. Module Architecture

Package `triloop` (single Move package, upgradeable via `UpgradeCap` held by deployer multisig).

| Module | Responsibility | Public entry? |
|--------|----------------|---------------|
| `triloop::vault` | Shared `Vault` object, deposit/withdraw, NAV mark, `open_loop_begin`/`finalize_loop` hot-potato bracket, settle/deleverage commit, LTV post-condition | Yes |
| `triloop::positions` | `LoopPosition` hot-potato struct chained across the open/settle PTB | Internal |
| `triloop::ltv` | Pure math: worst-case payoff floor, leverage ratio, post-condition check | Internal |
| `triloop::fees` | Perf/mgmt fee checkpoint, keeper-tip split | Internal |
| `triloop::events` | All on-chain event emissions | Internal |
| `triloop::errors` | Abort code constants | Internal |
| `triloop::admin` | `AdminCap`-gated config setters (leverage cap, fee params, kill switch) | Cap-gated |

**No adapter modules** (v0.2 decision #1). The three protocol calls (`iron_bank.supply`, `deepbook_margin.borrow`, `predict.mint_range`, and their settle counterparts) are composed in the **client TS PTB**, sandwiched between `vault::open_loop_begin` and `vault::finalize_loop`. The `triloop` package therefore does **not** import the three protocol packages' call surfaces.

> **Type-boundary caveat (`[VERIFY]`, for `writing-plans`).** "Doesn't import" applies to *orchestration / entry-function calls*. The `finalize_loop` / settle commit functions must still *receive* the protocol result objects as typed PTB arguments to validate + custody them — that requires importing their **types** (e.g. `deepbook::balance_manager::BalanceManager`, the Predict range/position type, the iron_bank receipt type), not their logic. The exact minimal type-import set depends on the unverified Predict API and on whether funds settle into the shared `BalanceManager` (no Move handling needed) vs. return as loose `Coin`/objects (Move must deposit them). Resolve when the Predict/margin signatures are confirmed.

**Dependency direction**: `vault` depends on `positions` + `ltv` + `fees` + `events` + `errors`. `admin` depends on `vault`. Pure-math/leaf modules (`ltv`, `fees`, `errors`) depend on nothing internal. No circular deps.

```mermaid
graph TD
  vault --> positions
  vault --> ltv
  vault --> fees
  vault --> events
  vault --> errors
  admin --> vault
  ltv --> errors
  fees --> errors
```

### 3.1 Manager scope (per-vault) — rationale & verification gate

Both the DeepBook `BalanceManager` and the `PredictManager` are **one-per-vault, shared**, created at vault init and referenced (by `ID`) from the `Vault` object.

- **`BalanceManager` per-vault**: uncontroversial — it is the shared collateral hub that lets funds stay in place across the spot/margin/Predict legs with no inter-protocol `transfer` gas (BUSINESS_SPEC §6.2). This is exactly what V3's BalanceManager is designed for ("one BM, many pools").
- **`PredictManager` per-vault**: chosen over per-epoch. Per-epoch would isolate settlement accounting cleanly but costs a shared-object create/destroy every roll (~2000/yr at 4h epochs) and blocks the v2 "one PTB rolls N positions" netting goal. Instead, epoch isolation is enforced in *our* bookkeeping: each epoch's `payoff_floor` is frozen in its `LoopPosition` hot-potato at mint, NAV marks unrealized legs conservatively, and epochs never net against each other.
- **`[VERIFY]` gate**: this assumes `PredictManager` is a per-account container that distinguishes positions by a market/expiry key (gemini's claim, **unconfirmed**). If the deployed Predict module instead binds a manager to a single market or epoch, per-vault is impossible and we fall back to per-epoch (and revisit netting). **Must confirm before coding.**

---

## 4. Core Objects & Data Structures

### 4.1 `Vault` (shared object)

```move
public struct Vault has key {
    id: UID,
    version: u64,                      // upgrade gate (F5): assert == CURRENT_VERSION in every entry
    // Custody
    balance_manager_id: ID,           // DeepBook BalanceManager (per-vault, shared)
    predict_manager_id: ID,           // PredictManager (per-vault, shared) — [VERIFY] object model
    ironbank_receipt: IronBankReceipt, // wrapped iUSDsui claim (single — MVP one-loop-at-a-time)
    idle_usdsui: Balance<USDSUI>,     // float available for deposits/withdrawals
    keeper_reserve: Balance<USDSUI>,  // F2: funds deleverage gas-reimbursement + bounty (NOT LP principal)
    insurance_fund: Balance<USDSUI>,  // F2/§15#9: LP-loss backstop (separate from keeper_reserve)
    // Accounting
    total_shares: u64,                // vTriLoop supply
    nav_checkpoint_usdsui: u128,      // last *realized* NAV (settle). Live NAV computed on read (§6).
    epoch: u64,                       // monotonic, ++ on every roll
    last_fee_ts_ms: u64,
    // State (F8: enum, not magic u8)
    state: VaultState,                // Idle | InLoop | Settling | Killed
    // Config: a separable params struct held as a dynamic field (F5/decision#5)
    //   so strategy slots can be added post-launch with no layout migration.
    // params: StrategyParams  (via dynamic_field, key = strategy id; MVP = single slot 0)
    // pending_params: Option<PendingParams>  (timelock staging, see §4.2)
}

public enum VaultState has copy, drop, store { Idle, InLoop, Settling, Killed }

/// Held as a dynamic field of Vault (one per strategy slot; MVP = slot 0 only).
public struct StrategyParams has store {
    target_leverage_bps: u16,         // e.g. 30000 = 3x
    max_leverage_bps: u16,            // hard cap, e.g. 50000 = 5x  (≤ MAX_LEVERAGE_BOUND in code)
    ltv_limit_bps: u16,               // 8000 = 80% vs payoff-floor-adjusted collateral
    perf_fee_bps: u16,                // 1500 = 15%  (≤ MAX_PERF_FEE_BOUND)
    mgmt_fee_bps_per_year: u16,       // 100 = 1%    (≤ MAX_MGMT_FEE_BOUND)
    mgmt_fee_to_keeper_reserve_bps: u16, // share of mgmt fee routed to keeper_reserve (F2)
    withdraw_fee_bps: u16,            // 10 = 0.1% anti-griefing (NOT a fairness mechanism; see §6)
    settle_tip_bps: u16,             // 500 = 5% of settle surplus
    deleverage_bounty_usdsui: u64,    // fixed bounty paid from keeper_reserve
}
```

**In-code hard bounds (F4)** — constants the timelock can never exceed:
`MAX_LEVERAGE_BOUND = 50000` (5×), `MAX_PERF_FEE_BOUND = 2000` (20%), `MAX_MGMT_FEE_BOUND = 300` (3%). Any `set_*` outside bounds aborts `EFeeBoundExceeded` / `ELeverageBoundExceeded`.

### 4.2 Capabilities

```move
public struct AdminCap      has key, store { id: UID, vault_id: ID } // per-vault (F4); owner: deployer multisig
public struct StrategistCap has key, store { id: UID, vault_id: ID } // owner: strategist/keeper; gates loop OPEN only

/// Timelock staging for governance changes (decision #5).
public struct PendingParams has store { new_params: StrategyParams, effective_at_ms: u64 }
```

**Authorization is split by discretion AND funding source (v0.3 decisions #2/#5):**

| Action | Gate | Incentive / source | Why |
|--------|------|--------------------|-----|
| `open_loop_begin` / `finalize_loop` | **`StrategistCap`** | — | Choosing strikes + leverage is discretionary. An unauthorized caller could open a loop that passes the LTV post-condition yet is a deliberately bad trade. Must be gated. |
| `settle` / `roll_or_settle` (expiry) | **Permissionless** | `settle_tip_bps` of **surplus** | Deterministic; expiry positions usually have surplus, so a %-of-surplus tip funds it. Liveness: anyone can settle if strategist is offline. |
| `deleverage` (LTV breach) | **Permissionless** | **fixed gas reimburse + `deleverage_bounty_usdsui` from `keeper_reserve`** | Triggers in **loss → no surplus** (F2). Paying from `keeper_reserve` (mgmt-fee-funded) makes liveness hold exactly when the position is underwater. Bounded by `payoff_floor` → no MEV gap. |
| `deposit` / `withdraw` | **Permissionless** (LP) | — | Priced at conservative live NAV (§6) → fair at any time, any state. |
| `admin::propose_params` / `execute_params` | **`AdminCap`** | — | Two-step **timelock**: propose stages `PendingParams`; execute applies after `effective_at_ms`. Hard-bounded in code. Cannot move funds. |
| `admin::kill` / `unkill` | **`AdminCap`** | — | Kill switch is immediate (safety) + reversible. Worst case = halt, not theft. |

Permissionless paths are bounded by the **post-condition LTV check + state machine + `payoff_floor`** — caller identity grants only the right to *trigger* a deterministic action and collect a *fixed/%* incentive, never fund discretion. Only `open` requires a cap (only `open` injects discretion). Governance is flexible (params can track the market) but **trustable**: every change is timelocked (LPs see `ConfigUpdated` with `effective_at` and can exit first) and ceiling-bounded in code.

### 4.3 `LoopPosition` (hot potato — no abilities)

```move
public struct LoopPosition {
    // --- begin-stamped (known at open_loop_begin, step 1) ---
    vault_id: ID,
    epoch: u64,
    principal_usdsui: u64,            // amount released to the PTB
    expected_predict_manager: ID,     // = vault.predict_manager_id, for finalize provenance check
    expected_balance_manager: ID,     // = vault.balance_manager_id
    // --- finalize-derived fields are NOT stored here; they are read from the
    //     result objects passed to finalize_loop and validated there (F3). ---
}
```

No `key`/`store`/`copy`/`drop` → MUST be consumed by `vault::finalize_loop` in the same PTB, enforcing atomic completion.

**Why the split (F3):** borrow (step 3) and mint (step 4) happen *after* `begin` (step 1) and are external protocol calls that cannot mutate this struct. So `begin` can only stamp what it knows (`vault_id`/`epoch`/`principal` + the expected manager IDs). The realized `supplied`/`borrowed`/`payoff_floor`/`range_id` are **derived inside `finalize_loop` from the passed-in result objects** and recorded into the stored per-epoch `Position` record (a `key, store` struct kept in the vault), not into the hot potato.

**Provenance assertions in `finalize_loop` (F3 / V1 access control):** before consuming the potato, assert
- the minted Predict range's manager ID `==` `loop_position.expected_predict_manager` (`EPredictManagerMismatch`),
- the margin debt / receipt references `loop_position.expected_balance_manager`,
- `loop_position.epoch == vault.epoch`, `loop_position.vault_id == object::id(vault)` (`EEpochMismatch`).

This blocks splicing in a position from a *different* manager that happens to satisfy the LTV bound.

### 4.4 Share token

`vTriLoop` is a regulated `Coin<VTRILOOP>` with `TreasuryCap` held by the vault as a dynamic field. Mint on deposit, burn on withdraw. NAV-scaled (see §6 for the conservative live-NAV pricing that makes any-time entry/exit fair). Dead-shares bootstrap on first deposit; round-down both directions.

---

## 5. PTB Flows

Steps 2–4 are **direct three-protocol calls in the client PTB** (not Move adapter fns). `triloop` only provides the `begin` (step 1) and `commit` (step 5) endpoints; the hot-potato `LoopPosition` forces the PTB to reach step 5 or revert atomically. Open is `StrategistCap`-gated.

Client builds (one `Transaction`):
```
1. vault::open_loop_begin(&mut Vault, &StrategistCap, &Clock) → (Coin<USDSUI> principal, LoopPosition)
2. iron_bank::supply(market, principal)                       → iUSDsui receipt        [VERIFY sig]
3. deepbook_margin::borrow(vault_balance_manager, pool, amt, pyth)  → dUSDC              [VERIFY sig]
4. predict::mint_range(vault_predict_manager, market, lower, upper, premium, clock) → range pos  [VERIFY sig]
5. vault::finalize_loop(&mut Vault, LoopPosition, ib_receipt, range_pos, debt_info, &Clock)
   // consumes hot potato, custodies result objects, asserts LTV, emits LoopOpened
```

Refresh Pyth price-info object **in the same PTB** before step 3 (margin health check rejects stale feeds — `EPriceTooOld`).

`finalize_loop` consumes the hot potato, recomputes the payoff floor via `ltv::worst_case_payoff` **from the actual minted range** (not a client-supplied number), and asserts:
```
leverage_bps(supplied, borrowed) <= max_leverage_bps
ltv_vs_floor(borrowed, supplied + payoff_floor) <= LTV_LIMIT_BPS (e.g. 8000)
```

### 5.2 Deleverage (permissionless — anyone can trigger, collects tip)

```
1. vault::deleverage_begin(&mut Vault, epoch, &Clock)         → (range pos handle, LoopPosition)
2. predict::redeem_early(...) | OR spot hedge via deepbook::pool   [VERIFY sig]
3. deepbook_margin::repay(vault_balance_manager, dusdc_amount)     [VERIFY sig]
4. vault::deleverage_commit(&mut Vault, LoopPosition, surplus_opt, &Clock, ctx)
   // mark_nav; pay caller fixed gas-reimburse + deleverage_bounty_usdsui FROM keeper_reserve (F2),
   //   NOT from surplus (deleverage usually has none). Any surplus → idle. Emit Deleveraged.
   // If keeper_reserve underfunded → still execute (safety first), emit KeeperReserveLow.
```

### 5.3 Settlement (expiry — permissionless, no grace window)

```
1. vault::settle_begin(&mut Vault, epoch, &Clock)            → (range pos handle, LoopPosition)
   // gate: epoch expired; aborts EAlreadySettled if Position.settled
2. predict::redeem_permissionless(vault_predict_manager, market, range_key, clock)  [VERIFY sig]
3. deepbook_margin::repay_full(vault_balance_manager)             [VERIFY sig]
4. iron_bank::withdraw(market)                                    [VERIFY sig]
5. vault::roll_or_settle(&mut Vault, LoopPosition, surplus, &Clock, ctx)
   // ++epoch, realize NAV up, accrue mgmt fee (split: portion → keeper_reserve per
   //   mgmt_fee_to_keeper_reserve_bps, rest → treasury), perf fee (portion → insurance_fund
   //   until cap, rest → treasury), pay settle_tip_bps of surplus to caller, mark Position.settled
```

Refresh Pyth in the **settle PTB too** (step 3 repay touches margin health) (F10), not only at open.

### 5.4 Deposit / Withdraw (any-time, fair — GTM)

Both run `mark_nav` first and price against the **conservative live NAV** (§6). No state lock-out.

```
vault::deposit(&mut Vault, Coin<USDSUI>, oracle_refs, &Clock, ctx) → Coin<VTRILOOP>
  → assert vault.version == CURRENT; assert state != Killed; assert amount >= MIN_DEPOSIT
  → live_nav = mark_nav_conservative(vault, oracle_refs, clock)   // floor-based, §6
  → shares = floor(amount * total_shares / live_nav)              // round down → entrant never dilutes
  → idle_usdsui.join(coin); mint shares

vault::withdraw(&mut Vault, Coin<VTRILOOP>, oracle_refs, &Clock, ctx) → Coin<USDSUI>
  → assert vault.version == CURRENT
  → live_nav = mark_nav_conservative(vault, oracle_refs, clock)
  → assets = floor(shares_in * live_nav / total_shares)           // round down → never over-pays
  → if state != Idle: assets -= withdraw_fee_bps (anti-griefing only)
  → assert assets <= idle_usdsui.value()  (else EInsufficientBuffer — MVP no queue; v1 queue)
  → burn shares; payout from idle_usdsui
```

`oracle_refs` = the Pyth price-info object(s) + Predict SVI oracle needed to mark the in-loop legs. If any is stale > 90s, `mark_nav_conservative` aborts `EOracleStale` → deposit/withdraw paused (fail loud) rather than priced wrong. Fallback during oracle outage = wait, not mis-price (acceptable: outage is rare; safety > liveness for the *entry* path, unlike deleverage).

---

## 6. NAV, Fair Pricing & LTV Math (`triloop::ltv`, `triloop::nav`)

### 6.1 Worst-case payoff floor (the shared primitive)

For a Predict range `[L, U]` with notional `N`:
- If oracle settles outside `[L, U]`: payoff = 0 (premium kept as loss buffer).
- If inside: payoff in `[0, N]` per range geometry.
- **Floor**: `payoff_floor = N * (1 - range_width / 2σ)` — a conservative *lower bound* on redemption value; configurable; falls back to 0 if SVI feeder stale > 90s.

All arithmetic in `u128` intermediates, saturating on overflow. See `references/ltv-math.md` (TODO post-MVP).

### 6.2 Conservative live NAV (F1 — fair any-time entry/exit)

```
live_nav_conservative =
      idle_usdsui
    + iron_bank_collateral_value(receipt, CF-adjusted)   // read on-chain
    + payoff_floor                                        // conservative lower bound, NOT mark
    − margin_debt(incl. accrued interest)                 // read on-chain
```

**Fairness invariant (why this is GTM-safe):** because `live_nav_conservative ≤ true_nav` always (floor ≤ true payoff), and shares round **down** in both directions:
- a depositor receives `floor(amount * shares / live_nav)` shares — priced off an *under*-estimate ⇒ gets **no more** shares than fair ⇒ **cannot dilute** existing LPs;
- a withdrawer receives `floor(shares * live_nav / total)` assets — off an under-estimate ⇒ takes **no more** than fair ⇒ **cannot drain**.

The gap `(true_nav − live_nav_conservative)` (unrealized upside) is only crystallized at **settle**, then split pro-rata across whoever holds shares at that moment. No entrant can capture it by timing; no leaver can pre-empt it. → any-time deposit/withdraw with **zero** lock-out and **zero** reliance on punitive fees. The legacy 0.1% in-loop withdraw fee remains only as flash-in-out anti-griefing.

> `keeper_reserve` and `insurance_fund` are **excluded** from `live_nav` (they are not LP equity) — they back operations / loss, respectively.

### 6.3 Bootstrap & rounding (F9)

First deposit mints `amount` shares minus a small **locked dead-shares** offset (sent to `0x0` / burned) so `total_shares` can never be driven to a manipulable tiny value (blocks the 4626 inflation/donation attack, threat-model V4). Every conversion rounds **down** (favors the vault / remaining LPs).

### 6.4 LTV post-condition (open / deleverage)

```
effective_collateral = iron_bank_value * CF + payoff_floor
current_ltv          = debt / effective_collateral            // u128, scaled 1e4
assert current_ltv <= ltv_limit_bps                           // ELtvExceeded
assert leverage_bps(supplied, borrowed) <= max_leverage_bps   // ELeverageExceeded
```

---

## 7. Events

| Event | Fields | Emitted by |
|-------|--------|------------|
| `Deposited` | `vault_id, lp, usdsui_in, shares_out, nav_after` | `vault::deposit` |
| `Withdrawn` | `vault_id, lp, shares_in, usdsui_out, fee` | `vault::withdraw` |
| `LoopOpened` | `vault_id, epoch, supplied, borrowed, range_id, payoff_floor, ltv_bps` | `vault::finalize_loop` |
| `LoopSettled` | `vault_id, epoch, surplus, perf_fee, mgmt_fee, settle_tip` | `vault::roll_or_settle` |
| `Deleveraged` | `vault_id, epoch, reason_code, ltv_before, ltv_after, bounty_paid` | `vault::deleverage_commit` |
| `KeeperReserveLow` | `vault_id, reserve_balance` | `vault::deleverage_commit` |
| `KillSwitched` | `vault_id, by, killed` | `admin::kill` / `unkill` |
| `ConfigProposed` | `vault_id, new_params, effective_at_ms` | `admin::propose_params` |
| `ConfigUpdated` | `vault_id, new_params` | `admin::execute_params` |

All events are indexed by `vault_id` (for `sui-indexer` consumption).

---

## 8. Error Codes

Constants in `triloop::errors`:

| Code | Name | Where |
|------|------|-------|
| 1 | `EWrongState` | state machine violation |
| 2 | `ELeverageExceeded` | post-condition |
| 3 | `ELtvExceeded` | post-condition |
| 4 | `EOracleStale` | margin/predict adapter |
| 5 | `EZeroShares` | deposit/withdraw rounding |
| 6 | `EEpochMismatch` | LoopPosition vs Vault |
| 7 | `ENotAdmin` | AdminCap check |
| 8 | `EKillSwitch` | trading frozen |
| 9 | `EInsufficientPoolDepth` | margin guard |
| 10 | `EPredictManagerMismatch` | finalize provenance (F3) |
| 11 | `ENotStrategist` | StrategistCap check (open) |
| 12 | `EFeeBoundExceeded` | admin param > hard bound (F4) |
| 13 | `ELeverageBoundExceeded` | admin leverage > hard bound (F4) |
| 14 | `EInsufficientBuffer` | withdraw > idle float (MVP no queue) |
| 15 | `EWrongVersion` | vault.version != CURRENT (F5 upgrade gate) |
| 16 | `ETimelockNotElapsed` | execute_params before effective_at (F5/#5) |
| 17 | `EAlreadySettled` | double-settle race (threat-model V8) |

---

## 9. Security Considerations

### 9.1 Threat Model (summary; full doc → `docs/security/threat-model.md`)

| Vector | Mitigation |
|--------|-----------|
| Access control bypass | Loop **open** requires `StrategistCap` (discretionary). **settle/deleverage** are permissionless but fully bounded by post-condition LTV + `payoff_floor` + state machine — triggering grants only a deterministic action + tip, never fund discretion. `AdminCap` cannot move funds. |
| Integer overflow on leverage math | `u128` intermediates; saturating arithmetic in `ltv`. Property tests in `sui-tester`. |
| Object manipulation | `LoopPosition` is a hot potato (no abilities) → MUST be consumed in same PTB. Cross-PTB exfiltration impossible. |
| Economic exploit (NAV skim) | Withdraw fee during `InLoop`; NAV checkpoint only mutated by `roll_or_settle`/`mark_nav`; 1-block delay on share mint vs first NAV mark. |
| Oracle stale / gap | `EOracleStale` if `OracleSVIUpdated` age > 90s; kill switch tripable by `AdminCap` + by keeper bond. Cross-check Pyth on supply leg. |
| DoS via spam tiny deposits | `MIN_DEPOSIT` constant (e.g. 100 USDsui base units); share decimals tuned to 6. |
| Reentrancy across PTB | Sui object model + hot potato → N/A by construction; still assert `epoch` matches on every adapter call. |
| Predict payoff floor stale | If SVI feeder stale, `payoff_floor = 0` → LTV check tightens, conservative auto-deleverage triggers. |

### 9.2 Red-team checklist deferred to `sui-red-team` skill on core modules (`vault`, `ltv`). Full threat model: [`docs/security/threat-model.md`](../security/threat-model.md).

---

## 10. Integration with SUI Ecosystem

| Tool | Use | Skill |
|------|-----|-------|
| DeepBook V3 (spot) | Unwind FX hedge (dUSDC → USDsui) | `sui-deepbook` |
| `deepbook_margin` | Borrow dUSDC | `sui-deepbook` |
| DeepBook Predict | Range mint / redeem | `sui-deepbook` |
| `iron_bank` | USDsui collateral (supply/withdraw in client PTB) | (no skill yet; verify API) |
| Pyth | Cross-check oracle on collateral side | (via `deepbook_margin`) |
| `@mysten/sui` SDK | Client PTB builder, `Transaction` class | `sui-ts-sdk` |
| `@mysten/dapp-kit-react` | Wallet connect, deposit UX | `sui-frontend` |
| Custom indexer (Rust, optional v1) | Per-vault NAV/attribution history | `sui-indexer` |
| gRPC (primary) / GraphQL (frontend) | Read path; JSON-RPC deprecated | platform default |

DeepBook deps must be **explicit** in `Move.toml` (since v1.47).

---

## 11. Data Layer

| Need | Source |
|------|--------|
| Current vault NAV / state | gRPC `getObject(vault_id)` |
| Frontend listing + history | GraphQL beta (`events` filter on `LoopOpened/Settled`) |
| Multi-vault analytics / attribution dashboard | Custom indexer (Rust, post-MVP) — see `sui-indexer` |
| Oracle feed | Predict native SVI + Pyth cross-check |

JSON-RPC is **not** used (deprecated, Quorum Driver disabled).

---

## 12. Testing Strategy

| Layer | Tool | Coverage target |
|-------|------|-----------------|
| Unit (Move) | `sui move test` via `sui-tester` | 100% of `ltv`, `fees`, `vault` happy paths + error codes |
| Property (Move) | `#[random_test]` on `ltv::worst_case_payoff` | 10k iterations, no overflow / monotonicity |
| Integration | testnet PTB harness in TS | Open → deleverage → settle full flow on real iron_bank/margin/Predict |
| Monkey | `sui-tester` + manual: tiny deposits, max leverage, oracle gap, double-roll | Per `.claude/rules/test.md` |
| Red team | `sui-red-team` on `vault`, `ltv` | Pre-mainnet |
| Gas | `sui-dev-agents:gas` | Open-loop PTB < 50M gas |

---

## 13. Deployment Plan

1. **Devnet smoke** — package publish, single LP open/settle (mocked Predict if needed).
2. **Testnet** — deploy against live `iron_bank`/`deepbook_margin`/Predict; run keeper for 1 epoch; capture demo recording.
3. **Mainnet (post-Predict GA)** — staged with `UpgradeCap` held by 2/3 multisig; on-chain `set_params` timelock (ADR-6, e.g. 48h) live from launch; `version` gate enforced.
4. **Audit gate** — required between v1 and mainnet, not for hackathon.

Skill: `sui-deployer`.

---

## 14. Gas Optimization Notes

- Use `Balance<T>` internally; convert to `Coin<T>` only at entry/exit.
- Avoid dynamic field hot-lookup in inner loops — cache IDs at vault init.
- Mgmt fee accrual: **checkpoint at settle**, not per-block (split to `keeper_reserve` + treasury, §5.3).
- Conservative live NAV (§6.2) adds oracle reads to deposit/withdraw PTBs — keep the read set minimal (cache manager IDs; one Pyth refresh + one Predict floor calc). Acceptable cost for fair any-time entry.
- PTB pre-flight simulation client-side; split open/settle into 2 PTBs only if object-count limit hits (Risk §13).

---

## 15. Open Decisions (to confirm before `sui-developer` Phase 2)

| # | Question | Resolution (v0.2) |
|---|----------|----------------|
| 1 | Single fixed-3x strategy for MVP? | **Resolved: Yes** — matches BUSINESS_SPEC §7 MVP. |
| 2 | One `PredictManager` per vault or per epoch? | **Resolved: Per vault** (mainnet rationale §3.1) — *pending `[VERIFY]` Predict API*. Not "per-epoch as v1 refactor"; per-vault is the chosen long-term shape, isolation via bookkeeping. |
| 3 | Auto-roll at expiry or user-trigger? | **Resolved: Permissionless settle, no grace window** (decision #2). Tip-incentivized; admin kill switch covers legal posture. |
| 4 | Withdraw queue? | **Resolved: Skip MVP** — pro-rata from idle float + 0.1% in-loop fee; add queue v1 if in-loop liquidity thin. |
| 5 | Share decimals | **Resolved: 6** (matches USDsui). |
| 6 | Min deposit | **Resolved: 100 USDsui** base (DoS guard). |
| 7 | LTV limit bps | **Resolved: 8000** (80%) against payoff-floor-adjusted collateral. |
| 8 | Oracle staleness threshold | **Resolved: 90s** (matches BUSINESS_SPEC §13). |
| 9 | Insurance fund | **Resolved (GTM): two separate balances** — `keeper_reserve` (mgmt-fee-funded, pays deleverage bounty) + `insurance_fund` (perf-fee-funded, LP-loss backstop) until cap `X`. `X` still TBD but both balances exist in Vault from MVP. |
| 10 | Loop **open** authorization | **Resolved: `StrategistCap`-gated** (open carries strike/leverage discretion). |
| 11 | Predict `mint_range`/`redeem_permissionless` signatures + `PredictManager` object model | **OPEN / `[VERIFY]`** — unverified as of 2026-05-30 (see header warning). **Blocker for `sui-developer` Phase 2.** Resolve via `sui-decompile` of deployed testnet package or direct repo read. |
| 12 | NAV-based shares vs 1:1+drip | **Resolved: NAV-based**, priced at **conservative live NAV** (§6.2) for fair any-time entry/exit; dead-shares + round-down block 4626 inflation. |
| 13 | In-loop deposit policy (F1) | **Resolved (GTM): allowed any-time**, priced at conservative live NAV. Idle-only is a demo fallback, not target. |
| 14 | deleverage incentive when no surplus (F2) | **Resolved: fixed bounty from `keeper_reserve`** (mgmt-fee-funded), decoupled from surplus. |
| 15 | Governance flexibility vs LP trust (decision #5) | **Resolved: timelock + in-code hard bounds + `StrategyParams` as dynamic field** (add strategy slots without layout migration). |
| 16 | Upgrade gating (F5) | **Resolved: `version: u64` + per-entry assert; future fields via dynamic field.** |
| 17 | Insurance cap `X` value | **Open** — needs a number (e.g. % of TVL). |

---

## 15A. Architecture Decision Record (2026-05-30 mainnet review)

| ADR | Decision | Rationale | Rejected alternative |
|-----|----------|-----------|----------------------|
| ADR-1 | No Move adapter modules; 3-protocol calls in client PTB, bracketed by `open_loop_begin`/`finalize_loop` hot-potato | Minimal auditable Move surface; immune to per-protocol upgrade churn; atomicity from linear types | Thin adapter modules in Move (v0.1) — larger surface, imports 3 packages, each protocol upgrade risks our audit |
| ADR-2 | `BalanceManager` **and** `PredictManager` per-vault; epoch isolation via bookkeeping | Shared collateral hub (no transfer tax); avoids ~2000 shared-object lifecycles/yr. *(v2 cross-epoch netting also benefits but requires a positions-table refactor — F6; not a primary MVP justification, since MVP is one-loop-at-a-time.)* | Per-epoch `PredictManager` — operationally heavy; Hybrid — middle complexity for little gain |
| ADR-3 | NAV-based `Coin<VTRILOOP>`; **conservative live NAV** pricing (floor-based) for any-time entry/exit; dead-shares; round-down both ways | Fair multi-LP join/exit *at any time, any state* (GTM requirement for large allocators); floor ≤ true NAV + round-down ⇒ entrant can't dilute, leaver can't drain; blocks 4626 inflation | Idle-only deposit (kills UX/flexibility for DAO LPs); 1:1+drip (unfair in-loop); checkpoint-only NAV (stale-price dilution, F1) |
| ADR-4 | Keeper trust split by discretion **and funding source**: open = `StrategistCap`; settle = permissionless (tip from surplus); deleverage = permissionless (fixed bounty from `keeper_reserve`, mgmt-fee-funded) | Open is discretionary (gate). settle has surplus (tip works). deleverage triggers in loss → **no surplus**, so a surplus-tip would fail liveness exactly when needed (F2) → fund it from a dedicated reserve | Blanket-permissionless (anyone picks strikes); blanket-cap (SPOF); cap-with-grace (grace = liveness gap); deleverage-tip-from-surplus (zero tip in loss) |
| ADR-5 | Checkpoint fees at settle; **two reserves** (`keeper_reserve` ← mgmt fee, `insurance_fund` ← perf fee), both excluded from LP NAV | Gas-cheap; separates operational funding (keeper liveness) from LP-loss backstop — no semantic mixing | Per-block streaming (gas heavy); single fund for both (mixes keeper-pay with LP-insurance) |
| ADR-6 | Flexible-but-trustable governance: timelocked `set_params` + in-code hard bounds + `StrategyParams` as dynamic field | LPs can see/exit before changes (trust); admin can track market within ceilings (flexibility); strategy slots addable without layout migration | Immediate admin setters (no LP protection); hardcoded params (no flexibility); inline params (layout-locked) |
| ADR-7 | `version: u64` upgrade gate + future fields via dynamic field | Standard Sui upgradeable-shared-object pattern; first upgrade won't be layout-blocked (F5) | Inline-only fields (upgrade blocked) |

## 15B. Predict integration — research log (UNVERIFIED, 2026-05-30)

Captured from a gemini search; **codex could not corroborate (no network); gemini's sources were vague (`sui.io`) and it was quota-throttled.** Treat every line as a hypothesis to confirm against deployed `MystenLabs/deepbookv3` `packages/predict` source before coding. Recorded here so the next session doesn't re-derive from scratch.

- *Claimed* module layout: `predict::predict` (mint/market entry), `predict::predict_manager` (account/balance/position mgmt), `predict::oracle` (SVI model + settlement), `predict::market_key` (market identifiers), `predict::vault` (LP/PLP + max-payout accounting).
- *Claimed* `PredictManager`: shared object, **per-account** container (not per-market/epoch), wraps a `BalanceManager`, stores positions in a `Table` (`BinaryPosition` / `VerticalRange`), created via `predict::create_manager()`. → **codex flagged "wraps its own BalanceManager" as suspect — may *reference* an external shared BM instead.**
- *Claimed* signatures (do **not** hardcode):
  - `mint_range(manager: &mut PredictManager, market: &Market, lower_strike: u64, higher_strike: u64, amount: u64, clock: &Clock)`
  - `redeem_permissionless(manager: &mut PredictManager, market: &Market, range_key: RangeKey, clock: &Clock)` — payout → manager's BalanceManager.
- *Claimed* epoch handling: distinguish epochs via `RangeKey.expiry` within one manager (supports ADR-2 per-vault, **if true**).
- Hard dependency: `mint_range`/`redeem_permissionless` rely on `OracleSVI` freshness; stale > 90s → abort. Include oracle-freshness check in the PTB.

**Action for next session:** run `sui-decompile` on the deployed Predict testnet package (or read the repo at the `predict-testnet-*` branch) to confirm ADR-2 and the §5 `[VERIFY sig]` lines, then unblock `sui-developer` Phase 2.

---

## 16. Out of Scope (MVP)

- Multiple strategies (Conservative/Balanced/Aggressive) — v1.
- PLP variant (UC2) — v1.
- Structured note wrapper — v2.
- BTC-collateral variant — v2.
- Cross-vault keeper netting — v2.
- Governance token `TRILOOP` — v2.

---

## 17. References

- `BUSINESS_SPEC.md` (this repo) — product/market source of truth.
- `IDEA_REPORT.md` — judging-criteria mapping.
- SUI v1.72.2 Protocol 124 release notes (testnet).
- HANDBOOK — Sui Overflow 2026 DeepBook & Prediction Markets track.
- DeepBook V3 docs (CLOB + margin + Predict) via `sui-docs-query`.
- `iron_bank` package: TBD link from Move.toml.

---

*Spec status: v0.2, architecture review done. **Blocked on Predict API verification (§11/§15B) before `sui-developer` Phase 2.** After verify: `writing-plans` → `sui-developer`, then `sui-red-team` on `vault`/`ltv` before any mainnet step.*
