# TriLoop Move Core (Plan 1) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Build the self-contained, fully unit-tested Move core of the `triloop` package (errors, payoff-floor/LTV keystone math, fee math, conservative NAV + share math) for the DeepBook BTC Vault.

**Architecture:** Pure-function leaf modules with no external-package dependencies, so the keystone risk/NAV/share logic is testable with `sui move test` alone. The shared `Vault` object and the iron_bank/margin/Predict wiring (which need a live testnet harness + exact cross-package types) are deferred to Plan 1b (vault object) and Plan 2 (protocol/PTB integration). This plan locks the math the whole design rests on.

**Tech Stack:** Sui Move 2024 edition, `sui move test`, `#[test]` + `#[random_test]` (property tests). Design source: `docs/superpowers/specs/2026-06-18-deepbook-btc-vault-design.md`.

---

## File Structure

- `move/triloop/Move.toml` — package manifest (edition 2024, Sui dep).
- `move/triloop/sources/errors.move` — `triloop::errors`: abort code constants (one source of truth).
- `move/triloop/sources/ltv.move` — `triloop::ltv`: `worst_case_payoff_floor`, `leverage_bps`, `ltv_bps`, post-condition asserts. The keystone.
- `move/triloop/sources/fees.move` — `triloop::fees`: mgmt-fee accrual + perf-fee + keeper/insurance split math.
- `move/triloop/sources/nav.move` — `triloop::nav`: `live_nav_conservative` + `shares_for_deposit` / `assets_for_withdraw` (round-down, dead-shares).
- `move/triloop/tests/ltv_tests.move`, `tests/fees_tests.move`, `tests/nav_tests.move` — unit + property tests.

All five modules are pure (`u64`/`u128` in, `u64`/`u128`/`bool` out) — no `Balance`, no objects, no external packages. Position values (iron_bank value, margin debt, payoff floor) are passed in as plain integers; Plan 1b reads them from real objects and calls these functions.

**Scaling constants (used throughout):** `BPS_SCALE = 10_000` (basis points). All USD amounts are 6-decimal raw `u64` (DBUSDC/DUSDC = $1, 1e6 = $1).

---

## Task 1: Package scaffold

**Files:**
- Create: `move/triloop/Move.toml`
- Create: `move/triloop/sources/errors.move`

- [ ] **Step 1: Create the package manifest**

`move/triloop/Move.toml`:
```toml
[package]
name = "triloop"
edition = "2024.beta"

[dependencies]
Sui = { git = "https://github.com/MystenLabs/sui.git", subdir = "crates/sui-framework/packages/sui-framework", rev = "framework/testnet" }

[addresses]
triloop = "0x0"
```

- [ ] **Step 2: Create the errors module**

`move/triloop/sources/errors.move`:
```move
module triloop::errors;

const EWrongState: u64 = 1;
const ELeverageExceeded: u64 = 2;
const ELtvExceeded: u64 = 3;
const EOracleStale: u64 = 4;
const EZeroShares: u64 = 5;
const EEpochMismatch: u64 = 6;
const ENotAdmin: u64 = 7;
const EKillSwitch: u64 = 8;
const EPredictManagerMismatch: u64 = 10;
const ENotStrategist: u64 = 11;
const EFeeBoundExceeded: u64 = 12;
const ELeverageBoundExceeded: u64 = 13;
const EInsufficientBuffer: u64 = 14;
const EWrongVersion: u64 = 15;
const EAlreadySettled: u64 = 17;

public fun wrong_state(): u64 { EWrongState }
public fun leverage_exceeded(): u64 { ELeverageExceeded }
public fun ltv_exceeded(): u64 { ELtvExceeded }
public fun oracle_stale(): u64 { EOracleStale }
public fun zero_shares(): u64 { EZeroShares }
public fun epoch_mismatch(): u64 { EEpochMismatch }
public fun not_admin(): u64 { ENotAdmin }
public fun kill_switch(): u64 { EKillSwitch }
public fun predict_manager_mismatch(): u64 { EPredictManagerMismatch }
public fun not_strategist(): u64 { ENotStrategist }
public fun fee_bound_exceeded(): u64 { EFeeBoundExceeded }
public fun leverage_bound_exceeded(): u64 { ELeverageBoundExceeded }
public fun insufficient_buffer(): u64 { EInsufficientBuffer }
public fun wrong_version(): u64 { EWrongVersion }
public fun already_settled(): u64 { EAlreadySettled }
```

