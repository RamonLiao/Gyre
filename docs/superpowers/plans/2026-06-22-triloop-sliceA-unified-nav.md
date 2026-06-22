# Slice A — Unified multi-leg NAV Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Replace the one-leg-per-vault fence with a single LP entry that prices off all installed legs, activate epoch replay-defense, and make risk limits a vault property snapshotted at loop-open.

**Architecture:** A new `triloop::lp` module becomes the sole LP deposit/withdraw entry, reading iron_bank exact value (shared `&MarginPool<Q>`) + predict df-mark and feeding both to the already-multi-leg `vault::deposit/withdraw`. `LoopPosition` snapshots vault risk limits at open; `finalize_loop` bumps `epoch`. The per-leg modules keep only install + StrategistCap rebalance.

**Tech Stack:** Sui Move 2024, `sui move test`/`build` (sui 1.73.1+ local; testnet redeploy-fresh).

## Global Constraints

- Spec: `docs/superpowers/specs/2026-06-22-triloop-sliceA-unified-nav-design.md`.
- All work in `move/triloop/`. Run `sui move test` after every code task; `sui move build` after the e2e-only `lp` module.
- `lp.move`, `ironbank.move`, `predict.move` import external types → **build + e2e only, NOT unit-testable**. All unit-testable logic stays in `vault`/`nav`/`positions`/`ltv`.
- Adapter pattern preserved: external-type imports stay confined to `*_adapter` + `lp`/`ironbank`/`predict`.
- `lp` is **orchestration-only, zero arithmetic** (F6).
- `&MarginPool<Q>` is always **immutable** `&` (F3).
- `bump_epoch` reachable **only** from `finalize_loop` (F4).
- Conform to existing style: `errors::foo()` helper accessors, `public(package)` for cross-module-internal, AdminCap-gated admin fns take `_: &AdminCap` first.
- Vault struct field add ⇒ **testnet redeploy-fresh, no in-place upgrade** (F1) — document in `move-notes.md`.
- Risk-limit defaults: `max_leverage_bps = 30_000` (3×), `ltv_limit_bps = 8_000` (80%). `MAX_LEVERAGE_CEIL = 100_000`.

---

### Task 1: Vault risk-limit fields + setter + `EInvalidLimit`

**Files:**
- Modify: `move/triloop/sources/errors.move` (add `EInvalidLimit = 24` + `invalid_limit()`)
- Modify: `move/triloop/sources/vault.move` (struct fields, `create` params, `set_risk_limits`, getters)
- Modify: `move/triloop/tests/vault_tests.move` (update all `create` callsites + new tests)
- Modify: `move/triloop/tests/positions_tests.move`, `move/triloop/tests/vault_ironbank_tests.move` (update `create` callsites only)

**Interfaces:**
- Produces:
  - `vault::create<Quote,Sleeve>(treasury: TreasuryCap<SHARE>, max_leverage_bps: u64, ltv_limit_bps: u64, ctx)`
  - `vault::set_risk_limits<Q,S>(_: &AdminCap, vault: &mut Vault<Q,S>, max_leverage_bps: u64, ltv_limit_bps: u64)`
  - `vault::max_leverage_bps<Q,S>(&Vault): u64`, `vault::ltv_limit_bps<Q,S>(&Vault): u64`
  - `errors::invalid_limit(): u64` (= 24)

- [ ] **Step 1: Write failing test** — append to `move/triloop/tests/vault_tests.move`:

```move
#[test]
fun create_sets_risk_limits() {
    let mut sc = ts::begin(@0xA);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), 30_000, 8_000, sc.ctx());
    sc.next_tx(@0xA);
    let v = sc.take_shared<Vault<USDC, DUSDC>>();
    assert!(vault::max_leverage_bps(&v) == 30_000, 0);
    assert!(vault::ltv_limit_bps(&v) == 8_000, 1);
    ts::return_shared(v);
    sc.end();
}

#[test]
fun set_risk_limits_updates() {
    let mut sc = ts::begin(@0xA);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), 30_000, 8_000, sc.ctx());
    sc.next_tx(@0xA);
    let cap = sc.take_from_sender<AdminCap>();
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    vault::set_risk_limits(&cap, &mut v, 20_000, 5_000);
    assert!(vault::max_leverage_bps(&v) == 20_000, 0);
    assert!(vault::ltv_limit_bps(&v) == 5_000, 1);
    ts::return_shared(v);
    sc.return_to_sender(cap);
    sc.end();
}

#[test, expected_failure(abort_code = 24)] // EInvalidLimit
fun set_risk_limits_rejects_bad_ltv() {
    let mut sc = ts::begin(@0xA);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), 30_000, 8_000, sc.ctx());
    sc.next_tx(@0xA);
    let cap = sc.take_from_sender<AdminCap>();
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    vault::set_risk_limits(&cap, &mut v, 30_000, 10_001); // ltv > 10_000
    abort 0
}
```

