# TriLoop Predict Leg (Plan 2b) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add the Predict protocol leg — open/settle a Predict range position as a `StrategistCap`-gated Idle rebalance over the vault's `sleeve: Balance<DUSDC>`, with an oracle-derived worst-case floor injected into NAV so LP deposit/withdraw stay fair any-state.

**Architecture:** Mirror the merged Plan 2a iron_bank playbook exactly — a `triloop::predict_adapter` as the SOLE import site for the external predict package, a `triloop::predict` business layer, a local interface stub in `move/margin_iface` so `sui move test` stays green, and a live-RPC §0b verification GATE before any code. The Predict-open path is a standalone Idle rebalance (NOT LoopPosition); margin leg + real `record_and_check` refs are Plan 2c.

**Tech Stack:** Sui Move 2024 (sui 1.73.1, Protocol 126), `deepbook` predict package (testnet), dynamic-field cap custody, Pyth/MarketOracle freshness.

## Global Constraints

- Move edition `2024.beta` (matches existing `move/triloop/Move.toml`); sui 1.73.1+.
- Adapter fns `public(package)`, business fns `public`, **NEVER `entry`** (Protocol 124 potato rule + P126 entry-arg rule).
- `#[expected_failure]` uses the **numeric-literal** form `abort_code = <N>` + a const-name comment (centralized-errors lesson, 2026-06-18) — NOT the qualified-path form.
- External predict types appear ONLY in `predict_adapter.move` and the `margin_iface` stub — never in `vault.move`/`nav.move`/`predict.move` signatures beyond `&`-handles passed through.
- The local stub keeps the unit-test loop green; **PUBLISH swaps to the real git dep** + `sui client publish --skip-dependency-verification` (same as 2a).
- Run `sui move test` (full triloop suite) green before every commit that touches `move/triloop`.
- Distinct error codes per distinct failure mode (Rule-9 lesson, 2026-06-20).
- Spec: `docs/superpowers/specs/2026-06-21-triloop-predict-leg-design.md`. Verified API baseline: `docs/specs/2026-06-01-verified-protocol-api.md` (⚠️ `main`-branch; Task 0 output overrides it).

---

### Task 0: §0b BLOCKING verification gate (live RPC, NO code)

**Files:**
- Modify: `move-notes.md` (append a "Plan 2b §0b" section)

**Interfaces:**
- Consumes: nothing.
- Produces: the pinned predict ABI + IDs that Tasks 2-5 reference — real `expiry_market::mint` / `redeem` signatures, the floor-reader fn/field, custody verdict (trustless vs M1), testnet package + shared-object IDs, DUSDC coin type, and whether the floor read needs `&PythSource` or only `MarketOracle` + `&Clock`.

This task writes NO Move/TS code. It resolves the custody conflict and pins the real ABI before any layer is built. Use gRPC/GraphQL where practical (P126: JSON-RPC deactivates 2026-07-31), or `sui client` against testnet.

- [ ] **Step 1: Resolve the custody conflict.** On the deployed testnet predict package, verify whether `PredictTradeCap`/`DepositCap`/`WithdrawCap` (or whatever delegation caps exist) have `key + store`, and whether a `generate_proof_as_trader(cap)`-style path lets a non-owner drive `mint`/`redeem`. Inspect with `sui client object <pkg>` / decompile (`sui-decompile` skill) the `predict_manager` + `expiry_market` modules. Record the verdict: **TRUSTLESS** (vault holds caps) or **M1** (keeper-EOA owns manager, vault pins ID only).

- [ ] **Step 2: Pin signatures + IDs.** Capture the real, currently-deployed signatures for `expiry_market::mint`, `expiry_market::redeem` (note the settled-branch permissionless path), the `MarketOracle` / `ExpiryMarket` / `PredictManager` types, the predict package ID + shared-object IDs, and the DUSDC coin type. Note any divergence from `docs/specs/2026-06-01-verified-protocol-api.md`.