- [ ] **Step 3: Verify it builds**

Run: `cd move/triloop && sui move build`
Expected: builds with no errors (unused-constant warnings are acceptable; the getters suppress them).

- [ ] **Step 4: Commit**

```bash
git add move/triloop/Move.toml move/triloop/sources/errors.move
git commit -m "feat(triloop): package scaffold + error codes"
```

---

## Task 2: LTV keystone — `worst_case_payoff_floor`

**Files:**
- Create: `move/triloop/sources/ltv.move`
- Test: `move/triloop/tests/ltv_tests.move`

The payoff floor is a conservative lower bound on a Predict range's redemption value:
`floor = notional * max(0, BPS_SCALE - width_factor_bps) / BPS_SCALE`, where `width_factor_bps` encodes `range_width / (2σ)` (computed off-chain, passed in, clamped to `[0, BPS_SCALE]`). Stale oracle ⇒ caller passes `width_factor_bps = BPS_SCALE` ⇒ floor = 0.

- [ ] **Step 1: Write the failing test**

`move/triloop/tests/ltv_tests.move`:
```move
#[test_only]
module triloop::ltv_tests;

use triloop::ltv;

const BPS: u64 = 10_000;

#[test]
fun floor_zero_width_is_full_notional() {
    // width_factor 0 => floor == notional
    assert!(ltv::worst_case_payoff_floor(1_000_000, 0) == 1_000_000, 0);
}

#[test]
fun floor_full_width_is_zero() {
    // width_factor == BPS (stale/degenerate) => floor 0
    assert!(ltv::worst_case_payoff_floor(1_000_000, BPS) == 0, 0);
}

#[test]
fun floor_half_width_is_half() {
    assert!(ltv::worst_case_payoff_floor(1_000_000, BPS / 2) == 500_000, 0);
}

#[test]
fun floor_clamps_over_bps() {
    // width_factor > BPS clamps to 0, never underflows
    assert!(ltv::worst_case_payoff_floor(1_000_000, BPS + 5_000) == 0, 0);
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `cd move/triloop && sui move test ltv_`
Expected: FAIL — `triloop::ltv` / `worst_case_payoff_floor` not found.

- [ ] **Step 3: Write minimal implementation**

`move/triloop/sources/ltv.move`:
```move
module triloop::ltv;

const BPS_SCALE: u64 = 10_000;

/// Conservative lower bound on a Predict range's redemption value.
/// `width_factor_bps` (range_width / 2σ, computed off-chain) clamped to [0, BPS_SCALE].
/// Stale oracle => caller passes BPS_SCALE => floor 0.
public fun worst_case_payoff_floor(notional: u64, width_factor_bps: u64): u64 {
    let w = if (width_factor_bps > BPS_SCALE) { BPS_SCALE } else { width_factor_bps };
    let keep = BPS_SCALE - w; // in [0, BPS_SCALE]
    (((notional as u128) * (keep as u128)) / (BPS_SCALE as u128)) as u64
}
```

- [ ] **Step 4: Run test to verify it passes**

Run: `cd move/triloop && sui move test ltv_`
Expected: PASS (4 tests).

- [ ] **Step 5: Commit**

```bash
git add move/triloop/sources/ltv.move move/triloop/tests/ltv_tests.move
git commit -m "feat(triloop): payoff-floor keystone math"
```

---

## Task 3: LTV — `leverage_bps`, `ltv_bps`, post-condition asserts

**Files:**
- Modify: `move/triloop/sources/ltv.move`
- Modify: `move/triloop/tests/ltv_tests.move`

`leverage_bps = (collateral + borrowed) / collateral` in bps. `ltv_bps = borrowed / (collateral + payoff_floor)` in bps. Both round **up** (conservative — overstates risk). `assert_within_bounds` aborts on breach.

- [ ] **Step 1: Write the failing tests (append)**

Append to `move/triloop/tests/ltv_tests.move`:
```move
#[test]
fun leverage_3x() {
    // collateral 100, borrowed 200 => total 300 => 3.0000x => 30000 bps
    assert!(ltv::leverage_bps(100, 200) == 30_000, 0);
}

#[test]
fun ltv_basic_rounds_up() {
    // borrowed 80, collateral 0, floor 100 => 80/100 = 8000 bps
    assert!(ltv::ltv_bps(80, 0, 100) == 8_000, 0);
}