Ensure `AdminCap` is imported in `vault_tests.move`'s `use triloop::vault::{...}` (add if missing).

- [ ] **Step 2: Run, verify fail** — `cd move/triloop && sui move test create_sets_risk_limits` → FAIL (arity mismatch on `create`).

- [ ] **Step 3: Implement** — in `errors.move`, after line 25 add `const EInvalidLimit: u64 = 24;` and after line 49 add `public fun invalid_limit(): u64 { EInvalidLimit }`.

  In `vault.move`: add a const near line 13: `const MAX_LEVERAGE_CEIL: u64 = 100_000;`. Add two fields to `Vault` struct (after `epoch: u64,`):
```move
    max_leverage_bps: u64,
    ltv_limit_bps: u64,
```
  Change `create` (line 35) signature + initializer:
```move
public fun create<Quote, Sleeve>(
    treasury: TreasuryCap<SHARE>,
    max_leverage_bps: u64,
    ltv_limit_bps: u64,
    ctx: &mut TxContext,
) {
    assert!(ltv_limit_bps <= 10_000 && max_leverage_bps >= 10_000
        && max_leverage_bps <= MAX_LEVERAGE_CEIL, errors::invalid_limit());
    let vault = Vault<Quote, Sleeve> {
        // ...existing fields...
        max_leverage_bps,
        ltv_limit_bps,
        // ...
    };
    // ...unchanged transfer/share...
}
```
  Add getters near the other getters (line 76):
```move
public fun max_leverage_bps<Q, S>(v: &Vault<Q, S>): u64 { v.max_leverage_bps }
public fun ltv_limit_bps<Q, S>(v: &Vault<Q, S>): u64 { v.ltv_limit_bps }
```
  Add setter near `kill`/`resume` (line 202):
```move
public fun set_risk_limits<Q, S>(
    _: &AdminCap, vault: &mut Vault<Q, S>, max_leverage_bps: u64, ltv_limit_bps: u64,
) {
    assert!(ltv_limit_bps <= 10_000 && max_leverage_bps >= 10_000
        && max_leverage_bps <= MAX_LEVERAGE_CEIL, errors::invalid_limit());
    vault.max_leverage_bps = max_leverage_bps;
    vault.ltv_limit_bps = ltv_limit_bps;
}
```

- [ ] **Step 4: Update every existing `create` callsite** — in `vault_tests.move` (lines 18,38,...,344), `positions_tests.move` (14,88,90), `vault_ironbank_tests.move` (16): add `, 30_000, 8_000` before `, sc.ctx()`. Example: `vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), 30_000, 8_000, sc.ctx());`. (positions_tests line 88/90 create two vaults — both updated.)

- [ ] **Step 5: Run all tests** — `sui move test` → all existing + 3 new PASS.

- [ ] **Step 6: Commit**

```bash
git add move/triloop/sources/errors.move move/triloop/sources/vault.move move/triloop/tests/
git commit -m "feat(triloop): vault risk-limit fields + set_risk_limits + EInvalidLimit (Slice A CF-5 storage)"
```

---

### Task 2: Snapshot risk limits into `LoopPosition`; drop limit params

**Files:**
- Modify: `move/triloop/sources/positions.move`
- Modify: `move/triloop/tests/positions_tests.move`

**Interfaces:**
- Consumes: `vault::max_leverage_bps`, `vault::ltv_limit_bps` (Task 1).
- Produces:
  - `LoopPosition` gains fields `max_leverage_bps: u64`, `ltv_limit_bps: u64`.
  - `positions::record_and_check<Q,S>(pos: &LoopPosition, vault: &Vault<Q,S>, collateral, borrowed, payoff_floor, actual_manager_id)` — **no** limit params.
  - `positions::finalize_loop<Q,S>(vault: &mut Vault<Q,S>, pos: LoopPosition, collateral, borrowed, payoff_floor, actual_manager_id)` — **no** limit params.

