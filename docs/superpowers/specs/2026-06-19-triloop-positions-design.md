# DESIGN — Plan 1c: `triloop::positions` (loop lifecycle + `record_and_check` invariant)

**Date**: 2026-06-19
**Status**: Design approved (brainstorming + sui-architect review) → next: `writing-plans`
**Parent design**: `docs/superpowers/specs/2026-06-18-deepbook-btc-vault-design.md` §4 (this is a slice of it).
**Builds on**: Plan 1 (`triloop::ltv`/`errors`/`nav`/`fees`, on `main`), Plan 1b (`triloop::vault`/`share`, on `main`).
**Network/toolchain**: Sui testnet; sui 1.73.1; edition `2024.beta`; dependency-free (no external pkgs in 1c).

---

## 1. Scope

The risk **keystone**: a hot-potato loop lifecycle that lets a shared `Vault` enforce
leverage/LTV/provenance bounds on a `MarginManager` it **cannot custody** (custody wall,
parent §1.3/§3). Three pieces:

1. `LoopPosition` — hot potato (no abilities) anchoring provenance at open time.
2. `open_loop_begin` / `finalize_loop` — the lifecycle (mint → consume).
3. `record_and_check` — the read-only-ref invariant (leverage + LTV + provenance asserts).

**Dependency boundary (decided 2026-06-19):** **dependency-injected.** `record_and_check`
takes position values as **primitives** (`collateral`/`borrowed`/`payoff_floor`/`actual_manager_id`),
NOT `&MarginManager`/`&PredictPosition`. Keeps 1c consistent with 1b (no external deps →
fully unit-testable). Plan 2 adds a thin adapter that reads the real `&MarginManager<DBTC,DBUSDC>`
/ `&PredictPosition` and feeds those primitives into `record_and_check`.

---

## 2. API (folds sui-architect findings A-1, A-2)

```move
module triloop::positions;

use triloop::ltv;
use triloop::errors;
use triloop::vault::{Self, Vault, StrategistCap};

/// Hot potato: NO abilities → must be consumed in-PTB by finalize_loop.
/// Binds the loop to (vault, epoch, manager) at OPEN time → provenance anchor
/// (can't be swapped/replayed mid-PTB).
public struct LoopPosition {
    vault_id: ID,
    epoch: u64,
    expected_manager_id: ID,
}

/// A-1: PUBLIC, not entry. Protocol 124 forbids hot-potato-entangled args on
/// non-public entry fns; the client PTB is the composition layer, so producer/
/// consumer must be `public` and composed by value.
/// A-2: threads the Vault generics.
public fun open_loop_begin<Quote, Sleeve>(
    _: &StrategistCap,
    vault: &mut Vault<Quote, Sleeve>,
    expected_manager_id: ID,
): LoopPosition {
    // asserts: version == VERSION (EWrongVersion), !killed (EKillSwitch),
    //          state == Idle (EWrongState); flips Idle -> InLoop
    // captures (object::id(vault), vault.epoch(), expected_manager_id)
}

/// The read-only-ref invariant. PUBLIC so Plan 2's adapter calls it after
/// reading the real &MarginManager/&PredictPosition. Read-only on the potato
/// (survives to finalize). A-2: threads generics.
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
    assert!(pos.vault_id == object::id(vault), errors::vault_mismatch());   // EVaultMismatch (code 9)
    assert!(pos.epoch == vault::epoch(vault), errors::epoch_mismatch());    // EEpochMismatch (inert until Plan 2 epoch bump)
    assert!(actual_manager_id == pos.expected_manager_id, errors::predict_manager_mismatch());
    ltv::assert_within_bounds(collateral, borrowed, payoff_floor, max_leverage_bps, ltv_limit_bps);
}

/// SOLE consumer of the potato → invariant is UNSKIPPABLE (calls record_and_check
/// before consuming). Flips InLoop -> Idle. A-1: public, not entry. A-2: generics.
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
    // flip InLoop -> Idle
}
```

**New vault surface needed (additive, no layout change):** `vault` must expose
`epoch()` getter + a state-transition API gated to this module (e.g. `set_in_loop`/
`set_idle` taking `&StrategistCap` or a friend-style guard). Resolve exact mechanism in
the plan; prefer the smallest addition that keeps `state` private to `vault`.

Error codes: reuses `EWrongVersion`/`EKillSwitch`/`EWrongState`/`EEpochMismatch`/
`EPredictManagerMismatch`/`ELeverageExceeded`/`ELtvExceeded`. Adds `EVaultMismatch` (code 9)
for vault-ID provenance — vault_id and epoch are distinct failure modes; epoch assert is
inert until Plan 2 per CF-1. Override of original "no new error codes" decision — split per
Rule-9 review (vault_id vs epoch are distinct failure modes; epoch assert is inert until
Plan 2 per CF-1).