#[test]
fun ltv_zero_effective_collateral_is_max() {
    // no collateral, no floor => saturate to u64 max sentinel (never passes a bound)
    assert!(ltv::ltv_bps(1, 0, 0) == ltv::ltv_max_sentinel(), 0);
}

#[test]
fun assert_within_bounds_passes_when_ok() {
    ltv::assert_within_bounds(100, 200, 100, 50_000, 9_000); // lev 30000<=50000, ltv 200/200=10000... 
}

#[test]
#[expected_failure(abort_code = 3)] // ELtvExceeded; numeric literal — abort originates in triloop::ltv, not triloop::errors
fun assert_within_bounds_aborts_on_ltv() {
    // borrowed 200, collateral 100, floor 0 => ltv 200/100 = 20000 > 9000
    ltv::assert_within_bounds(100, 200, 0, 50_000, 9_000);
}
```
NOTE: fix `assert_within_bounds_passes_when_ok` inputs so LTV passes: use floor large enough. Replace its body with:
```move
    ltv::assert_within_bounds(100, 200, 300, 50_000, 9_000); // ltv 200/400=5000<=9000, lev 30000<=50000
```

- [ ] **Step 2: Run to verify failure**

Run: `cd move/triloop && sui move test ltv_`
Expected: FAIL — `leverage_bps`/`ltv_bps`/`assert_within_bounds`/`ltv_max_sentinel` not found.

- [ ] **Step 3: Implement (append to `ltv.move`)**

Append to `move/triloop/sources/ltv.move`:
```move
use triloop::errors;

const LTV_MAX_SENTINEL: u64 = 18_446_744_073_709_551_615; // u64::MAX

public fun ltv_max_sentinel(): u64 { LTV_MAX_SENTINEL }

/// (collateral + borrowed)/collateral in bps, rounded up. collateral 0 => sentinel.
public fun leverage_bps(collateral: u64, borrowed: u64): u64 {
    if (collateral == 0) return LTV_MAX_SENTINEL;
    let num = ((collateral as u128) + (borrowed as u128)) * (BPS_SCALE as u128);
    div_round_up(num, collateral as u128)
}

/// borrowed / (collateral + payoff_floor) in bps, rounded up. effective 0 => sentinel.
public fun ltv_bps(borrowed: u64, collateral: u64, payoff_floor: u64): u64 {
    let eff = (collateral as u128) + (payoff_floor as u128);
    if (eff == 0) return LTV_MAX_SENTINEL;
    div_round_up((borrowed as u128) * (BPS_SCALE as u128), eff)
}

public fun assert_within_bounds(
    collateral: u64,
    borrowed: u64,
    payoff_floor: u64,
    max_leverage_bps: u64,
    ltv_limit_bps: u64,
) {
    assert!(leverage_bps(collateral, borrowed) <= max_leverage_bps, errors::leverage_exceeded());
    assert!(ltv_bps(borrowed, collateral, payoff_floor) <= ltv_limit_bps, errors::ltv_exceeded());
}

fun div_round_up(num: u128, den: u128): u64 {
    (((num + den - 1) / den)) as u64
}
```

- [ ] **Step 4: Run to verify pass**

Run: `cd move/triloop && sui move test ltv_`
Expected: PASS (all ltv tests).

- [ ] **Step 5: Property test — floor never exceeds notional, never aborts**

Append to `move/triloop/tests/ltv_tests.move`:
```move
#[random_test]
fun prop_floor_le_notional(notional: u64, width: u64) {
    let f = ltv::worst_case_payoff_floor(notional, width);
    assert!(f <= notional, 0);
}
```

- [ ] **Step 6: Run property test**

Run: `cd move/triloop && sui move test prop_floor`
Expected: PASS (no overflow/underflow across random inputs).

- [ ] **Step 7: Commit**

```bash
git add move/triloop/sources/ltv.move move/triloop/tests/ltv_tests.move
git commit -m "feat(triloop): leverage/ltv post-condition + property tests"
```

---

## Task 4: Fee math

**Files:**
- Create: `move/triloop/sources/fees.move`
- Test: `move/triloop/tests/fees_tests.move`

`mgmt_fee = principal * mgmt_fee_bps_per_year * elapsed_ms / (BPS * MS_PER_YEAR)`, split: `to_keeper = mgmt_fee * keeper_share_bps / BPS`, rest to treasury. `perf_fee = max(0, surplus) * perf_fee_bps / BPS`. In-code hard bounds enforced by `assert_fee_bounds`.

- [ ] **Step 1: Write failing tests**

`move/triloop/tests/fees_tests.move`:
```move
#[test_only]
module triloop::fees_tests;

