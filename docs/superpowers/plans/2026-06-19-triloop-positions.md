# Plan 1c — `triloop::positions` (loop lifecycle + `record_and_check`) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add a hot-potato loop lifecycle so the shared `Vault` enforces leverage/LTV/provenance bounds on a `MarginManager` it cannot custody — fully unit-tested, dependency-free.

**Architecture:** New `triloop::positions` module. `LoopPosition` (no abilities) is minted by `open_loop_begin` (StrategistCap-gated, flips vault `Idle → InLoop`), and consumed only by `finalize_loop`, which first runs `record_and_check` (provenance + `ltv::assert_within_bounds`) then flips `InLoop → Idle`. `record_and_check` is dependency-injected: it takes position values as `u64`/`ID` primitives, not external `&MarginManager`/`&PredictPosition` (Plan 2 adds the adapter that reads those).

**Tech Stack:** Sui Move, edition `2024.beta`, sui 1.73.1, `sui::test_scenario`, mock coin types (no external pkgs).

## Global Constraints

- Network: Sui **testnet**; toolchain **sui 1.73.1**; edition **`2024.beta`**; framework deps **implicit** (no explicit `Sui` dep).
- **Dependency-free:** no external packages in 1c (no deepbook/margin/predict imports). `record_and_check` takes primitives.
- **`#[expected_failure]` uses explicit-origin form** `abort_code = <N>, location = <module>` (per `tasks/lessons.md` 2026-06-18; matches existing `vault_tests`). Numeric literal, never qualified `errors::Exxx` path.
- **No new error codes.** Reuse `triloop::errors`: `EWrongState=1`, `ELeverageExceeded=2`, `ELtvExceeded=3`, `EEpochMismatch=6`, `EKillSwitch=8`, `EPredictManagerMismatch=10`, `EWrongVersion=15`.
- **`public fun`, NOT `entry`** for `open_loop_begin`/`record_and_check`/`finalize_loop` (Protocol 124: non-public entry fns can't have hot-potato-entangled args; client PTB is the composition layer).
- **All loop fns thread `<Quote, Sleeve>`** to match the generic `Vault<Quote, Sleeve>`.
- Run `sui move test` from `move/triloop/`. Commit after each task.

---

## File Structure

- **Modify** `move/triloop/sources/vault.move` — add `epoch()`/`is_in_loop()` getters + `public(package) start_loop`/`end_loop` (keeps `state`/`VERSION` private to vault; only `positions` drives loop transitions).
- **Create** `move/triloop/sources/positions.move` — `LoopPosition` + `open_loop_begin`/`record_and_check`/`finalize_loop`.
- **Modify** `move/triloop/tests/vault_tests.move` — tests for the new vault surface.
- **Create** `move/triloop/tests/positions_tests.move` — lifecycle + invariant + provenance + property/monkey tests.
- **Modify** `move-notes.md` — Plan 1c section + carry-forwards.

---

## Task 1: Vault loop-state surface

**Files:**
- Modify: `move/triloop/sources/vault.move`
- Test: `move/triloop/tests/vault_tests.move`

**Interfaces:**
- Consumes: existing `Vault<Quote, Sleeve>`, `VaultState`, `VERSION`, `errors`, `is_killed`.
- Produces:
  - `public fun epoch<Q, S>(v: &Vault<Q, S>): u64`
  - `public fun is_in_loop<Q, S>(v: &Vault<Q, S>): bool`
  - `public(package) fun start_loop<Q, S>(v: &mut Vault<Q, S>)` — asserts `version==VERSION` (EWrongVersion), `!killed` (EKillSwitch), `state==Idle` (EWrongState); flips `Idle → InLoop`.
  - `public(package) fun end_loop<Q, S>(v: &mut Vault<Q, S>)` — asserts `state==InLoop` (EWrongState); flips `InLoop → Idle`.

- [ ] **Step 1: Write failing tests** (append to `tests/vault_tests.move`):

```move
#[test]
fun start_loop_flips_idle_to_in_loop() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), sc.ctx());
    sc.next_tx(admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    assert!(!vault::is_in_loop(&v), 0);
    assert!(vault::epoch(&v) == 0, 1);
    vault::start_loop(&mut v);
    assert!(vault::is_in_loop(&v), 2);
    vault::end_loop(&mut v);
    assert!(!vault::is_in_loop(&v), 3);
    ts::return_shared(v);
    sc.end();
}

#[test, expected_failure(abort_code = 1, location = triloop::vault)] // EWrongState: double-open
fun start_loop_aborts_when_already_in_loop() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), sc.ctx());
    sc.next_tx(admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    vault::start_loop(&mut v);
    vault::start_loop(&mut v); // state == InLoop → EWrongState
    ts::return_shared(v);
    sc.end();
}

#[test, expected_failure(abort_code = 8, location = triloop::vault)] // EKillSwitch
fun start_loop_aborts_when_killed() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), sc.ctx());
    sc.next_tx(admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    let cap = sc.take_from_sender<vault::AdminCap>();
    vault::kill(&cap, &mut v);
    vault::start_loop(&mut v); // killed → EKillSwitch
    sc.return_to_sender(cap);
    ts::return_shared(v);
    sc.end();
}

#[test, expected_failure(abort_code = 1, location = triloop::vault)] // EWrongState: end without open
fun end_loop_aborts_when_idle() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), sc.ctx());
    sc.next_tx(admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    vault::end_loop(&mut v); // state == Idle → EWrongState
    ts::return_shared(v);
    sc.end();
}
```

- [ ] **Step 2: Run to verify failure**

Run: `cd move/triloop && sui move test start_loop`
Expected: FAIL — `unbound function 'start_loop'` / `'is_in_loop'` / `'epoch'`.

- [ ] **Step 3: Add the vault surface** (in `sources/vault.move`, after the existing getters block ~line 65):

```move
public fun epoch<Q, S>(v: &Vault<Q, S>): u64 { v.epoch }
public fun is_in_loop<Q, S>(v: &Vault<Q, S>): bool { v.state == VaultState::InLoop }

/// Open the loop: assert entry preconditions, flip Idle -> InLoop.
/// `public(package)`: only triloop::positions drives loop state; keeps `state` private.
public(package) fun start_loop<Q, S>(v: &mut Vault<Q, S>) {
    assert!(v.version == VERSION, errors::wrong_version());
    assert!(!is_killed(v), errors::kill_switch());
    assert!(v.state == VaultState::Idle, errors::wrong_state());
    v.state = VaultState::InLoop;
}

/// Close the loop: assert InLoop, flip back to Idle.
public(package) fun end_loop<Q, S>(v: &mut Vault<Q, S>) {
    assert!(v.state == VaultState::InLoop, errors::wrong_state());
    v.state = VaultState::Idle;
}
```

- [ ] **Step 4: Run to verify pass**

Run: `cd move/triloop && sui move test`
Expected: PASS — 36 prior + 4 new = 40 tests pass.

- [ ] **Step 5: Commit**

```bash
git add move/triloop/sources/vault.move move/triloop/tests/vault_tests.move
git commit -m "feat(triloop): vault loop-state surface (start/end_loop, epoch/is_in_loop getters)"
```

---

## Task 2: `positions` module + `open_loop_begin`

**Files:**
- Create: `move/triloop/sources/positions.move`
- Create: `move/triloop/tests/positions_tests.move`

**Interfaces:**
- Consumes: `vault::{Vault, StrategistCap, start_loop, epoch}`, `object::id`, `object::id_from_address` (tests).
- Produces:
  - `public struct LoopPosition { vault_id: ID, epoch: u64, expected_manager_id: ID }` (no abilities — hot potato)
  - `public fun open_loop_begin<Quote, Sleeve>(_: &StrategistCap, vault: &mut Vault<Quote, Sleeve>, expected_manager_id: ID): LoopPosition`

- [ ] **Step 1: Write the module skeleton + `open_loop_begin`** (`sources/positions.move`):

```move
/// Plan 1c: hot-potato loop lifecycle + risk invariant. Lets a shared Vault
/// enforce leverage/LTV/provenance on a MarginManager it cannot custody.
/// Dependency-injected: record_and_check takes primitives (Plan 2 adapter reads
/// the real &MarginManager/&PredictPosition and feeds them in).
module triloop::positions;

use triloop::errors;
use triloop::ltv;
use triloop::vault::{Self, Vault, StrategistCap};

/// Hot potato — NO abilities → must be consumed in-PTB by `finalize_loop`.
/// Binds the loop to (vault, epoch, manager) at OPEN time → provenance anchor.
public struct LoopPosition {
    vault_id: ID,
    epoch: u64,
    expected_manager_id: ID,
}

/// StrategistCap-gated. Flips vault Idle -> InLoop and mints the potato.
/// `public` (not entry): client PTB composes producer/consumer by value (Protocol 124).
public fun open_loop_begin<Quote, Sleeve>(
    _: &StrategistCap,
    vault: &mut Vault<Quote, Sleeve>,
    expected_manager_id: ID,
): LoopPosition {
    let vault_id = object::id(vault);
    let epoch = vault::epoch(vault);
    vault::start_loop(vault); // asserts version/!killed/Idle
    LoopPosition { vault_id, epoch, expected_manager_id }
}
```

- [ ] **Step 2: Write failing tests** (`tests/positions_tests.move`):

```move
#[test_only]
module triloop::positions_tests;

use sui::test_scenario as ts;
use triloop::share;
use triloop::vault::{Self, Vault, StrategistCap};
use triloop::positions::{Self, LoopPosition};

public struct USDC has drop {}
public struct DUSDC has drop {}

// Helper: build a shared vault and return the StrategistCap to the sender.
#[test_only]
fun new_vault(sc: &mut ts::Scenario, admin: address) {
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), sc.ctx());
    sc.next_tx(admin);
}

#[test]
fun open_loop_begin_binds_provenance_and_flips_state() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    new_vault(&mut sc, admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    let cap = sc.take_from_sender<StrategistCap>();
    let mgr = object::id_from_address(@0xBEEF);

    let pos = positions::open_loop_begin(&cap, &mut v, mgr);
    assert!(vault::is_in_loop(&v), 0);

    // Consume the potato (hot potato has no drop) via finalize — added in Task 4.
    // Until Task 4 exists, this test will not compile; that's expected (see Step 3).
    positions::finalize_loop(&mut v, pos, 10_000, 0, 0, mgr, 30_000, 8_000);
    assert!(!vault::is_in_loop(&v), 1);

    sc.return_to_sender(cap);
    ts::return_shared(v);
    sc.end();
}
```

> **Note for implementer:** this test references `finalize_loop` (Task 4) to consume the potato — a hot potato cannot be dropped, so it has no consumer until Task 4. Write the test now but expect it to fail compilation with `unbound function 'finalize_loop'` until Task 4 lands. Run the suite at the end of Task 4. (The provenance-binding behavior of `open_loop_begin` is asserted here; `record_and_check`-specific asserts are in Task 3's tests.)

- [ ] **Step 3: Verify it builds the module (compile)**

Run: `cd move/triloop && sui move build`
Expected: builds (positions module compiles). `sui move test` will fail compiling `positions_tests` until Task 4 — acceptable; do NOT commit a failing test alone.

- [ ] **Step 4: Commit the module only** (defer the test file to Task 4's green):

```bash
git add move/triloop/sources/positions.move
git commit -m "feat(triloop): positions module + open_loop_begin (hot-potato mint, StrategistCap-gated)"
```

---

## Task 3: `record_and_check` (the invariant)

**Files:**
- Modify: `move/triloop/sources/positions.move`
- Modify: `move/triloop/tests/positions_tests.move`

**Interfaces:**
- Consumes: `LoopPosition`, `vault::epoch`, `object::id`, `ltv::assert_within_bounds`, `errors::{epoch_mismatch, predict_manager_mismatch}`.
- Produces:
  - `public fun record_and_check<Quote, Sleeve>(pos: &LoopPosition, vault: &Vault<Quote, Sleeve>, collateral: u64, borrowed: u64, payoff_floor: u64, actual_manager_id: ID, max_leverage_bps: u64, ltv_limit_bps: u64)`

- [ ] **Step 1: Add `record_and_check`** (in `sources/positions.move`, after `open_loop_begin`):

```move
/// The read-only-ref invariant. `public` so Plan 2's adapter calls it after
/// reading the real &MarginManager/&PredictPosition. Read-only on the potato
/// (it survives to finalize). Asserts (in order): vault provenance, epoch
/// provenance, manager provenance, then leverage + LTV bounds.
public fun record_and_check<Quote, Sleeve>(
    pos: &LoopPosition,
    vault: &Vault<Quote, Sleeve>,
    collateral: u64,
    borrowed: u64,
    payoff_floor: u64,
    actual_manager_id: ID,
    max_leverage_bps: u64,
    ltv_limit_bps: u64,
) {
    assert!(pos.vault_id == object::id(vault), errors::epoch_mismatch());
    assert!(pos.epoch == vault::epoch(vault), errors::epoch_mismatch());
    assert!(actual_manager_id == pos.expected_manager_id, errors::predict_manager_mismatch());
    ltv::assert_within_bounds(collateral, borrowed, payoff_floor, max_leverage_bps, ltv_limit_bps);
}
```

- [ ] **Step 2: Write failing invariant tests** (append to `tests/positions_tests.move`). These call `record_and_check` directly on a borrowed potato, then `finalize_loop` (Task 4) to consume it on the happy path; abort tests consume via `finalize_loop` after the failing `record_and_check` is unreachable — see note:

```move
#[test, expected_failure(abort_code = 2, location = triloop::ltv)] // ELeverageExceeded
fun finalize_aborts_on_leverage() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    new_vault(&mut sc, admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    let cap = sc.take_from_sender<StrategistCap>();
    let mgr = object::id_from_address(@0xBEEF);
    let pos = positions::open_loop_begin(&cap, &mut v, mgr);
    // collateral 10_000, borrowed 100_000 → leverage 110_000 bps > max 30_000 → abort 2
    positions::finalize_loop(&mut v, pos, 10_000, 100_000, 0, mgr, 30_000, 90_000);
    sc.return_to_sender(cap); ts::return_shared(v); sc.end();
}

#[test, expected_failure(abort_code = 3, location = triloop::ltv)] // ELtvExceeded
fun finalize_aborts_on_ltv() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    new_vault(&mut sc, admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    let cap = sc.take_from_sender<StrategistCap>();
    let mgr = object::id_from_address(@0xBEEF);
    let pos = positions::open_loop_begin(&cap, &mut v, mgr);
    // leverage 12_000 <= 30_000 ok; ltv 2_000 bps > limit 1_000 → abort 3
    positions::finalize_loop(&mut v, pos, 10_000, 2_000, 0, mgr, 30_000, 1_000);
    sc.return_to_sender(cap); ts::return_shared(v); sc.end();
}

#[test, expected_failure(abort_code = 10, location = triloop::positions)] // EPredictManagerMismatch
fun finalize_aborts_on_manager_swap() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    new_vault(&mut sc, admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    let cap = sc.take_from_sender<StrategistCap>();
    let pos = positions::open_loop_begin(&cap, &mut v, object::id_from_address(@0xA1));
    // finalize against a DIFFERENT manager → EPredictManagerMismatch
    positions::finalize_loop(&mut v, pos, 10_000, 0, 0, object::id_from_address(@0xB2), 30_000, 8_000);
    sc.return_to_sender(cap); ts::return_shared(v); sc.end();
}

#[test, expected_failure(abort_code = 6, location = triloop::positions)] // EEpochMismatch (cross-vault)
fun finalize_aborts_on_cross_vault_potato() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    // vault 1
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), sc.ctx());
    // vault 2
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), sc.ctx());
    sc.next_tx(admin);
    let mut v1 = sc.take_shared<Vault<USDC, DUSDC>>();
    let mut v2 = sc.take_shared<Vault<USDC, DUSDC>>();
    let cap = sc.take_from_sender<StrategistCap>();
    let mgr = object::id_from_address(@0xBEEF);
    let pos = positions::open_loop_begin(&cap, &mut v1, mgr); // bound to v1
    // finalize against v2 → pos.vault_id != id(v2) → EEpochMismatch (fires before end_loop)
    positions::finalize_loop(&mut v2, pos, 10_000, 0, 0, mgr, 30_000, 8_000);
    sc.return_to_sender(cap); ts::return_shared(v1); ts::return_shared(v2); sc.end();
}
```

> **Note for implementer:** these use `finalize_loop` (Task 4) as the potato consumer. Order of asserts inside `record_and_check` matters: vault_id → epoch → manager → leverage → ltv. The leverage test sets `borrowed` high so `assert_within_bounds` aborts on leverage *before* ltv. Run the full suite at the end of Task 4.

- [ ] **Step 3: Commit the implementation** (tests still need Task 4 to compile):

```bash
git add move/triloop/sources/positions.move
git commit -m "feat(triloop): record_and_check invariant (provenance + leverage/LTV bounds)"
```

---

## Task 4: `finalize_loop` (consume potato, enforce invariant)

**Files:**
- Modify: `move/triloop/sources/positions.move`
- Modify: `move/triloop/tests/positions_tests.move`

**Interfaces:**
- Consumes: `record_and_check`, `vault::end_loop`, `LoopPosition` (by value).
- Produces:
  - `public fun finalize_loop<Quote, Sleeve>(vault: &mut Vault<Quote, Sleeve>, pos: LoopPosition, collateral: u64, borrowed: u64, payoff_floor: u64, actual_manager_id: ID, max_leverage_bps: u64, ltv_limit_bps: u64)`

- [ ] **Step 1: Add `finalize_loop`** (in `sources/positions.move`, after `record_and_check`):

```move
/// SOLE consumer of the potato → the risk gate is UNSKIPPABLE (calls
/// record_and_check before consuming). Flips InLoop -> Idle.
/// `public` (not entry): consumes a hot-potato arg (Protocol 124).
public fun finalize_loop<Quote, Sleeve>(
    vault: &mut Vault<Quote, Sleeve>,
    pos: LoopPosition,
    collateral: u64,
    borrowed: u64,
    payoff_floor: u64,
    actual_manager_id: ID,
    max_leverage_bps: u64,
    ltv_limit_bps: u64,
) {
    record_and_check(&pos, vault, collateral, borrowed, payoff_floor,
        actual_manager_id, max_leverage_bps, ltv_limit_bps);
    let LoopPosition { vault_id: _, epoch: _, expected_manager_id: _ } = pos; // destructure-consume
    vault::end_loop(vault);
}
```

- [ ] **Step 2: Add the double-open abort test** (append to `tests/positions_tests.move`):

```move
#[test, expected_failure(abort_code = 1, location = triloop::vault)] // EWrongState: double open
fun open_aborts_when_already_in_loop() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    new_vault(&mut sc, admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    let cap = sc.take_from_sender<StrategistCap>();
    let mgr = object::id_from_address(@0xBEEF);
    let pos1 = positions::open_loop_begin(&cap, &mut v, mgr);
    let pos2 = positions::open_loop_begin(&cap, &mut v, mgr); // aborts: state == InLoop
    // Unreachable at runtime, but compiler needs both potatoes consumed:
    positions::finalize_loop(&mut v, pos1, 10_000, 0, 0, mgr, 30_000, 8_000);
    positions::finalize_loop(&mut v, pos2, 10_000, 0, 0, mgr, 30_000, 8_000);
    sc.return_to_sender(cap); ts::return_shared(v); sc.end();
}

#[test, expected_failure(abort_code = 8, location = triloop::vault)] // EKillSwitch
fun open_aborts_when_killed() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    new_vault(&mut sc, admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    let acap = sc.take_from_sender<vault::AdminCap>();
    vault::kill(&acap, &mut v);
    let scap = sc.take_from_sender<StrategistCap>();
    let mgr = object::id_from_address(@0xBEEF);
    let pos = positions::open_loop_begin(&scap, &mut v, mgr); // aborts: killed
    positions::finalize_loop(&mut v, pos, 10_000, 0, 0, mgr, 30_000, 8_000); // unreachable, consumes
    sc.return_to_sender(acap); sc.return_to_sender(scap); ts::return_shared(v); sc.end();
}
```

- [ ] **Step 3: Run the full suite to verify pass**

Run: `cd move/triloop && sui move test`
Expected: PASS — all prior + Task 2/3/4 positions tests green (happy path `open_loop_begin_binds_provenance_and_flips_state`, the 4 invariant aborts, the 2 open aborts).

- [ ] **Step 4: Commit module + the now-compiling test file**

```bash
git add move/triloop/sources/positions.move move/triloop/tests/positions_tests.move
git commit -m "feat(triloop): finalize_loop consumes potato + enforces invariant; positions tests green"
```

---

## Task 5: Property + monkey tests

**Files:**
- Modify: `move/triloop/tests/positions_tests.move`

**Interfaces:**
- Consumes: `open_loop_begin`, `finalize_loop`, `vault::is_in_loop`.

- [ ] **Step 1: Write the round-trip property test + monkey extremes** (append to `tests/positions_tests.move`):

```move
#[random_test]
fun prop_in_bounds_loop_always_round_trips(c: u64, b: u64) {
    // Bound to in-range, overflow-safe values; keep leverage <= max and ltv <= limit.
    let collateral = 1_000 + (c % 1_000_000_000);      // > 0
    let borrowed = b % (collateral / 2);                // leverage <= 1.5x, ltv <= ~50%
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    new_vault(&mut sc, admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    let cap = sc.take_from_sender<StrategistCap>();
    let mgr = object::id_from_address(@0xBEEF);

    let pos = positions::open_loop_begin(&cap, &mut v, mgr);
    // floor = 0 (conservative). max_leverage 30_000 bps (3x), ltv_limit 8_000 bps (80%).
    positions::finalize_loop(&mut v, pos, collateral, borrowed, 0, mgr, 30_000, 8_000);
    assert!(!vault::is_in_loop(&v), 0); // round-trip back to Idle

    sc.return_to_sender(cap); ts::return_shared(v); sc.end();
}

#[test]
fun monkey_at_limit_passes_plus_one_aborts_handled_elsewhere() {
    // Boundary: leverage exactly at max passes. collateral 10_000, borrowed 20_000
    // → leverage (30_000/10_000)*10_000 = 30_000 bps == max. ltv 20_000/10_000 = 20_000;
    // set ltv_limit 20_000 so both are exactly at limit (<=) → passes.
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    new_vault(&mut sc, admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    let cap = sc.take_from_sender<StrategistCap>();
    let mgr = object::id_from_address(@0xBEEF);
    let pos = positions::open_loop_begin(&cap, &mut v, mgr);
    positions::finalize_loop(&mut v, pos, 10_000, 20_000, 0, mgr, 30_000, 20_000);
    assert!(!vault::is_in_loop(&v), 0);
    sc.return_to_sender(cap); ts::return_shared(v); sc.end();
}
```

> **Implementer note:** `leverage_bps(c, b) = (c+b)/c` in bps, `ltv_bps(b, c, floor) = b/(c+floor)` in bps, both round **up**. For `prop_`, `borrowed < collateral/2` keeps leverage `< 15_000` and ltv `< 5_000`, comfortably inside the 30_000 / 8_000 limits even after round-up. Confirm the at-limit monkey arithmetic against `ltv.move` before adjusting numbers.

- [ ] **Step 2: Run to verify pass**

Run: `cd move/triloop && sui move test`
Expected: PASS — all tests including the 2 new property/monkey tests.

- [ ] **Step 3: Commit**

```bash
git add move/triloop/tests/positions_tests.move
git commit -m "test(triloop): positions round-trip property + at-limit monkey tests"
```

---

## Task 6: Notes + carry-forwards

**Files:**
- Modify: `move-notes.md`

- [ ] **Step 1: Append a Plan 1c section** to `move-notes.md` recording:
  - Modules: `triloop::positions` (LoopPosition hot-potato; `open_loop_begin`/`record_and_check`/`finalize_loop`); vault loop-state surface (`start_loop`/`end_loop`/`epoch`/`is_in_loop`).
  - Test count delta (Task 1: +4 vault; positions: happy + 4 invariant aborts + 2 open aborts + 2 property/monkey).
  - **Carry-forwards CF-1..CF-5** verbatim from the design doc §4: epoch provenance inert until Plan 2 (do NOT claim replay-defended); state stops at Idle↔InLoop (Settling/epoch-bump = Plan 2); `record_and_check` trusts primitives → Plan 2 must source from real `&MarginManager`/`&PredictPosition`; `&Clock`/staleness = Plan 2; limit bounds-validation = Plan 2.
  - Decision: dependency-injected boundary (primitives, not external types).
  - Note StrategistCap is now **live** (consumed by `open_loop_begin`) — closes Plan 1b carry-forward I-2.

- [ ] **Step 2: Commit**

```bash
git add move-notes.md
git commit -m "docs(triloop): Plan 1c move-notes (positions, carry-forwards, StrategistCap now live)"
```

---

## Self-Review

**Spec coverage:**
- §1 LoopPosition hot potato → Task 2. ✅
- §1 open_loop_begin/finalize_loop → Tasks 2, 4. ✅
- §1 record_and_check (dependency-injected primitives) → Task 3. ✅
- §2 API A-1 (public not entry) → Global Constraints + every fn signature. ✅
- §2 API A-2 (thread generics) → all fns `<Quote, Sleeve>`. ✅
- §2 vault surface (epoch getter + package-visible state transitions) → Task 1. ✅
- §3 scope cuts (no Clock, u64 params, no limit-validation) → reflected (no Clock/params object in any signature). ✅
- §4 CF-1..CF-5 → Task 6 records them. ✅
- §5 red-team vectors #1–#5 → #1 structural (hot-potato no-drop, Task 4 sole consumer); #2 Task 3 manager-swap; #3 Task 3 cross-vault; #4 shape-only (documented CF-1); #5 Task 4 killed + Task 1/4 double-open. ✅
- §6 test plan (happy/aborts/property/monkey) → Tasks 1–5. ✅

**Placeholder scan:** none — all steps contain runnable code/commands.

**Type consistency:** `LoopPosition` fields `{vault_id, epoch, expected_manager_id}` consistent across Tasks 2–4; `finalize_loop` arg order `(vault, pos, collateral, borrowed, payoff_floor, actual_manager_id, max_leverage_bps, ltv_limit_bps)` identical in Tasks 3, 4, 5; `record_and_check` mirrors it minus `vault`/`pos`-by-ref. Abort codes match `errors` (1/2/3/6/8/10/15) and origin modules (vault for state/kill/version; ltv for leverage/ltv; positions for epoch/manager). ✅

**Cross-task gotcha flagged:** the hot potato has no `drop`, so `positions_tests.move` cannot compile until `finalize_loop` exists (Task 4). Tasks 2 & 3 therefore commit the **source module only**; the test file goes green and is committed in Task 4. Steps call this out explicitly.