- [ ] **Step 1: Write failing test** — append to `positions_tests.move` (uses the existing `setup`/helpers; mirror existing test scaffold for begin/cap/vault):

```move
#[test]
// Limits in force are snapshotted at open: loosening the vault AFTER open
// does not relax the gate for the open loop.
fun limits_snapshotted_at_open() {
    let mut sc = ts::begin(@0xA);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), 30_000, 8_000, sc.ctx());
    sc.next_tx(@0xA);
    let scap = sc.take_from_sender<StrategistCap>();
    let acap = sc.take_from_sender<AdminCap>();
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    let mgr = object::id_from_address(@0xA1);
    let pos = positions::open_loop_begin(&scap, &mut v, mgr); // snapshots 30_000 / 8_000
    vault::set_risk_limits(&acap, &mut v, 100_000, 10_000);   // loosen AFTER open
    // leverage_bps(10_000, 60_000) = 70_000 > snapshotted 30_000 -> still aborts
    positions::finalize_loop(&mut v, pos, 10_000, 60_000, 0, mgr);
    abort 0
}
```
Wrap with `#[expected_failure(abort_code = 2)]` (ELeverageExceeded) on the `#[test]` line.

- [ ] **Step 2: Run, verify fail** — `sui move test limits_snapshotted_at_open` → FAIL (arity mismatch: `open_loop_begin`/`finalize_loop` signatures).

- [ ] **Step 3: Implement** in `positions.move`:
  - `LoopPosition` struct (line 13) add two fields:
```move
public struct LoopPosition {
    vault_id: ID,
    epoch: u64,
    expected_manager_id: ID,
    max_leverage_bps: u64,
    ltv_limit_bps: u64,
}
```
  - `open_loop_begin` (line 21) stamps from vault:
```move
public fun open_loop_begin<Quote, Sleeve>(
    _: &StrategistCap, vault: &mut Vault<Quote, Sleeve>, expected_manager_id: ID,
): LoopPosition {
    let vault_id = object::id(vault);
    let epoch = vault::epoch(vault);
    let max_leverage_bps = vault::max_leverage_bps(vault);
    let ltv_limit_bps = vault::ltv_limit_bps(vault);
    vault::start_loop(vault);
    LoopPosition { vault_id, epoch, expected_manager_id, max_leverage_bps, ltv_limit_bps }
}
```
  - `record_and_check` (line 36): drop the two limit params, read from `pos`:
```move
public fun record_and_check<Quote, Sleeve>(
    pos: &LoopPosition, vault: &Vault<Quote, Sleeve>,
    collateral: u64, borrowed: u64, payoff_floor: u64, actual_manager_id: ID,
) {
    assert!(pos.vault_id == object::id(vault), errors::vault_mismatch());
    assert!(pos.epoch == vault::epoch(vault), errors::epoch_mismatch());
    assert!(actual_manager_id == pos.expected_manager_id, errors::predict_manager_mismatch());
    ltv::assert_within_bounds(collateral, borrowed, payoff_floor,
        pos.max_leverage_bps, pos.ltv_limit_bps);
}
```
  - `finalize_loop` (line 57): drop limit params; update destructure to include new fields; call `record_and_check` without limits:
```move
public fun finalize_loop<Quote, Sleeve>(
    vault: &mut Vault<Quote, Sleeve>, pos: LoopPosition,
    collateral: u64, borrowed: u64, payoff_floor: u64, actual_manager_id: ID,
) {
    record_and_check(&pos, vault, collateral, borrowed, payoff_floor, actual_manager_id);
    let LoopPosition { vault_id: _, epoch: _, expected_manager_id: _,
        max_leverage_bps: _, ltv_limit_bps: _ } = pos;
    vault::end_loop(vault);
}
```