use triloop::fees;

const MS_PER_YEAR: u64 = 31_536_000_000;

#[test]
fun mgmt_fee_one_percent_full_year() {
    // 1_000_000 principal, 100 bps/yr, 1 year => 10_000
    assert!(fees::mgmt_fee(1_000_000, 100, MS_PER_YEAR) == 10_000, 0);
}

#[test]
fun mgmt_fee_zero_elapsed() {
    assert!(fees::mgmt_fee(1_000_000, 100, 0) == 0, 0);
}

#[test]
fun mgmt_split_keeper_half() {
    // fee 10_000, keeper_share 5000 bps => 5000 keeper, 5000 treasury
    let (k, t) = fees::split_mgmt(10_000, 5_000);
    assert!(k == 5_000 && t == 5_000, 0);
}

#[test]
fun perf_fee_fifteen_percent() {
    assert!(fees::perf_fee(100_000, 1_500) == 15_000, 0);
}

#[test]
#[expected_failure(abort_code = 12)] // EFeeBoundExceeded; numeric literal — abort originates in triloop::fees
fun perf_bound_rejected() {
    fees::assert_fee_bounds(2_500, 100); // perf 2500 > MAX_PERF_FEE_BOUND 2000
}
```

- [ ] **Step 2: Run to verify failure**

Run: `cd move/triloop && sui move test fees_`
Expected: FAIL — module not found.

- [ ] **Step 3: Implement**

`move/triloop/sources/fees.move`:
```move
module triloop::fees;

use triloop::errors;

const BPS_SCALE: u64 = 10_000;
const MS_PER_YEAR: u64 = 31_536_000_000;
const MAX_PERF_FEE_BOUND: u64 = 2_000; // 20%
const MAX_MGMT_FEE_BOUND: u64 = 300;   // 3%/yr

/// Pro-rated management fee on `principal` for `elapsed_ms`.
public fun mgmt_fee(principal: u64, mgmt_fee_bps_per_year: u64, elapsed_ms: u64): u64 {
    let num = (principal as u128) * (mgmt_fee_bps_per_year as u128) * (elapsed_ms as u128);
    let den = (BPS_SCALE as u128) * (MS_PER_YEAR as u128);
    (num / den) as u64
}

/// Split a mgmt fee into (keeper_reserve, treasury) by keeper_share_bps.
public fun split_mgmt(fee: u64, keeper_share_bps: u64): (u64, u64) {
    let k = (((fee as u128) * (keeper_share_bps as u128)) / (BPS_SCALE as u128)) as u64;
    (k, fee - k)
}

/// Performance fee on a non-negative surplus.
public fun perf_fee(surplus: u64, perf_fee_bps: u64): u64 {
    (((surplus as u128) * (perf_fee_bps as u128)) / (BPS_SCALE as u128)) as u64
}

/// Hard in-code bounds the timelock can never exceed.
public fun assert_fee_bounds(perf_fee_bps: u64, mgmt_fee_bps_per_year: u64) {
    assert!(perf_fee_bps <= MAX_PERF_FEE_BOUND, errors::fee_bound_exceeded());
    assert!(mgmt_fee_bps_per_year <= MAX_MGMT_FEE_BOUND, errors::fee_bound_exceeded());
}
```

- [ ] **Step 4: Run to verify pass**

Run: `cd move/triloop && sui move test fees_`
Expected: PASS (5 tests).

- [ ] **Step 5: Commit**

```bash
git add move/triloop/sources/fees.move move/triloop/tests/fees_tests.move
git commit -m "feat(triloop): fee accrual + split + hard bounds"
```

---

## Task 5: Conservative NAV + share math

**Files:**
- Create: `move/triloop/sources/nav.move`
- Test: `move/triloop/tests/nav_tests.move`

`live_nav = idle_dbusdc + ironbank_value + payoff_floor + predict_dusdc - margin_debt` (saturating at 0 if debt exceeds assets). `shares_for_deposit` and `assets_for_withdraw` round **down**; first deposit locks `DEAD_SHARES`.

- [ ] **Step 1: Write failing tests**

`move/triloop/tests/nav_tests.move`:
```move
#[test_only]
module triloop::nav_tests;