---

## 3. Scope cuts (Rule 2 — Simplicity First)

- **No `&Clock`.** Oracle staleness is handled by the caller passing `payoff_floor = 0`
  (via `ltv::worst_case_payoff_floor` with `width_factor_bps = BPS_SCALE`). Clock-based
  staleness is Plan 2 protocol wiring. → carry-forward.
- **Params as plain `u64` args** (`max_leverage_bps`/`ltv_limit_bps`), not a `StrategyParams`
  object. The dynamic-field StrategyParams slot is a separate future slice.
- **Bounds-validation of the limits themselves** stays out of 1c — `record_and_check`
  trusts the strategist-passed `max_leverage_bps`/`ltv_limit_bps` are pre-validated. → carry-forward.

---

## 4. sui-architect carry-forwards (record, don't silently fix)

- **CF-1 (A-3) — epoch provenance is inert until Plan 2.** `vault.epoch` is `0` and never
  incremented in 1b/1c (no settle path). `pos.epoch == vault.epoch` always passes (0==0).
  The assert is correctly **shaped** but defends nothing until Plan 2 increments epoch at
  settle. **Do NOT claim "stale-epoch replay defended" as a live guarantee** (Rule 12) —
  it's structural-only until epoch advances.
- **CF-2 (A-4) — state machine stops at Idle↔InLoop.** `finalize_loop` returns to **`Idle`**
  (not `Settling`). The `Settling` state + epoch-bump + unrealized-upside crystallization
  are Plan 2's settle path. 1c only proves the open→check→close round-trip.
- **CF-3 (A-5) — `record_and_check` trusts primitives.** It's `public` and takes raw
  numbers; a caller passing fake low `borrowed` to pass the gate gains nothing because the
  real borrow lives in the `MarginManager` that Plan 2's adapter reads. **Plan 2 MUST source
  these primitives from the real `&MarginManager`/`&PredictPosition`, never from
  strategist-self-reported values.**
- **CF-4 — `&Clock`/staleness** (from §3) wired in Plan 2.
- **CF-5 — limit bounds-validation** (from §3) wired in Plan 2 (or reuse a `fees`-style
  `assert_*_bounds` hard cap).

---

## 5. Red-team vectors → tested defenses

| # | Attack | Defense | Live in 1c? |
|---|---|---|---|
| 1 | Skip the risk check entirely | `LoopPosition` has no `drop` → PTB can't end without `finalize_loop`, which calls `record_and_check` first | ✅ structural |
| 2 | Open against weak manager A, satisfy check with healthy manager B | `expected_manager_id` bound at `open_loop_begin`; `actual != expected` → `EPredictManagerMismatch` | ✅ |
| 3 | Reuse a `LoopPosition` against a different vault | `pos.vault_id != object::id(vault)` → `EVaultMismatch` (code 9) | ✅ |
| 4 | Stale-epoch replay | `pos.epoch != vault.epoch` → `EEpochMismatch` | ⚠️ shape-only (CF-1; epoch static at 0 until Plan 2) |
| 5 | Open while Killed / already InLoop | `open_loop_begin` asserts `!killed` + `state == Idle` → `EKillSwitch`/`EWrongState` | ✅ |

---

## 6. Test plan (TDD, dependency-free)

`tests/positions_tests.move`, `test_scenario` + 1b mock-coin vault:
- happy path: `open_loop_begin` → `record_and_check` passes within bounds → `finalize_loop` → state Idle.
- each red-team vector #2/#3/#5 as `#[expected_failure(abort_code = <N>)]` (numeric-literal
  form per lessons.md 2026-06-18).
- leverage/LTV boundary: at-limit passes, +1 bps aborts (`ELeverageExceeded`/`ELtvExceeded`).
- vector #1 proven by construction (hot-potato no-drop = compile-time; assert via a test that
  the only consumer runs the check).
- `#[random_test]` property: for random in-bounds `(collateral, borrowed, floor)`, finalize
  always succeeds and state returns to Idle (round-trip invariant).
- Monkey/extreme (per project test.md): tiny-collateral + huge-borrowed (sentinel→abort),
  zero floor (stale), u64-max inputs.

---

## 7. References
- Parent design §4: `docs/superpowers/specs/2026-06-18-deepbook-btc-vault-design.md`
- Plan 1b notes + carry-forwards: `move-notes.md`
- sui-architect review: this chat (A-1..A-5).
- Lessons: `tasks/lessons.md` (expected_failure numeric-literal form).