- [ ] **Step 4: Migrate existing positions_tests callsites** — remove the trailing `, <lev>, <ltv>` from every `finalize_loop` call (lines 32,52,66,79,98,113,114,129,151,171). For tests that relied on a custom limit:
  - line 52 (leverage-exceeded, was `30_000, 90_000`): set the vault via `create(...,30_000,8_000,...)` default; leverage `(10_000,100_000)`→110_000 > 30_000 still aborts ELeverageExceeded; ltv `100_000/10_000`=10_000 ≤ 8_000? **No** — 10_000 > 8_000 would abort ELtv first. Change borrowed so leverage fires but ltv passes: use `finalize_loop(&mut v, pos, 10_000, 25_000, 0, mgr)` → leverage `(35_000/10_000)`=35_000 > 30_000 ✓ aborts ELeverageExceeded; ltv `25_000/10_000`=25_000 > 8_000... still ltv-first. **Use a dedicated vault:** create with `(30_000, 10_000)` ltv-loose for this test (10_000 is the max valid) and borrowed `100_000`: ltv `100_000/10_000`=10_000 ≤ 10_000 passes (boundary), leverage 110_000 > 30_000 aborts. So this test needs `create<...>(...,30_000,10_000,...)`.
  - line 66 (ltv-exceeded, was `30_000, 1_000`): create vault with `(30_000, 1_000)`; finalize `(10_000, 2_000, 0, mgr)` → ltv `2_000/10_000`=2_000 > 1_000 aborts ELtvExceeded.
  - line 171 (was `30_000, 20_000`): if this is a monkey/boundary test, recreate the vault with valid limits matching intent (ltv ≤ 10_000); adjust collateral/borrowed so the asserted abort code is unchanged. Read the test's `#[expected_failure]` and pick `create` limits + amounts that reproduce it within `ltv ≤ 10_000`.
  - all other callsites (lines 32,79,98,113,114,129,151) used `30_000, 8_000` = the default → just drop the trailing params; vault already created with defaults.

  Update `open_loop_begin` callsites: signature unchanged (still `(&cap, &mut v, mgr)`), no edit needed.

- [ ] **Step 5: Run all tests** — `sui move test` → all PASS (existing provenance/leverage/ltv aborts preserved, new snapshot test passes).

- [ ] **Step 6: Commit**

```bash
git add move/triloop/sources/positions.move move/triloop/tests/positions_tests.move
git commit -m "feat(triloop): snapshot risk limits into LoopPosition at open; drop strategist-passed limit params (Slice A CF-5, F5)"
```

---

### Task 3: epoch-bump on finalize (CF-1, F4)

**Files:**
- Modify: `move/triloop/sources/vault.move` (add `bump_epoch`)
- Modify: `move/triloop/sources/positions.move` (`finalize_loop` calls it)
- Modify: `move/triloop/tests/positions_tests.move` (replay test)

**Interfaces:**
- Produces: `vault::bump_epoch<Q,S>(vault: &mut Vault<Q,S>)` — `public(package)`.

- [ ] **Step 1: Write failing test** — append to `positions_tests.move`:

```move
#[test]
// After finalize bumps epoch N->N+1, a fresh open is epoch N+1; a stale
// potato cannot be replayed (no-abilities hot potato is non-duplicable, and
// epoch provenance would now mismatch). Asserts the bump happened.
fun finalize_bumps_epoch() {
    let mut sc = ts::begin(@0xA);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), 30_000, 8_000, sc.ctx());
    sc.next_tx(@0xA);
    let scap = sc.take_from_sender<StrategistCap>();
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    let mgr = object::id_from_address(@0xA1);
    assert!(vault::epoch(&v) == 0, 0);
    let pos = positions::open_loop_begin(&scap, &mut v, mgr);
    positions::finalize_loop(&mut v, pos, 10_000, 0, 0, mgr);
    assert!(vault::epoch(&v) == 1, 1); // bumped
    ts::return_shared(v);
    sc.return_to_sender(scap);
    sc.end();
}

#[test]
#[expected_failure(abort_code = 6)] // EEpochMismatch
// A potato opened at epoch 0, if checked against a vault already at epoch 1,
// aborts on epoch provenance. Simulated by bumping via a completed loop, then
// checking a second potato that was opened BEFORE the bump is impossible
// (state==InLoop blocks a 2nd open) — so we assert via record_and_check on a
// manually-staged epoch skew using set_version-style helper is N/A; instead:
// open at epoch0, finalize (epoch->1), then a NEW open is epoch1; reusing the
// destructured potato is impossible. This test instead drives epoch skew by
// asserting record_and_check rejects a pos whose epoch != vault.epoch.
fun stale_epoch_potato_rejected() {
    let mut sc = ts::begin(@0xA);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), 30_000, 8_000, sc.ctx());
    sc.next_tx(@0xA);
    let scap = sc.take_from_sender<StrategistCap>();
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    let mgr = object::id_from_address(@0xA1);
    let pos = positions::open_loop_begin(&scap, &mut v, mgr); // epoch 0, state InLoop
    vault::bump_epoch_for_testing(&mut v); // force vault to epoch 1 under the open loop
    positions::finalize_loop(&mut v, pos, 10_000, 0, 0, mgr); // record_and_check: pos.epoch 0 != 1 -> abort 6
    abort 0
}
```