use triloop::nav;

#[test]
fun nav_sums_sleeves_minus_debt() {
    // idle 100, ib 50, floor 30, predict_dusdc 20, debt 40 => 160
    assert!(nav::live_nav(100, 50, 30, 20, 40) == 160, 0);
}

#[test]
fun nav_saturates_at_zero() {
    assert!(nav::live_nav(10, 0, 0, 0, 999) == 0, 0);
}

#[test]
fun first_deposit_locks_dead_shares() {
    // total_shares 0 => shares = amount - DEAD_SHARES, dead shares retained
    let s = nav::shares_for_deposit(1_000_000, 0, 0);
    assert!(s == 1_000_000 - nav::dead_shares(), 0);
}

#[test]
fun deposit_rounds_down() {
    // amount 100, total_shares 300, nav 301 => floor(100*300/301)=99
    assert!(nav::shares_for_deposit(100, 300, 301) == 99, 0);
}

#[test]
fun withdraw_rounds_down() {
    // shares 100, total_shares 300, nav 299 => floor(100*299/300)=99
    assert!(nav::assets_for_withdraw(100, 300, 299) == 99, 0);
}

#[test]
#[expected_failure(abort_code = 5)] // EZeroShares; numeric literal — abort originates in triloop::nav
fun zero_share_deposit_aborts() {
    nav::shares_for_deposit(0, 300, 300); // 0 shares minted => abort
}
```

- [ ] **Step 2: Run to verify failure**

Run: `cd move/triloop && sui move test nav_`
Expected: FAIL — module not found.

- [ ] **Step 3: Implement**

`move/triloop/sources/nav.move`:
```move
module triloop::nav;

use triloop::errors;

const DEAD_SHARES: u64 = 1_000;

public fun dead_shares(): u64 { DEAD_SHARES }

/// Conservative live NAV (raw 6-decimal USD). Saturates at 0 if debt exceeds assets.
public fun live_nav(
    idle_dbusdc: u64,
    ironbank_value: u64,
    payoff_floor: u64,
    predict_dusdc: u64,
    margin_debt: u64,
): u128 {
    let assets = (idle_dbusdc as u128) + (ironbank_value as u128)
        + (payoff_floor as u128) + (predict_dusdc as u128);
    let debt = margin_debt as u128;
    if (debt >= assets) { 0 } else { assets - debt }
}

/// Shares to mint for a deposit. First deposit (total_shares 0) locks DEAD_SHARES.
/// Subsequent deposits priced off conservative NAV, rounded down. Aborts EZeroShares on 0.
public fun shares_for_deposit(amount: u64, total_shares: u64, live_nav: u128): u64 {
    let shares = if (total_shares == 0) {
        assert!(amount > DEAD_SHARES, errors::zero_shares());
        amount - DEAD_SHARES
    } else {
        assert!(live_nav > 0, errors::zero_shares());
        (((amount as u128) * (total_shares as u128)) / live_nav) as u64
    };
    assert!(shares > 0, errors::zero_shares());
    shares
}