- [ ] **Step 3: Confirm the floor reader (A-1/A-5).** Identify which on-chain fn/field yields the worst-case redeemable value for an open `order_id` (`strike_exposure`, `MarketOracle` price, `allocated_capital`, or a position record). Confirm whether it requires a live `&PythSource` (+ Pyth freshness) or only `MarketOracle`'s stored price + its timestamp for the `EOracleStale` check. If no direct reader exists, write the floor formula (strikes + oracle) and confirm each input is on-chain readable.

- [ ] **Step 4: Write the §0b section to `move-notes.md`** with all of the above, headlined by the custody verdict and any signature corrections vs the spec.

- [ ] **Step 5: GATE decision.** If the cap-proof model is ABSENT (custody falls back to M1), STOP and surface to the user as a design-branch decision (M1 conflicts with iron_bank's trustless model) before proceeding. If TRUSTLESS confirmed, proceed to Task 1. Either way, commit:

```bash
git add move-notes.md
git commit -m "docs(triloop): Plan 2b Task 0 — §0b live-RPC verification (custody verdict + pinned predict ABI/IDs)"
```

---

### Task 1: Vault NAV threading + sleeve movement (pure, unit-tested)

**Files:**
- Modify: `move/triloop/sources/vault.move`
- Test: `move/triloop/tests/vault_tests.move` (or the existing vault test file)

**Interfaces:**
- Consumes: existing `nav::live_nav(idle, ironbank_value, payoff_floor, predict_dusdc, margin_debt)` (the `payoff_floor` slot already exists), existing `take_idle`/`return_idle`.
- Produces:
  - `public(package) fun current_nav_with<Q,S>(vault, ironbank_value: u64, predict_floor: u64): u128`
  - `public(package) fun take_sleeve<Q,S>(vault, amount: u64): Balance<S>`
  - `public(package) fun return_sleeve<Q,S>(vault, funds: Balance<S>)`
  - `deposit`/`withdraw` gain a `predict_floor: u64` param after `ironbank_value`.

- [ ] **Step 1: Write the failing tests.** Append to the vault test module:

```move
#[test]
fun nav_includes_predict_floor() {
    let mut ctx = tx_context::dummy();
    let mut v = new_test_vault(&mut ctx);          // existing helper
    fund_idle(&mut v, 1_000_000, &mut ctx);        // existing helper: 1.0 DBUSDC idle
    // idle 1_000_000 + ironbank 0 + predict_floor 250_000 = 1_250_000
    assert!(vault::current_nav_with(&v, 0, 250_000) == 1_250_000, 0);
    destroy_test_vault(v);
}

#[test]
fun deposit_direction_no_drain_no_dilution() {
    // Rule-9 keystone: with a position floor open, deposit-then-withdraw never extracts
    // more than deposited, and an existing LP's share value never drops on a new deposit.
    let mut ctx = tx_context::dummy();
    let mut v = new_test_vault(&mut ctx);
    fund_idle(&mut v, 10_000_000, &mut ctx);
    let floor = 4_000_000u64;                       // open Predict position worth >= floor
    // seed an initial LP so total_shares > 0
    let lp0 = vault::deposit(&mut v, mint_q(10_000_000, &mut ctx), 0, floor, &mut ctx);
    let nav_before = vault::current_nav_with(&v, 0, floor);
    let shares_before = vault::total_shares(&v);
    // new depositor adds 5.0; must not dilute lp0 (share price non-decreasing)
    let lp1 = vault::deposit(&mut v, mint_q(5_000_000, &mut ctx), 0, floor, &mut ctx);
    let nav_after = vault::current_nav_with(&v, 0, floor);
    // share price = nav/total_shares must not fall
    assert!(nav_after * (shares_before as u128) >= nav_before * (vault::total_shares(&v) as u128) - nav_before, 1);
    // immediate withdraw of lp1 returns <= what was put in (no drain)
    let back = vault::withdraw(&mut v, lp1, 0, floor, &mut ctx);
    assert!(coin::value(&back) <= 5_000_000, 2);
    burn_q(back); burn_share(lp0);
    destroy_test_vault(v);
}
```

(Use the existing test helpers in the vault test file; if `mint_q`/`burn_q`/`burn_share` names differ, match the existing ones.)

- [ ] **Step 2: Run tests to verify they fail.**

Run: `cd move/triloop && sui move test nav_includes_predict_floor deposit_direction`
Expected: FAIL — `current_nav_with` arity mismatch (takes 1 value arg today).

- [ ] **Step 3: Thread the predict floor through vault NAV.** In `vault.move`:

```move
public(package) fun current_nav_with<Quote, Sleeve>(
    vault: &Vault<Quote, Sleeve>,
    ironbank_value: u64,
    predict_floor: u64,
): u128 {
    nav::live_nav(balance::value(&vault.idle), ironbank_value, predict_floor, 0, 0)
}

public fun current_nav<Quote, Sleeve>(vault: &Vault<Quote, Sleeve>): u128 {
    current_nav_with(vault, 0, 0)
}
```

Update `deposit` and `withdraw` to take `predict_floor: u64` (placed after `ironbank_value`) and pass it through every `current_nav_with(...)` call inside them.

- [ ] **Step 4: Add sleeve movement.** In `vault.move`, mirror `take_idle`/`return_idle`:

```move
public(package) fun take_sleeve<Quote, Sleeve>(
    vault: &mut Vault<Quote, Sleeve>,
    amount: u64,
): Balance<Sleeve> {
    balance::split(&mut vault.sleeve, amount)
}

public(package) fun return_sleeve<Quote, Sleeve>(
    vault: &mut Vault<Quote, Sleeve>,
    funds: Balance<Sleeve>,
) {
    balance::join(&mut vault.sleeve, funds)
}
```

- [ ] **Step 5: Fix the iron_bank caller.** In `move/triloop/sources/ironbank.move`, every `vault::deposit(...)` / `vault::withdraw(...)` call now needs the extra `predict_floor` arg — pass `0` (iron_bank deposit/withdraw reads no predict position):

```move
vault::deposit(vault, payment, value, 0, ctx)   // was: (vault, payment, value, ctx)
vault::withdraw(vault, shares, value, 0, ctx)
```

Also update any existing vault tests that call `deposit`/`withdraw`/`current_nav_with` to the new arity (add `0`).

- [ ] **Step 6: Run the full suite.**

Run: `cd move/triloop && sui move test`
Expected: PASS — all prior tests (57) + the 2 new ones green.

- [ ] **Step 7: Commit.**

```bash
git add move/triloop/sources/vault.move move/triloop/sources/ironbank.move move/triloop/tests/
git commit -m "feat(triloop): thread Predict floor through vault NAV + sleeve take/return (Plan 2b Task 1)"
```

---

### Task 2: Predict interface stub in `margin_iface`

**Files:**
- Create: `move/margin_iface/sources/expiry_market.move`
- Create: `move/margin_iface/sources/predict_manager.move`
- Create: `move/margin_iface/sources/market_oracle.move` (only if §0b shows the floor reader lives here)
- Modify: `move/margin_iface/Move.toml` (add the predict package address if it is a separate published-at address from `deepbook_margin`)

**Interfaces:**
- Consumes: the §0b-pinned signatures + module/package addresses.
- Produces: stub modules (`<pkg>::expiry_market`, `<pkg>::predict_manager`, …) with types + the exact fns the adapter calls, `abort 0` bodies — so `predict_adapter.move` compiles against them in the unit-test build.

This task is validated by `sui move build`, NOT unit tests (the stub bodies never run). **Reconcile every signature against the §0b section in `move-notes.md`; if it differs from the code below, the §0b output wins.**

- [ ] **Step 1: Write the `expiry_market` stub** (signatures per §0b; the block below uses the `2026-06-01-verified-protocol-api.md` baseline — adjust to §0b):

```move
/// Interface stub — predict package. Types + only the fns the predict adapter calls,
/// signatures matching the deployed package verbatim (see move-notes "Plan 2b §0b").
/// Bodies `abort 0` never execute — the real package runs at runtime. Build-gated only.
module <predict_pkg>::expiry_market;

use sui::clock::Clock;
use <predict_pkg>::predict_manager::PredictManager;
// + ProtocolConfig / MarketOracle / PythSource handles per §0b

public struct ExpiryMarket has key { id: UID }

/// OPEN a range position. Real return: order_id (u256). Pulls DUSDC from the manager.
public fun mint(
    _market: &mut ExpiryMarket,
    _manager: &mut PredictManager,
    /* _config, _market_oracle, _pyth per §0b */
    _lower_strike: u64, _higher_strike: u64, _quantity: u64, _leverage: u64,
    _clock: &Clock, _ctx: &mut TxContext,
): u256 { abort 0 }

/// CLOSE/settle. Settled branch is permissionless. Real return: (u256, Option<u256>).
public fun redeem(
    _market: &mut ExpiryMarket,
    _manager: &mut PredictManager,
    /* _config, _market_oracle, _pyth per §0b */
    _order_id: u256, _close_quantity: u64, _clock: &Clock, _ctx: &mut TxContext,
): (u256, Option<u256>) { abort 0 }

/// Worst-case redeemable value reader for an order (EXACT name/sig per §0b Step 3).
/// If the deployed package has no such reader, omit this and compute the floor in the
/// adapter from strikes + MarketOracle (still declare the oracle read fn here).
public fun position_floor_value(
    _market: &ExpiryMarket, _order_id: u256, _clock: &Clock,
): u64 { abort 0 }
```

- [ ] **Step 2: Write the `predict_manager` stub.**

```move
module <predict_pkg>::predict_manager;

/// Real abilities per §0b. PredictManager is `key`-only (NO store) — vault pins its ID,
/// never stores the object (spec A-2). DepositCap is the funds path; delegation caps
/// (if §0b confirms key+store) are what the trustless vault holds.
public struct PredictManager has key { id: UID }
// + cap types per §0b custody verdict (e.g. PredictTradeCap has key, store)
```

- [ ] **Step 3: Add the predict address to `Move.toml`** if the predict package is published at a different address than `deepbook_margin` (per §0b). Mirror the existing `deepbook_margin` `[addresses]` / published-at entry.

- [ ] **Step 4: Build to verify the stub compiles.**

Run: `cd move/margin_iface && sui move build`
Expected: PASS (warnings about unused params are fine).

- [ ] **Step 5: Commit.**

```bash
git add move/margin_iface/
git commit -m "feat(triloop): predict interface stub in margin_iface — abort-0 ABI for unit-test build (Plan 2b Task 2)"
```

---

### Task 3: `triloop::predict_adapter` (sole import site) + error codes

**Files:**
- Modify: `move/triloop/sources/errors.move`
- Create: `move/triloop/sources/predict_adapter.move`

**Interfaces:**
- Consumes: the stub from Task 2; `vault::uid`/`uid_mut`.
- Produces (all `public(package)`):
  - `install<S>(vault_uid, market, manager, [caps per §0b], …)` — one-time; `ECapAlreadyInstalled`; pins market + manager IDs.
  - `open<S>(vault_uid, coin: Coin<S>, market, manager, lower, higher, qty, leverage, …, clock, ctx)` — `mint`; aborts `EPredictPositionExists` if a position is open; writes `order_id` to `PositionKey`.
  - `settle<S>(vault_uid, market, manager, …, clock, ctx): Coin<S>` — reads `PositionKey`, `redeem` settled branch, removes `PositionKey`.
  - `position_floor_value<S>(vault_uid, market, oracle/[pyth], clock): u64` — 0 when no `PositionKey`; `EOracleStale` on stale read; `EWrongMarket` if market mismatches the pinned ID.
  - `has_position(vault_uid): bool`.

This layer is NOT Move-unit-testable (calls `abort 0` stubs) — validated by `sui move build` + the Task 5 e2e, exactly like `ironbank_adapter`.

- [ ] **Step 1: Add error codes** to `errors.move` (next free after 19):

```move
const EWrongMarket: u64 = 20;
const ENoPredictPosition: u64 = 21;
const EPredictPositionExists: u64 = 22;

public fun wrong_market(): u64 { EWrongMarket }
public fun no_predict_position(): u64 { ENoPredictPosition }
public fun predict_position_exists(): u64 { EPredictPositionExists }
```

(`EOracleStale = 4` already exists → use `errors::oracle_stale()`.)

- [ ] **Step 2: Write `predict_adapter.move`** mirroring `ironbank_adapter.move`. Key shape (reconcile fn args against §0b):

```move
/// SOLE import site for the external predict package (Plan 2b). Stores delegation caps
/// (trustless branch) + the open position's order_id in dynamic fields on the vault UID
/// so external types never reach vault.move. NOT Move-unit-testable — build + e2e only.
module triloop::predict_adapter;

use sui::clock::Clock;
use sui::coin::Coin;
use sui::dynamic_field as df;
use triloop::errors;
use <predict_pkg>::expiry_market::{Self as expiry_market, ExpiryMarket};
use <predict_pkg>::predict_manager::PredictManager;

public struct MarketKey() has copy, drop, store;     // pinned (market_id, manager_id)
public struct PositionKey() has copy, drop, store;    // open order_id: u256
// CapKey only if §0b custody = TRUSTLESS (stores the delegation cap)

public(package) fun install<S>(
    vault_uid: &mut UID,
    market: &ExpiryMarket,
    manager: &PredictManager,
    /* caps per §0b */
) {
    assert!(!df::exists(vault_uid, MarketKey()), errors::cap_already_installed());
    df::add(vault_uid, MarketKey(), (object::id(market), object::id(manager)));
    // df::add(vault_uid, CapKey(), cap)  // trustless branch only
}

fun assert_market(vault_uid: &UID, market: &ExpiryMarket) {
    assert!(df::exists(vault_uid, MarketKey()), errors::no_predict_position());
    let (pinned_market, _): (ID, ID) = *df::borrow(vault_uid, MarketKey());
    assert!(object::id(market) == pinned_market, errors::wrong_market());
}

public(package) fun has_position(vault_uid: &UID): bool {
    df::exists(vault_uid, PositionKey())
}

public(package) fun open<S>(
    vault_uid: &mut UID,
    market: &mut ExpiryMarket,
    manager: &mut PredictManager,
    coin: Coin<S>,
    lower: u64, higher: u64, qty: u64, leverage: u64,
    clock: &Clock, ctx: &mut TxContext,
) {
    assert_market(vault_uid, market);
    assert!(!df::exists(vault_uid, PositionKey()), errors::predict_position_exists());
    // fund the manager from `coin` then mint, per §0b funding path
    let order_id = expiry_market::mint(market, manager, lower, higher, qty, leverage, clock, ctx);
    df::add(vault_uid, PositionKey(), order_id);
}

public(package) fun settle<S>(
    vault_uid: &mut UID,
    market: &mut ExpiryMarket,
    manager: &mut PredictManager,
    clock: &Clock, ctx: &mut TxContext,
): Coin<S> {
    assert_market(vault_uid, market);
    assert!(df::exists(vault_uid, PositionKey()), errors::no_predict_position());
    let order_id: u256 = df::remove(vault_uid, PositionKey());
    let (_, _) = expiry_market::redeem(market, manager, order_id, /*close_qty all*/ 0, clock, ctx);
    // collect payout Coin<S> from the manager per §0b withdraw path
    abort 0  // replaced by the real payout-collection per §0b
}

public(package) fun position_floor_value<S>(
    vault_uid: &UID,
    market: &ExpiryMarket,
    clock: &Clock,
): u64 {
    if (!df::exists(vault_uid, PositionKey())) return 0;
    assert_market(vault_uid, market);
    let order_id: u256 = *df::borrow(vault_uid, PositionKey());
    // EOracleStale freshness assert per §0b, then read worst-case value
    expiry_market::position_floor_value(market, order_id, clock)
}
```

(The `settle` payout-collection and the floor freshness/Pyth args are §0b-dependent — finalize them against the pinned ABI; the `abort 0` placeholder above MUST be replaced with the real payout path before Task 5.)

- [ ] **Step 3: Build.**

Run: `cd move/triloop && sui move build`
Expected: PASS.

- [ ] **Step 4: Run the unit suite** (proves the adapter didn't break the pure core; adapter itself untested here).

Run: `cd move/triloop && sui move test`
Expected: PASS (same count as Task 1).

- [ ] **Step 5: Commit.**

```bash
git add move/triloop/sources/errors.move move/triloop/sources/predict_adapter.move
git commit -m "feat(triloop): predict_adapter sole-import-site + error codes 20-22 (Plan 2b Task 3)"
```

---

### Task 4: `triloop::predict` business layer

**Files:**
- Create: `move/triloop/sources/predict.move`

**Interfaces:**
- Consumes: `predict_adapter` (Task 3); `vault::{deposit, withdraw, take_sleeve, return_sleeve, assert_rebalanceable, uid, uid_mut, epoch, AdminCap, StrategistCap}`.
- Produces:
  - `public fun install_predict_caps<Q,S>(_: &AdminCap, vault, market, manager, …)`
  - `public fun deposit<Q,S>(vault, payment: Coin<Q>, market, clock, ctx): Coin<SHARE>`
  - `public fun withdraw<Q,S>(vault, shares: Coin<SHARE>, market, clock, ctx): Coin<Q>`
  - `public fun open_position<Q,S>(_: &StrategistCap, vault, market, manager, amount, lower, higher, qty, leverage, clock, ctx)`
  - `public fun settle_position<Q,S>(_: &StrategistCap, vault, market, manager, clock, ctx)`
  - events `PredictOpened` / `PredictSettled`.

Mirror `ironbank.move`. Build-gated + e2e, not unit-tested.

- [ ] **Step 1: Write `predict.move`** (reconcile args against §0b):

```move
/// Public Predict business layer (Plan 2b). deposit/withdraw read the EXACT worst-case
/// floor of the open position (0 when none) and forward it to dep-free vault pricing.
/// open/settle = StrategistCap Idle rebalance over the DUSDC sleeve. Build + e2e only.
module triloop::predict;

use sui::clock::Clock;
use sui::coin::{Self, Coin};
use sui::event;
use triloop::predict_adapter as adapter;
use triloop::share::SHARE;
use triloop::vault::{Self, Vault, AdminCap, StrategistCap};
use <predict_pkg>::expiry_market::ExpiryMarket;
use <predict_pkg>::predict_manager::PredictManager;

public struct PredictOpened has copy, drop {
    vault_id: ID, amount: u64, floor_after: u64, epoch: u64,
}
public struct PredictSettled has copy, drop {
    vault_id: ID, payout: u64, floor_after: u64, epoch: u64,
}

public fun install_predict_caps<Q, S>(
    _: &AdminCap, vault: &mut Vault<Q, S>,
    market: &ExpiryMarket, manager: &PredictManager,
) {
    adapter::install(vault::uid_mut(vault), market, manager);
}

public fun deposit<Q, S>(
    vault: &mut Vault<Q, S>, payment: Coin<Q>,
    market: &ExpiryMarket, clock: &Clock, ctx: &mut TxContext,
): Coin<SHARE> {
    let floor = read_floor(vault, market, clock);
    vault::deposit(vault, payment, 0, floor, ctx)   // ironbank_value 0 here
}

public fun withdraw<Q, S>(
    vault: &mut Vault<Q, S>, shares: Coin<SHARE>,
    market: &ExpiryMarket, clock: &Clock, ctx: &mut TxContext,
): Coin<Q> {
    let floor = read_floor(vault, market, clock);
    vault::withdraw(vault, shares, 0, floor, ctx)
}

fun read_floor<Q, S>(vault: &Vault<Q, S>, market: &ExpiryMarket, clock: &Clock): u64 {
    if (adapter::has_position(vault::uid(vault))) {
        adapter::position_floor_value<S>(vault::uid(vault), market, clock)
    } else { 0 }
}

public fun open_position<Q, S>(
    _: &StrategistCap, vault: &mut Vault<Q, S>,
    market: &mut ExpiryMarket, manager: &mut PredictManager,
    amount: u64, lower: u64, higher: u64, qty: u64, leverage: u64,
    clock: &Clock, ctx: &mut TxContext,
) {
    vault::assert_rebalanceable(vault);
    let vault_id = object::id(vault);
    let epoch = vault::epoch(vault);
    let funds = vault::take_sleeve(vault, amount);
    let c = coin::from_balance(funds, ctx);
    adapter::open<S>(vault::uid_mut(vault), market, manager, c, lower, higher, qty, leverage, clock, ctx);
    let floor_after = adapter::position_floor_value<S>(vault::uid(vault), market, clock);
    event::emit(PredictOpened { vault_id, amount, floor_after, epoch });
}

public fun settle_position<Q, S>(
    _: &StrategistCap, vault: &mut Vault<Q, S>,
    market: &mut ExpiryMarket, manager: &mut PredictManager,
    clock: &Clock, ctx: &mut TxContext,
) {
    vault::assert_rebalanceable(vault);
    let vault_id = object::id(vault);
    let epoch = vault::epoch(vault);
    let c = adapter::settle<S>(vault::uid_mut(vault), market, manager, clock, ctx);
    let payout = coin::value(&c);
    vault::return_sleeve(vault, coin::into_balance(c));
    let floor_after = adapter::position_floor_value<S>(vault::uid(vault), market, clock);
    event::emit(PredictSettled { vault_id, payout, floor_after, epoch });
}
```

- [ ] **Step 2: Build.**

Run: `cd move/triloop && sui move build`
Expected: PASS.

- [ ] **Step 3: Run the unit suite.**

Run: `cd move/triloop && sui move test`
Expected: PASS (same count as Task 3).

- [ ] **Step 4: Commit.**

```bash
git add move/triloop/sources/predict.move
git commit -m "feat(triloop): predict business layer — install/deposit/withdraw + StrategistCap open/settle (Plan 2b Task 4)"
```

---

### Task 5: testnet e2e round-trip

**Files:**
- Create: `scripts/e2e/predict-roundtrip.sh`

**Interfaces:**
- Consumes: the deployed triloop package (publish with the real predict git dep swapped in + `--skip-dependency-verification`), the §0b-pinned predict IDs.
- Produces: a green round-trip proving stub-ABI ↔ deployed-package linkage for the Predict leg.

Mirror `scripts/e2e/ironbank-roundtrip.sh`. Use gRPC/GraphQL endpoints where the existing script uses JSON-RPC if practical (P126).

- [ ] **Step 1: Write the script** with these asserted steps:
  1. Publish triloop with the real predict dep (Move.toml swap, `--skip-dependency-verification`); capture pkg + Vault IDs.
  2. `seed_sleeve` DUSDC into the vault.
  3. `install_predict_caps` (assert 2nd call aborts `ECapAlreadyInstalled` = 16).
  4. `open_position` a range; assert `PredictOpened` fired and NAV (`current_nav` / a read PTB) reflects the floor (> idle-only).
  5. assert a 2nd `open_position` aborts `EPredictPositionExists` (= 22).
  6. After settlement window, `settle_position`; assert `PredictSettled` fired, payout returned to sleeve, NAV catches up.
  7. assert `settle_position` with no position aborts `ENoPredictPosition` (= 21).

- [ ] **Step 2: Run it on testnet.**

Run: `bash scripts/e2e/predict-roundtrip.sh`
Expected: all steps GREEN; real predict events observed.

- [ ] **Step 3: Commit.**

```bash
git add scripts/e2e/predict-roundtrip.sh
git commit -m "test(triloop): testnet e2e predict round-trip — stub-ABI ↔ real predict linkage (Plan 2b Task 5)"
```

---

### Task 6: Move review chain + notes

**Files:**
- Modify: `move-notes.md`, `tasks/progress.md`

**Interfaces:**
- Consumes: the whole Plan 2b branch.
- Produces: review verdict + updated notes.

- [ ] **Step 1: Run the Move review chain** (per project routing — NO generic reviewer on Move): `move-code-quality` → `sui-security-guard` → `sui-red-team`. Focus the red-team on: the **floor-formula correctness** (incorrect worst-case derivation re-opens dilution/drain), oracle freshness (`EOracleStale`) bypass, `PositionKey`/`MarketKey` forgery (wrong market/manager), and the custody model (cap-proof exfiltration if trustless).

- [ ] **Step 2: Fix any Critical/Important findings**, re-run the chain until clean.

- [ ] **Step 3: Update `move-notes.md`** with a "Plan 2b" section (shipped modules, custody verdict, stub decision, carry-forwards) and `tasks/progress.md` (mark Plan 2b done; remaining carry-forwards → 2c).

- [ ] **Step 4: Commit.**

```bash
git add move-notes.md tasks/progress.md
git commit -m "docs(triloop): Plan 2b move-notes + review verdict — Predict leg complete (Plan 2b Task 6)"
```

---

## Self-Review

**Spec coverage:** §1 slice boundary → Tasks 1,3,4 (Idle rebalance, sleeve, no LoopPosition). §2 §0b gate → Task 0. §3 oracle floor + CF-4 staleness → Task 1 (NAV thread) + Task 3 (`position_floor_value` + `EOracleStale`). §4.1 adapter (order_id persist A-1, market-id pin A-2, public-not-entry A-3) → Task 3. §4.2 business layer (install AdminCap A-4) → Task 4. §4.3 vault glue → Task 1. §4.4 nav → already present (noted in Task 1). §4.5 stub → Task 2. §5 tests (deposit-direction Rule-9 keystone) → Task 1; e2e → Task 5. §6 error codes → Task 3. §7 risks (floor red-team) → Task 6. All covered.

**Placeholder scan:** External-ABI fn args carry explicit "reconcile against §0b" notes rather than invented signatures — this is honest dependency on Task 0's gate (the 2a plan executed the same way), NOT a vague placeholder. The one `abort 0` in Task 3 `settle` is flagged as MUST-replace before Task 5. Pure-core code (Task 1 vault/nav) is complete and runnable.

**Type consistency:** `current_nav_with(vault, ironbank_value, predict_floor)` 3-arg used consistently across Tasks 1/4 and the iron_bank caller fix. `deposit`/`withdraw` 4-value-arg (`..., ironbank_value, predict_floor, ...`) consistent between Task 1 (vault) and Task 4 (predict layer passes `0` ironbank). `position_floor_value<S>` signature consistent Task 3 ↔ Task 4. `PositionKey`/`MarketKey` df keys consistent within Task 3.