- [ ] **Step 2: Run, verify fail** — `sui move test finalize_bumps_epoch` → FAIL (`bump_epoch` undefined; epoch stays 0).

- [ ] **Step 3: Implement** — in `vault.move`, after `end_loop` (line 92):
```move
/// Advance the epoch. `public(package)`: ONLY positions::finalize_loop calls
/// this, strictly after the loop's risk gate consumed the potato. No other
/// caller may bump (an out-of-band bump between open and finalize would brick
/// an in-flight LoopPosition). (F4)
public(package) fun bump_epoch<Q, S>(v: &mut Vault<Q, S>) {
    v.epoch = v.epoch + 1;
}
```
  Add a test helper near `set_version_for_testing` (line 221):
```move
#[test_only]
public fun bump_epoch_for_testing<Q, S>(v: &mut Vault<Q, S>) { v.epoch = v.epoch + 1; }
```
  In `positions.move` `finalize_loop`, after `vault::end_loop(vault);`:
```move
    vault::end_loop(vault);
    vault::bump_epoch(vault);
```

- [ ] **Step 4: Run all tests** — `sui move test` → all PASS.

- [ ] **Step 5: F4 single-caller verification** — run:
```bash
cd move/triloop && grep -rn "bump_epoch" sources/
```
Expected: definition in `vault.move` + exactly one non-test caller in `positions.move::finalize_loop` (+ the `_for_testing` helper). If any other caller exists, remove it.

- [ ] **Step 6: Commit**

```bash
git add move/triloop/sources/vault.move move/triloop/sources/positions.move move/triloop/tests/positions_tests.move
git commit -m "feat(triloop): epoch-bump on finalize_loop -> EEpochMismatch live, replay-defended (Slice A CF-1, F4)"
```

---

### Task 4: `triloop::lp` entry + remove fence + remove per-leg wrappers + multi-leg NAV test

**Files:**
- Create: `move/triloop/sources/lp.move`
- Modify: `move/triloop/sources/ironbank.move` (remove `deposit`/`withdraw`/`read_value` + fence assert; drop now-unused imports)
- Modify: `move/triloop/sources/predict.move` (remove `deposit`/`withdraw`/`read_fresh_mark` + fence assert; drop now-unused imports)
- Modify: `move/triloop/sources/errors.move` (remove `ELegConflict` + `leg_conflict()`)
- Modify: `move/triloop/tests/vault_tests.move` (multi-leg NAV regression — primitive level)

**Interfaces:**
- Consumes: `vault::deposit/withdraw` (multi-leg, unchanged), `ironbank_adapter::{has_cap, supply_value}`, `predict_adapter::{read_mark, has_plp}`, `nav::mark_fresh`.
- Produces: `lp::deposit<Q,S>(vault, payment, pool, clock, ctx): Coin<SHARE>`, `lp::withdraw<Q,S>(vault, shares, pool, clock, ctx): Coin<Q>`.

- [ ] **Step 1: Write failing test (multi-leg NAV regression, primitive level)** — append to `vault_tests.move`. This is the F2 regression — it does NOT touch `lp` (which is e2e-only); it locks that `current_nav_with` sums both legs with no undercount:

```move
#[test]
fun current_nav_sums_all_installed_legs() {
    let mut sc = ts::begin(@0xA);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), 30_000, 8_000, sc.ctx());
    sc.next_tx(@0xA);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    // seed idle via a deposit priced at idle-only NAV (both legs 0)
    let pay = coin::mint_for_testing<USDC>(1_000_000, sc.ctx());
    let sh = vault::deposit(&mut v, pay, 0, 0, sc.ctx());
    // both legs nonzero: NAV must be idle + ib + pv (no leg zeroed)
    let nav_both = vault::current_nav_with(&v, 400_000, 250_000);
    assert!(nav_both == (1_000_000u128 + 400_000 + 250_000), 0);
    // single leg: other contributes exactly 0
    assert!(vault::current_nav_with(&v, 400_000, 0) == (1_000_000u128 + 400_000), 1);
    assert!(vault::current_nav_with(&v, 0, 250_000) == (1_000_000u128 + 250_000), 2);
    transfer::public_transfer(sh, @0xA);
    ts::return_shared(v);
    sc.end();
}
```
(Confirm `coin` + `transfer` are imported in `vault_tests.move`; add `use sui::coin;` / `use sui::transfer;` if missing — match the existing test imports.)

