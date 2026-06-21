# TriLoop Predict Leg (Plan 2b — LP-supply branch) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add a trustless Predict LP-supply leg — the vault supplies its DUSDC sleeve into the Predict AMM (`predict::supply<DUSDC>`), holds the returned `Coin<PLP>`, and prices LP deposit/withdraw off a keeper-pushed, bounded, conservative `predict_mark`.

**Architecture:** Mirror the merged Plan 2a iron_bank leg — `triloop::predict_adapter` as the SOLE import site for the predict package, a `triloop::predict` business layer, a local stub in `move/margin_iface`, StrategistCap Idle rebalance. The §0b live-RPC gate (Task 0) is COMPLETE: deployed Predict is an AMM LP vault, custody is M1, and the position value has NO on-chain reader → NAV uses a keeper mark bounded on-chain by the held PLP amount. Directional/M1 trading + unified multi-leg NAV defer to Plan 2c.

**Tech Stack:** Sui Move 2024 (sui 1.73.1, Protocol 126), predict package (testnet `0xf5ea…5138`), dynamic-field state, no oracle/Pyth in the NAV path.

## Global Constraints

- Move edition `2024.beta`; sui 1.73.1+.
- Adapter fns `public(package)`, business fns `public`, **NEVER `entry`**.
- `#[expected_failure]` uses the **numeric-literal** form `abort_code = <N>` + a const-name comment (lesson 2026-06-18).
- External predict types appear ONLY in `predict_adapter.move` and the `margin_iface` stub.
- Vault struct layout is **UNCHANGED** — all new state lives in dynamic fields on the vault UID (decision #7).
- The local stub keeps `sui move test` green; **PUBLISH swaps to the real git dep** + `--skip-dependency-verification`.
- Run `sui move test` (full triloop suite) green before every commit touching `move/triloop`.
- Distinct error codes per distinct failure mode (lesson 2026-06-20).
- Pinned facts (§0b): pkg `0xf5ea2b3749c65d6e56507cc35388719aadb28f9cab873696a2f8687f5c785138`, `Predict` obj `0xc8736204d12f0a7277c86388a68bf8a194b0a14c5538ad13f22cbd8e2a38028a`, DUSDC `0xe95040085976bfd54a1a07225cd46c8a2b4e8e2b6732f140a0fc49850ba73e1a::dusdc::DUSDC`, PLP `0xf5ea…5138::plp::PLP`. `supply<T>(&mut Predict, Coin<T>, &Clock, ctx): Coin<PLP>`, `withdraw<T>(&mut Predict, Coin<PLP>, &Clock, ctx): Coin<T>`, both permissionless.
- Constants: `MARK_CAP_BPS = 10_500`, `MAX_MARK_AGE_MS = 3_600_000`.
- Spec: `docs/superpowers/specs/2026-06-21-triloop-predict-leg-design.md` (v2). §0b detail: `move-notes.md` "Plan 2b §0b".

---

### Task 0: §0b verification gate — COMPLETE

Done (commits `ba91b51`, `f42a457`, `67f549d`). Custody verdict M1; LP-supply branch chosen; all signatures + the keeper-mark NAV decision pinned. No further action. (Detail: `.superpowers/sdd/task-0*-report.md`, `move-notes.md` "Plan 2b §0b".)

---

### Task 1: NAV safety math (pure, unit-tested)

**Files:**
- Modify: `move/triloop/sources/nav.move`
- Test: `move/triloop/tests/nav_tests.move` (existing nav test file; create if absent)

**Interfaces:**
- Consumes: nothing new.
- Produces: `nav::mark_within_bound(value: u64, held_plp: u64): bool`, `nav::mark_fresh(ts_ms: u64, now_ms: u64): bool`, and public const accessors `nav::mark_cap_bps(): u64`, `nav::max_mark_age_ms(): u64`.

- [ ] **Step 1: Write the failing tests.** Append to the nav test module:

```move
#[test]
fun mark_bound_allows_up_to_cap() {
    // 1.05x of 1_000_000 = 1_050_000 is the ceiling
    assert!(nav::mark_within_bound(1_000_000, 1_000_000), 0);   // 1.0x ok
    assert!(nav::mark_within_bound(1_050_000, 1_000_000), 1);   // exactly 1.05x ok
    assert!(!nav::mark_within_bound(1_050_001, 1_000_000), 2);  // above cap rejected
    assert!(nav::mark_within_bound(0, 0), 3);                   // nothing held, 0 ok
    assert!(!nav::mark_within_bound(1, 0), 4);                  // nothing held, >0 rejected
}

#[test]
fun mark_freshness_boundary() {
    assert!(nav::mark_fresh(1_000, 1_000), 0);                       // same ts
    assert!(nav::mark_fresh(1_000, 1_000 + nav::max_mark_age_ms()), 1); // exactly max age
    assert!(!nav::mark_fresh(1_000, 1_001 + nav::max_mark_age_ms()), 2); // over max age
    assert!(!nav::mark_fresh(2_000, 1_000), 3);                      // now < ts (skew)
}
```

- [ ] **Step 2: Run to verify they fail.**

Run: `cd move/triloop && sui move test mark_`
Expected: FAIL — `mark_within_bound` / `mark_fresh` undefined.

- [ ] **Step 3: Implement in `nav.move`.**

```move
const MARK_CAP_BPS: u64 = 10_500;        // 1.05x of held PLP face
const MAX_MARK_AGE_MS: u64 = 3_600_000;  // 1h

public fun mark_cap_bps(): u64 { MARK_CAP_BPS }
public fun max_mark_age_ms(): u64 { MAX_MARK_AGE_MS }

/// Upper bound on a keeper-pushed predict mark: must not exceed held_plp * 1.05.
/// held_plp is on-chain, so this caps keeper NAV inflation (drain defense).
public fun mark_within_bound(value: u64, held_plp: u64): bool {
    (value as u128) <= (held_plp as u128) * (MARK_CAP_BPS as u128) / 10_000
}

/// A mark is fresh iff now is at/after ts and within MAX_MARK_AGE_MS.
public fun mark_fresh(ts_ms: u64, now_ms: u64): bool {
    now_ms >= ts_ms && now_ms - ts_ms <= MAX_MARK_AGE_MS
}
```

- [ ] **Step 4: Run to verify they pass.**

Run: `cd move/triloop && sui move test mark_`
Expected: PASS (both).

- [ ] **Step 5: Run full suite, then commit.**

Run: `cd move/triloop && sui move test`
Expected: PASS (57 prior + 2 new).

```bash
git add move/triloop/sources/nav.move move/triloop/tests/
git commit -m "feat(triloop): nav mark-bound + mark-freshness pure safety math (Plan 2b Task 1)"
```

---

### Task 2: Vault NAV threading + sleeve movement (pure, unit-tested)

**Files:**
- Modify: `move/triloop/sources/vault.move`, `move/triloop/sources/ironbank.move`
- Test: the existing vault test file

**Interfaces:**
- Consumes: `nav::live_nav(idle, ironbank_value, payoff_floor, predict_dusdc, margin_debt)` (the `predict_dusdc` slot already exists), `take_idle`/`return_idle`.
- Produces:
  - `public(package) fun current_nav_with<Q,S>(vault, ironbank_value: u64, predict_value: u64): u128`
  - `public(package) fun take_sleeve<Q,S>(vault, amount: u64): Balance<S>`
  - `public(package) fun return_sleeve<Q,S>(vault, funds: Balance<S>)`
  - `deposit`/`withdraw` gain a `predict_value: u64` param after `ironbank_value`.

- [ ] **Step 1: Write the failing tests.** Append to the vault test module (use existing helpers; match their real names):

```move
#[test]
fun nav_includes_predict_value() {
    let mut ctx = tx_context::dummy();
    let mut v = new_test_vault(&mut ctx);
    fund_idle(&mut v, 1_000_000, &mut ctx);
    // idle 1_000_000 + ironbank 0 + predict 250_000 = 1_250_000
    assert!(vault::current_nav_with(&v, 0, 250_000) == 1_250_000, 0);
    destroy_test_vault(v);
}

#[test]
fun deposit_direction_no_drain_no_dilution() {
    // Rule-9 keystone: with a predict_value marked, deposit-then-withdraw never extracts
    // more than deposited, and an existing LP's share value never drops on a new deposit.
    let mut ctx = tx_context::dummy();
    let mut v = new_test_vault(&mut ctx);
    let pv = 4_000_000u64;
    let lp0 = vault::deposit(&mut v, mint_q(10_000_000, &mut ctx), 0, pv, &mut ctx);
    let nav_before = vault::current_nav_with(&v, 0, pv);
    let shares_before = vault::total_shares(&v);
    let lp1 = vault::deposit(&mut v, mint_q(5_000_000, &mut ctx), 0, pv, &mut ctx);
    let nav_after = vault::current_nav_with(&v, 0, pv);
    // share price non-decreasing: nav_after/shares_after >= nav_before/shares_before
    assert!(nav_after * (shares_before as u128) >= nav_before * (vault::total_shares(&v) as u128), 1);
    let back = vault::withdraw(&mut v, lp1, 0, pv, &mut ctx);
    assert!(coin::value(&back) <= 5_000_000, 2);   // no drain
    burn_q(back); burn_share(lp0);
    destroy_test_vault(v);
}
```

- [ ] **Step 2: Run to verify they fail.**

Run: `cd move/triloop && sui move test nav_includes_predict_value deposit_direction`
Expected: FAIL — `current_nav_with` arity mismatch.

- [ ] **Step 3: Thread predict value through vault NAV.** In `vault.move`:

```move
public(package) fun current_nav_with<Quote, Sleeve>(
    vault: &Vault<Quote, Sleeve>,
    ironbank_value: u64,
    predict_value: u64,
): u128 {
    nav::live_nav(balance::value(&vault.idle), ironbank_value, 0, predict_value, 0)
}

public fun current_nav<Quote, Sleeve>(vault: &Vault<Quote, Sleeve>): u128 {
    current_nav_with(vault, 0, 0)
}
```

Update `deposit` and `withdraw` to take `predict_value: u64` (after `ironbank_value`) and pass it through every `current_nav_with(...)` inside them.

- [ ] **Step 4: Add sleeve movement** in `vault.move` (mirror `take_idle`/`return_idle`):

```move
public(package) fun take_sleeve<Quote, Sleeve>(
    vault: &mut Vault<Quote, Sleeve>, amount: u64,
): Balance<Sleeve> { balance::split(&mut vault.sleeve, amount) }

public(package) fun return_sleeve<Quote, Sleeve>(
    vault: &mut Vault<Quote, Sleeve>, funds: Balance<Sleeve>,
) { balance::join(&mut vault.sleeve, funds) }
```

- [ ] **Step 5: Fix the iron_bank caller** in `ironbank.move` — every `vault::deposit`/`vault::withdraw` now needs the extra `predict_value` arg; pass `0` (iron_bank deposit reads no predict position — CF-1):

```move
vault::deposit(vault, payment, value, 0, ctx)
vault::withdraw(vault, shares, value, 0, ctx)
```

Update existing vault tests calling `deposit`/`withdraw`/`current_nav_with` to the new arity (add `0`).

- [ ] **Step 6: Run full suite, then commit.**

Run: `cd move/triloop && sui move test`
Expected: PASS (prior + 2 new).

```bash
git add move/triloop/sources/vault.move move/triloop/sources/ironbank.move move/triloop/tests/
git commit -m "feat(triloop): thread predict value through vault NAV + sleeve take/return (Plan 2b Task 2)"
```

---

### Task 3: Predict interface stub in `margin_iface`

**Files:**
- Create: `move/margin_iface/sources/predict.move`
- Create: `move/margin_iface/sources/plp.move`
- Modify: `move/margin_iface/Move.toml` (add the predict package address `0xf5ea…5138`)

**Interfaces:**
- Produces: `<predict>::predict` (`Predict has key`; `supply`/`withdraw` abort-0) and `<predict>::plp` (`PLP has drop`) so `predict_adapter.move` compiles in the unit-test build.

Validated by `sui move build`, NOT unit tests (bodies never run).

- [ ] **Step 1: Write `plp.move`.**

```move
/// Interface stub — predict package PLP LP-token witness. Real abilities: `drop`.
/// Held by the vault as `Coin<PLP>`. Build-gated only; never runs on-chain.
module predict::plp;

public struct PLP has drop {}
```

- [ ] **Step 2: Write `predict.move`** (signatures verbatim from §0b):

```move
/// Interface stub — predict AMM LP vault. Types + only the fns the predict adapter
/// calls, signatures matching the deployed package (move-notes "Plan 2b §0b").
/// Bodies `abort 0` never execute — the real package runs at runtime. Build-gated only.
module predict::predict;

use sui::clock::Clock;
use sui::coin::Coin;
use predict::plp::PLP;

/// Real abilities: `key`. Shared AMM vault object. `id` placeholder suffices for linking.
public struct Predict has key { id: UID }

/// Supply `coin` as LP; returns LP tokens. Real return: Coin<PLP>.
public fun supply<T>(
    _self: &mut Predict, _coin: Coin<T>, _clock: &Clock, _ctx: &mut TxContext,
): Coin<PLP> { abort 0 }

/// Redeem `plp` for the underlying. Real return: Coin<T>.
public fun withdraw<T>(
    _self: &mut Predict, _plp: Coin<PLP>, _clock: &Clock, _ctx: &mut TxContext,
): Coin<T> { abort 0 }
```

- [ ] **Step 3: Add the predict address to `Move.toml`.** Mirror the existing `deepbook_margin` block:

```toml
[addresses]
# ... existing ...
predict = "0xf5ea2b3749c65d6e56507cc35388719aadb28f9cab873696a2f8687f5c785138"
```

- [ ] **Step 4: Build to verify the stub compiles.**

Run: `cd move/margin_iface && sui move build`
Expected: PASS (unused-param warnings OK).

- [ ] **Step 5: Commit.**

```bash
git add move/margin_iface/
git commit -m "feat(triloop): predict + plp interface stub in margin_iface (Plan 2b Task 3)"
```

---

### Task 4: `triloop::predict_adapter` (sole import site) + error codes

**Files:**
- Modify: `move/triloop/sources/errors.move`
- Create: `move/triloop/sources/predict_adapter.move`

**Interfaces:**
- Consumes: the stub from Task 3; `vault::uid`/`uid_mut`; `nav::mark_within_bound`.
- Produces (all `public(package)`):
  - `install(vault_uid, predict)`; `assert_predict(vault_uid, predict)`;
  - `supply(vault_uid, predict, coin: Coin<DUSDC>, clock)`; `withdraw(vault_uid, predict, plp_amount: Option<u64>, clock, ctx): Coin<DUSDC>`;
  - `held_plp(vault_uid): u64`; `set_mark(vault_uid, value, ts_ms)`; `read_mark(vault_uid): (u64,u64)`; `has_plp(vault_uid): bool`.

NOT Move-unit-testable (calls `abort 0` stubs) — `sui move build` + Task 6 e2e.

- [ ] **Step 1: Add error codes** to `errors.move` (next free after 19):

```move
const EWrongPredict: u64 = 20;
const EStaleMark: u64 = 21;
const EMarkTooHigh: u64 = 22;

public fun wrong_predict(): u64 { EWrongPredict }
public fun stale_mark(): u64 { EStaleMark }
public fun mark_too_high(): u64 { EMarkTooHigh }
```

- [ ] **Step 2: Write `predict_adapter.move`** (the type alias `<predict>` resolves to the `predict` address from Move.toml; DUSDC is the `Sleeve` type param `S` at the call site):

```move
/// SOLE import site for the external predict package (Plan 2b LP-supply leg). Holds the
/// vault's Coin<PLP> + the pinned Predict id + the keeper mark in dynamic fields on the
/// vault UID so external types never reach vault.move. NOT Move-unit-testable — build + e2e.
module triloop::predict_adapter;

use std::option::Option;
use sui::clock::Clock;
use sui::coin::{Self, Coin};
use sui::dynamic_field as df;
use triloop::errors;
use triloop::nav;
use predict::predict::{Self as predict, Predict};
use predict::plp::PLP;

public struct PlpKey() has copy, drop, store;      // holds Coin<PLP>
public struct PredictKey() has copy, drop, store;  // pinned Predict object id
public struct MarkKey() has copy, drop, store;     // holds Mark
public struct Mark has copy, drop, store { value: u64, ts_ms: u64 }

public(package) fun install(vault_uid: &mut UID, predict: &Predict) {
    assert!(!df::exists(vault_uid, PredictKey()), errors::cap_already_installed());
    df::add(vault_uid, PredictKey(), object::id(predict));
}

fun assert_predict(vault_uid: &UID, predict: &Predict) {
    assert!(df::exists(vault_uid, PredictKey()), errors::wrong_predict());
    let pinned: ID = *df::borrow(vault_uid, PredictKey());
    assert!(object::id(predict) == pinned, errors::wrong_predict());
}

public(package) fun has_plp(vault_uid: &UID): bool { df::exists(vault_uid, PlpKey()) }

public(package) fun held_plp(vault_uid: &UID): u64 {
    if (df::exists(vault_uid, PlpKey())) {
        coin::value<PLP>(df::borrow(vault_uid, PlpKey()))
    } else { 0 }
}

public(package) fun supply<S>(
    vault_uid: &mut UID, predict_obj: &mut Predict, coin: Coin<S>, clock: &Clock, ctx: &mut TxContext,
) {
    assert_predict(vault_uid, predict_obj);
    let plp = predict::supply<S>(predict_obj, coin, clock, ctx);
    if (df::exists(vault_uid, PlpKey())) {
        let held: &mut Coin<PLP> = df::borrow_mut(vault_uid, PlpKey());
        coin::join(held, plp);
    } else {
        df::add(vault_uid, PlpKey(), plp);
    }
}

public(package) fun withdraw<S>(
    vault_uid: &mut UID, predict_obj: &mut Predict, plp_amount: Option<u64>, clock: &Clock, ctx: &mut TxContext,
): Coin<S> {
    assert_predict(vault_uid, predict_obj);
    let held: &mut Coin<PLP> = df::borrow_mut(vault_uid, PlpKey());
    let to_redeem = if (option::is_some(&plp_amount)) {
        coin::split(held, *option::borrow(&plp_amount), ctx)
    } else {
        let all = coin::value(held);
        coin::split(held, all, ctx)
    };
    predict::withdraw<S>(predict_obj, to_redeem, clock, ctx)
}

/// Keeper-pushed mark, upper-bounded by the on-chain held PLP amount (drain defense).
public(package) fun set_mark(vault_uid: &mut UID, value: u64, ts_ms: u64) {
    assert!(nav::mark_within_bound(value, held_plp(vault_uid)), errors::mark_too_high());
    if (df::exists(vault_uid, MarkKey())) {
        let m: &mut Mark = df::borrow_mut(vault_uid, MarkKey());
        m.value = value; m.ts_ms = ts_ms;
    } else {
        df::add(vault_uid, MarkKey(), Mark { value, ts_ms });
    }
}

public(package) fun read_mark(vault_uid: &UID): (u64, u64) {
    if (df::exists(vault_uid, MarkKey())) {
        let m: &Mark = df::borrow(vault_uid, MarkKey());
        (m.value, m.ts_ms)
    } else { (0, 0) }
}
```

- [ ] **Step 3: Build, then run the unit suite.**

Run: `cd move/triloop && sui move build && sui move test`
Expected: PASS (same test count as Task 2; adapter itself untested).

- [ ] **Step 4: Commit.**

```bash
git add move/triloop/sources/errors.move move/triloop/sources/predict_adapter.move
git commit -m "feat(triloop): predict_adapter sole-import-site + error codes 20-22 (Plan 2b Task 4)"
```

---

### Task 5: `triloop::predict` business layer

**Files:**
- Create: `move/triloop/sources/predict.move`

**Interfaces:**
- Consumes: `predict_adapter` (Task 4); `nav::mark_fresh`; `vault::{deposit, withdraw, take_sleeve, return_sleeve, assert_rebalanceable, uid, uid_mut, epoch, AdminCap, StrategistCap}`.
- Produces: `install_predict`, `deposit`, `withdraw`, `supply_to_predict`, `withdraw_from_predict`, `update_mark`, events `PredictSupplied`/`PredictWithdrawn`/`MarkUpdated`.

Build-gated + e2e, not unit-tested.

- [ ] **Step 1: Write `predict.move`.**

```move
/// Public Predict LP-supply business layer (Plan 2b). deposit/withdraw price off the
/// keeper-pushed predict mark (deposit asserts freshness; withdraw uses it as a
/// conservative floor). supply/withdraw = StrategistCap Idle rebalance over the DUSDC
/// sleeve. Build + e2e only. CF-1: passes ironbank_value 0 (single-leg pricing).
module triloop::predict;

use sui::clock::Clock;
use sui::coin::{Self, Coin};
use sui::event;
use triloop::nav;
use triloop::predict_adapter as adapter;
use triloop::errors;
use triloop::share::SHARE;
use triloop::vault::{Self, Vault, AdminCap, StrategistCap};
use predict::predict::Predict;

public struct PredictSupplied has copy, drop { vault_id: ID, amount: u64, held_plp: u64, epoch: u64 }
public struct PredictWithdrawn has copy, drop { vault_id: ID, payout: u64, held_plp: u64, epoch: u64 }
public struct MarkUpdated has copy, drop { vault_id: ID, value: u64, ts_ms: u64, epoch: u64 }

public fun install_predict<Q, S>(_: &AdminCap, vault: &mut Vault<Q, S>, predict: &Predict) {
    adapter::install(vault::uid_mut(vault), predict);
}

/// Deposit priced off the marked predict value; asserts the mark is fresh when a
/// position is held (a stale/too-high mark must not let a depositor dilute LPs).
public fun deposit<Q, S>(
    vault: &mut Vault<Q, S>, payment: Coin<Q>, clock: &Clock, ctx: &mut TxContext,
): Coin<SHARE> {
    let value = read_fresh_mark(vault, clock);
    vault::deposit(vault, payment, 0, value, ctx)
}

/// Withdraw priced off the marked value used as a conservative floor (no freshness
/// assert — an old floor only under-pays the withdrawer, always safe for remaining LPs).
public fun withdraw<Q, S>(
    vault: &mut Vault<Q, S>, shares: Coin<SHARE>, clock: &Clock, ctx: &mut TxContext,
): Coin<Q> {
    let (value, _ts) = adapter::read_mark(vault::uid(vault));
    vault::withdraw(vault, shares, 0, value, ctx)
}

fun read_fresh_mark<Q, S>(vault: &Vault<Q, S>, clock: &Clock): u64 {
    let (value, ts) = adapter::read_mark(vault::uid(vault));
    if (adapter::has_plp(vault::uid(vault))) {
        assert!(nav::mark_fresh(ts, clock.timestamp_ms()), errors::stale_mark());
    };
    value
}

public fun supply_to_predict<Q, S>(
    _: &StrategistCap, vault: &mut Vault<Q, S>, predict: &mut Predict,
    amount: u64, clock: &Clock, ctx: &mut TxContext,
) {
    vault::assert_rebalanceable(vault);
    let vault_id = object::id(vault);
    let epoch = vault::epoch(vault);
    let funds = vault::take_sleeve(vault, amount);   // aborts if amount > sleeve
    let c = coin::from_balance(funds, ctx);
    adapter::supply<S>(vault::uid_mut(vault), predict, c, clock, ctx);
    let held = adapter::held_plp(vault::uid(vault));
    event::emit(PredictSupplied { vault_id, amount, held_plp: held, epoch });
}

public fun withdraw_from_predict<Q, S>(
    _: &StrategistCap, vault: &mut Vault<Q, S>, predict: &mut Predict,
    plp_amount: Option<u64>, clock: &Clock, ctx: &mut TxContext,
) {
    vault::assert_rebalanceable(vault);
    let vault_id = object::id(vault);
    let epoch = vault::epoch(vault);
    let c = adapter::withdraw<S>(vault::uid_mut(vault), predict, plp_amount, clock, ctx);
    let payout = coin::value(&c);
    vault::return_sleeve(vault, coin::into_balance(c));
    let held = adapter::held_plp(vault::uid(vault));
    event::emit(PredictWithdrawn { vault_id, payout, held_plp: held, epoch });
}

/// StrategistCap pushes a conservative mark (computed off-chain at the floor ratio).
/// The adapter bounds it by held PLP on-chain (EMarkTooHigh).
public fun update_mark<Q, S>(
    _: &StrategistCap, vault: &mut Vault<Q, S>, value: u64, clock: &Clock,
) {
    let vault_id = object::id(vault);
    let epoch = vault::epoch(vault);
    let ts = clock.timestamp_ms();
    adapter::set_mark(vault::uid_mut(vault), value, ts);
    event::emit(MarkUpdated { vault_id, value, ts_ms: ts, epoch });
}
```

- [ ] **Step 2: Build, then run the unit suite.**

Run: `cd move/triloop && sui move build && sui move test`
Expected: PASS (same count as Task 4).

- [ ] **Step 3: Commit.**

```bash
git add move/triloop/sources/predict.move
git commit -m "feat(triloop): predict LP-supply business layer + keeper mark (Plan 2b Task 5)"
```

---

### Task 6: testnet e2e round-trip

**Files:**
- Create: `scripts/e2e/predict-roundtrip.sh`

**Interfaces:**
- Consumes: the deployed triloop package (publish with the real predict git dep swapped in + `--skip-dependency-verification`), the §0b predict IDs.
- Produces: a green round-trip proving stub-ABI ↔ deployed-package linkage for the LP-supply leg.

Mirror `scripts/e2e/ironbank-roundtrip.sh`. Prefer gRPC/GraphQL over JSON-RPC where the existing script allows (P126).

- [ ] **Step 1: Write the script** asserting:
  1. Publish triloop with the real predict dep (Move.toml swap, `--skip-dependency-verification`); capture pkg + Vault IDs.
  2. `seed_sleeve` DUSDC into the vault.
  3. `install_predict` (assert 2nd call aborts `ECapAlreadyInstalled` = 16).
  4. `supply_to_predict` an amount; assert `PredictSupplied` fired and `held_plp` > 0.
  5. `update_mark` with a value ≤ 1.05× held; assert `MarkUpdated`; assert `current_nav` (read PTB) reflects it.
  6. assert `update_mark` with value > 1.05× held aborts `EMarkTooHigh` (= 22).
  7. `deposit` then `withdraw` priced off the mark; assert no drain (withdraw ≤ deposit at flat mark).
  8. `withdraw_from_predict` (None = all); assert `PredictWithdrawn`, DUSDC (≥ supplied, spread) back in sleeve.
  9. assert a `deposit` with a stale mark aborts `EStaleMark` (= 21) — simulate by advancing time past `MAX_MARK_AGE_MS` without re-marking (or document if testnet clock control is infeasible and assert the fresh path only).

- [ ] **Step 2: Run on testnet.**

Run: `bash scripts/e2e/predict-roundtrip.sh`
Expected: all steps GREEN; real predict `supply`/`withdraw` observed.

- [ ] **Step 3: Commit.**

```bash
git add scripts/e2e/predict-roundtrip.sh
git commit -m "test(triloop): testnet e2e predict LP-supply round-trip — stub-ABI ↔ real predict linkage (Plan 2b Task 6)"
```

---

### Task 7: Move review chain + notes

**Files:**
- Modify: `move-notes.md`, `tasks/progress.md`

- [ ] **Step 1: Run the Move review chain** (project routing — NO generic reviewer on Move): `move-code-quality` → `sui-security-guard` → `sui-red-team`. Red-team focus: the `MARK_CAP_BPS` upper bound (drain via inflated mark), the deposit-fresh / withdraw-floor staleness asymmetry (dilution via stale-low mark), `PredictKey`/`PlpKey`/`MarkKey` df forgery, and the CF-1 single-leg-pricing assumption.

- [ ] **Step 2: Fix any Critical/Important findings**, re-run until clean.

- [ ] **Step 3: Update `move-notes.md`** (Plan 2b section: shipped modules, LP-supply branch, keeper-mark design + rails, stub decision, CF-1) and `tasks/progress.md` (Plan 2b done; directional M1 + unified NAV → 2c).

- [ ] **Step 4: Commit.**

```bash
git add move-notes.md tasks/progress.md
git commit -m "docs(triloop): Plan 2b move-notes + review verdict — Predict LP-supply leg complete (Plan 2b Task 7)"
```

---

## Self-Review

**Spec coverage:** §2 §0b → Task 0 (done). §3 rails: upper-bound + freshness math → Task 1; deposit-fresh/withdraw-floor → Task 5; on-chain `held_plp` bound enforcement → Task 4 `set_mark`. §4.1 adapter (PlpKey/PredictKey/MarkKey, public-not-entry) → Task 4. §4.2 business layer (install AdminCap, StrategistCap rebalance, update_mark) → Task 5. §4.3 vault glue → Task 2. §4.4 nav math → Task 1. §4.5 stub → Task 3. §5 tests (mark-bound + freshness + deposit-direction Rule-9) → Tasks 1-2; e2e → Task 6. §6 error codes → Task 4. §7 CF-1 → flagged in Tasks 2/5/7. All covered.

**Placeholder scan:** All code is concrete (signatures pinned in §0b). The only deferral is the `<predict>` address alias (resolved by Move.toml in Task 3) — not a placeholder. No "TBD"/"handle edge cases".

**Type consistency:** `current_nav_with(vault, ironbank_value, predict_value)` 3-arg consistent across Tasks 2/5 + the iron_bank caller fix. `deposit`/`withdraw` 4-value-arg (`..., ironbank_value, predict_value, ...`) consistent Task 2 (vault) ↔ Task 5 (predict passes ironbank 0). `adapter::supply<S>`/`withdraw<S>`/`held_plp`/`read_mark`/`set_mark` signatures consistent Task 4 ↔ Task 5. `nav::mark_within_bound`/`mark_fresh` consistent Task 1 ↔ Tasks 4/5. df keys `PlpKey`/`PredictKey`/`MarkKey` consistent within Task 4. `EMarkTooHigh=22`/`EStaleMark=21`/`EWrongPredict=20` consistent Tasks 4/6.