/// Assets returned for burning `shares`, rounded down.
public fun assets_for_withdraw(shares: u64, total_shares: u64, live_nav: u128): u64 {
    assert!(total_shares > 0, errors::zero_shares());
    (((shares as u128) * live_nav) / (total_shares as u128)) as u64
}
```

- [ ] **Step 4: Run to verify pass**

Run: `cd move/triloop && sui move test nav_`
Expected: PASS (6 tests).

- [ ] **Step 5: Property test — deposit then full withdraw never returns more than deposited (no drain)**

Append to `move/triloop/tests/nav_tests.move`:
```move
#[random_test]
fun prop_no_drain_single_lp(amount: u64) {
    // bound inputs to realistic range to avoid u128 overflow in test
    let amt = (amount % 1_000_000_000) + nav::dead_shares() + 1;
    let nav_val = amt as u128; // nav == deposit for a single LP, idle only
    let shares = nav::shares_for_deposit(amt, 0, 0);
    let total = shares + nav::dead_shares();
    let out = nav::assets_for_withdraw(shares, total, nav_val);
    assert!(out <= amt, 0); // never get back more than put in
}
```

- [ ] **Step 6: Run property test**

Run: `cd move/triloop && sui move test prop_no_drain`
Expected: PASS.

- [ ] **Step 7: Commit**

```bash
git add move/triloop/sources/nav.move move/triloop/tests/nav_tests.move
git commit -m "feat(triloop): conservative NAV + round-down share math + dead shares"
```

---

## Task 6: Full suite green + coverage gate

**Files:** none (verification task)

- [ ] **Step 1: Run the whole suite**

Run: `cd move/triloop && sui move test`
Expected: PASS — all ltv/fees/nav unit + property tests, 0 failures.

- [ ] **Step 2: Build clean**

Run: `cd move/triloop && sui move build`
Expected: compiles, no errors.

- [ ] **Step 3: Commit any cleanup**

```bash
git add -A && git commit -m "test(triloop): core suite green" --allow-empty
```

---

## Deferred to follow-on plans (named, not placeheld)

These need a live testnet harness and exact cross-package types, so they are **separate plans**, each producing testable software:

- **Plan 1b — `triloop::vault` shared object:** `Vault` struct (§3 of design), `VaultState`, `StrategyParams`/`PendingParams` dynamic fields, `vTriLoop` `Coin` + `TreasuryCap`, `deposit`/`withdraw` entry fns wiring Task 5 math to real `Balance<DBUSDC>`/`Balance<DUSDC>`, `AdminCap`/`StrategistCap`, kill switch, `version` gate. Tests via `sui::test_scenario`.
- **Plan 1c — `triloop::positions` + `record_and_check`:** `LoopPosition` hot potato, `open_loop_begin`/`finalize_loop`, the read-only-ref invariant (`record_and_check` taking `&MarginManager<DBTC,DBUSDC>` + Predict position), provenance asserts (§4 of design).
- **Plan 2 — protocol/PTB integration (testnet):** iron_bank `margin_pool::supply/withdraw` via `SupplierCap`; Predict `expiry_market::mint`(proof) / `redeem_settled` via the three caps; margin `borrow_base`/`repay_base`; keeper TS PTB builder; integration tests against live testnet IDs (design §9). Re-pin all IDs first.
- **Plan 3 — frontend:** deposit UX + full-stack status (`sui-frontend`).

---

## Self-Review

- **Spec coverage (this plan's scope):** payoff_floor keystone (design §5) → Task 2; LTV/leverage post-condition (§4) → Task 3; fee accrual + bounds (§3 StrategyParams, §5) → Task 4; conservative NAV + round-down + dead-shares fairness (§5) → Task 5; error codes (§4 flows) → Task 1. Vault object / custody / protocol wiring (§3/§4) → explicitly deferred to Plan 1b/1c/2. No in-scope requirement left unimplemented.
- **Placeholder scan:** none — every step has complete code/commands. The one inline correction (Task 3 Step 1 `assert_within_bounds_passes_when_ok` inputs) is spelled out, not a TODO.
- **Type consistency:** `worst_case_payoff_floor(notional, width_factor_bps)`, `leverage_bps(collateral, borrowed)`, `ltv_bps(borrowed, collateral, payoff_floor)`, `live_nav(idle, ib, floor, predict_dusdc, debt)`, `shares_for_deposit(amount, total_shares, live_nav)`, `assets_for_withdraw(shares, total_shares, live_nav)` — names/arg-orders consistent between sources and tests. `errors::*` getter names match the abort codes referenced in `#[expected_failure]`.
- **Note on `#[random_test]`/`#[expected_failure(abort_code=...)]` (VERIFIED on sui 1.73.1, 2026-06-18):**
  - `edition = "2024.beta"` builds clean (so does `"2024"`). `#[random_test]` works as written.
  - **`abort_code = triloop::errors::EXxx` qualified-path form is WRONG here** — not a syntax issue (it compiles) but a *semantic* one: `abort_code = M::E` also asserts the abort *originates in module M*. Our error consts live in `triloop::errors` but the `assert!`s run in `triloop::ltv`/`fees`/`nav`, so the origin module mismatches → "Test did not error as expected". Empirically reproduced.
  - **Fix applied throughout this plan:** use the **numeric literal** form `abort_code = <N>` (module-agnostic, checks code only), with a comment naming the error const. Codes: `ELtvExceeded=3`, `EFeeBoundExceeded=12`, `EZeroShares=5` (see `errors.move`). Alternative if origin-checking is desired: `abort_code = triloop::errors::EXxx, location = triloop::<module>`.