- [ ] **Step 2: Run, verify pass-or-fail** — `sui move test current_nav_sums_all_installed_legs`. With `current_nav_with` already multi-leg this should PASS immediately (it locks the invariant against regression during the fence/wrapper removal). If it fails, the vault-layer NAV is wrong — STOP and fix `vault::current_nav_with` before proceeding.

- [ ] **Step 3: Create `lp.move`**:

```move
/// Sole LP-facing deposit/withdraw entry (Slice A). Reads EVERY installed leg
/// — iron_bank exact value from the shared &MarginPool, predict df-mark — and
/// forwards both to the dep-free vault pricing. Orchestration only, ZERO
/// arithmetic (all NAV/share/freshness logic lives in nav/vault). Imports both
/// adapters -> build + e2e only, NOT unit-testable.
module triloop::lp;

use sui::clock::Clock;
use sui::coin::Coin;
use triloop::nav;
use triloop::ironbank_adapter;
use triloop::predict_adapter;
use triloop::share::SHARE;
use triloop::vault::{Self, Vault};
use deepbook_margin::margin_pool::MarginPool;

/// iron_bank exact value (0 if no cap installed). &MarginPool is immutable (F3).
fun ironbank_value<Q, S>(vault: &Vault<Q, S>, pool: &MarginPool<Q>, clock: &Clock): u64 {
    if (ironbank_adapter::has_cap(vault::uid(vault))) {
        ironbank_adapter::supply_value(vault::uid(vault), pool, clock)
    } else { 0 }
}

/// predict df-mark; on deposit assert fresh when a PLP position is held (a
/// stale/high mark must not let a depositor dilute LPs). `assert_fresh`
/// toggles the freshness gate (deposit=true, withdraw-floor=false).
fun predict_value<Q, S>(vault: &Vault<Q, S>, clock: &Clock, assert_fresh: bool): u64 {
    let (value, ts) = predict_adapter::read_mark(vault::uid(vault));
    if (assert_fresh && predict_adapter::has_plp(vault::uid(vault))) {
        assert!(nav::mark_fresh(ts, clock.timestamp_ms()), triloop::errors::stale_mark());
    };
    value
}

public fun deposit<Q, S>(
    vault: &mut Vault<Q, S>, payment: Coin<Q>,
    pool: &MarginPool<Q>, clock: &Clock, ctx: &mut TxContext,
): Coin<SHARE> {
    let ib = ironbank_value(vault, pool, clock);
    let pv = predict_value(vault, clock, true);
    vault::deposit(vault, payment, ib, pv, ctx)
}

public fun withdraw<Q, S>(
    vault: &mut Vault<Q, S>, shares: Coin<SHARE>,
    pool: &MarginPool<Q>, clock: &Clock, ctx: &mut TxContext,
): Coin<Q> {
    let ib = ironbank_value(vault, pool, clock);
    let pv = predict_value(vault, clock, false); // floor, no freshness assert
    vault::withdraw(vault, shares, ib, pv, ctx)
}
```
(Add `use triloop::errors;` if the inline `triloop::errors::stale_mark()` path is preferred as a direct `use`; match existing style which `use triloop::errors;` then `errors::stale_mark()`.)

- [ ] **Step 4: Remove per-leg wrappers + fence** —
  - `ironbank.move`: delete `deposit` (33-42), `withdraw` (44-53), `read_value` (55-62), and the fence line at 28 (`assert!(!predict_adapter::is_installed...)`). Remove now-unused imports: `predict_adapter`, `share::SHARE`, and `coin::Coin` if only the wrappers used `Coin` (keep `coin::{Self}` for `from_balance`/`into_balance` used by rebalance — verify; keep what `supply_to_pool`/`withdraw_from_pool` still use).
  - `predict.move`: delete `deposit` (29-34), `withdraw` (38-44), `read_fresh_mark` (46-52), the fence line at 23. Remove now-unused imports: `ironbank_adapter`, `nav`, `share::SHARE` — but KEEP any still used by `supply_to_predict`/`withdraw_from_predict`/`update_mark` (verify each `use` against remaining bodies).
  - `errors.move`: delete `const ELegConflict: u64 = 23;` (line 25) and `public fun leg_conflict(): u64 { ELegConflict }` (line 49).

- [ ] **Step 5: Build (lp is e2e-only) + run unit tests** —
```bash
cd move/triloop && sui move build && sui move test
```
Expected: `build` clean; `sui move test` all PASS (unit tests don't touch `lp`/removed wrappers). If build errors on unused imports, prune them per Step 4.

- [ ] **Step 6: Commit**

```bash
git add move/triloop/sources/lp.move move/triloop/sources/ironbank.move move/triloop/sources/predict.move move/triloop/sources/errors.move move/triloop/tests/vault_tests.move
git commit -m "feat(triloop): triloop::lp unified multi-leg LP entry; remove one-leg fence + per-leg wrappers + ELegConflict (Slice A F2/F3/F6)"
```

---

### Task 5: NAV-callsite hygiene (F7), epoch-reader audit (F8), move-notes (F1)

**Files:**
- Modify: `move/triloop/sources/vault.move` (named-arg comments on `live_nav` callsites)
- Modify: `move-notes.md`

- [ ] **Step 1: Annotate `live_nav` callsite (F7)** — in `vault.move::current_nav_with` (line 63), make the positional zeros self-documenting:
```move
nav::live_nav(
    balance::value(&vault.idle),
    ironbank_value,
    /* payoff_floor */ 0,   // directional predict (Slice C)
    predict_value,
    /* margin_debt */ 0,    // margin leg (Slice B)
)
```

- [ ] **Step 2: Epoch-reader audit (F8)** — run:
```bash
cd move/triloop && grep -rn "\.epoch\|epoch(" sources/
```
Confirm: the only `==` comparison on epoch is in `positions::record_and_check`; `open_loop_begin` stamps `vault::epoch(vault)`; events emit epoch (read-only, fine). Record the result in `move-notes.md`. If any other code compared epoch assuming it never changes, fix or note it.

- [ ] **Step 3: Run full test + build** — `sui move test && sui move build` → all PASS, clean.

- [ ] **Step 4: Write `move-notes.md` Slice A section** — append: purpose (unified multi-leg NAV), modules touched (`lp` new; `vault`/`positions`/`ironbank`/`predict`/`errors` modified), chain constraints (**F1: testnet redeploy-fresh, no in-place upgrade — Vault struct gained 2 fields; df-migrate deferred to mainnet**), test results (count), known risks (lp is e2e-only; multi-leg NAV proven at vault primitive level but full leg-read path needs e2e once `margin-testnet` rebuilt @ Sui v52), CF disposition (CF-1 fixed, CF-5 fixed/hardened).

- [ ] **Step 5: Commit**

```bash
git add move/triloop/sources/vault.move move-notes.md
git commit -m "docs(triloop): Slice A NAV-callsite comments (F7), epoch-reader audit (F8), move-notes + redeploy-fresh note (F1)"
```

---

## Self-Review

**Spec coverage:** §1 fence→Task 4; §2 `lp`→Task 4; §3 epoch-bump→Task 3; §4 limits snapshot→Task 1 (storage) + Task 2 (snapshot); §5 NAV audit→Task 4 test + Task 5 comments; §6 error codes (`-ELegConflict`/`+EInvalidLimit`)→Task 1 (+) / Task 4 (−); §7 tests→each task; §8 deploy note→Task 5. All covered.

**Type consistency:** `create(treasury, max_leverage_bps, ltv_limit_bps, ctx)`, `set_risk_limits(_, vault, max_leverage_bps, ltv_limit_bps)`, `record_and_check`/`finalize_loop` drop limit params (consistent T2→T3→T4), `bump_epoch` (T3) called only in `finalize_loop`, `lp::deposit/withdraw(vault, ..., pool, clock, ctx)` (T4). Consistent.

**Placeholder scan:** Task 2 Step 4 line-171 instruction depends on reading the actual `#[expected_failure]` of that test — the engineer must inspect it; concrete rule given (recreate vault with valid limits ≤10_000 reproducing the same abort code). No other placeholders.

**Residual risk (Rule-12):** `lp` is e2e-only; the full leg-read path is unproven on-chain until `margin-testnet` is rebuilt @ Sui v52 (external blocker). The multi-leg NAV *math* is unit-proven at the vault primitive level.
