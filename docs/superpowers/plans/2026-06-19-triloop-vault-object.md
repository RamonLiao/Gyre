# TriLoop Vault Shared Object (Plan 1b) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Build the `triloop::vault` shared object that wires Plan 1's pure NAV/share math to real `Balance`/`Coin` flows — permissionless deposit/withdraw priced at conservative live NAV, dead-share bootstrap, kill switch, and version gate — all unit-testable via `sui::test_scenario` with **no external DeepBook deps**.

**Architecture:** `Vault<phantom Quote, phantom Sleeve>` is generic over the two stablecoin balances so it stays dependency-free and `test_scenario`-testable with `coin::mint_for_testing` mock coins (per 2026-06-19 scoping decision). LP shares are a concrete `triloop::share::SHARE` coin held via `TreasuryCap`. Protocol-derived NAV inputs (iron_bank value, payoff_floor, margin debt) and the trustless caps (`SupplierCap`, Predict caps, manager IDs) are **deferred to Plan 2** — their struct slots (`sleeve`, `keeper_reserve`, `insurance_fund`) are present and layout-reserved but NAV-excluded in 1b. Deposit/withdraw therefore price off **idle Quote only** (`live_nav(idle, 0, 0, 0, 0)`), which is conservative and 1:1 Quote-backed.

**Tech Stack:** Sui Move 2024.beta, `sui move test`, `sui::test_scenario`, `sui::coin::{mint_for_testing, burn_for_testing}`. Consumes Plan 1 modules: `triloop::{errors, ltv, fees, nav}`.

## Global Constraints

- Package: `move/triloop/`, `edition = "2024.beta"`, address `triloop = "0x0"`.
- Sui framework deps are **implicit** (no explicit `Sui` dep in `Move.toml`; required for Sui 1.45+). Verified on sui 1.73.1.
- `#[expected_failure]` uses the **numeric-literal** `abort_code = <N>` form (NOT qualified path) + a comment naming the const — the qualified form also asserts the abort's origin module, which mismatches because `assert!`s inline into `vault`/`nav`/etc. (See `tasks/lessons.md` 2026-06-18.)
- Error codes are the single source of truth in `triloop::errors`; reuse its getters, never inline new literals.
- All share/NAV conversions round **down**; first deposit locks `nav::dead_shares()` (= 1000) shares permanently. These are the anti-4626-inflation invariants — do not weaken.
- **Scope boundary (carry-forward to Plan 2, do not implement here):** protocol cap fields, position-derived NAV (iron_bank/payoff_floor/margin_debt), fee accrual wiring, `record_and_check` invariant, epoch advancement, timelock `PendingParams`.
- Invariant that MUST hold after every entry fn: `vault.total_shares == coin::total_supply(share_treasury)` (LP coins + locked dead shares).

---

### Task 1: `triloop::share` — LP share coin (SHARE)

**Files:**
- Create: `move/triloop/sources/share.move`
- Test: covered indirectly by Task 2+ (`test_scenario`); add a direct mint/burn test here.

**Interfaces:**
- Consumes: nothing (leaf module, `sui::coin` only).
- Produces:
  - `public struct SHARE has drop {}` — one-time witness / LP share coin type.
  - `#[test_only] public fun new_treasury_for_testing(ctx: &mut TxContext): TreasuryCap<SHARE>`
  - Production: `fun init(witness: SHARE, ctx)` creates the currency, freezes metadata, transfers `TreasuryCap<SHARE>` to the deployer (who passes it into `vault::create`).

- [ ] **Step 1: Write the failing test**

In a new test module `move/triloop/tests/share_tests.move`:
```move
#[test_only]
module triloop::share_tests;

use sui::coin;
use sui::test_scenario as ts;
use triloop::share::{Self, SHARE};

#[test]
fun mint_then_burn_roundtrips_supply() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    let mut cap = share::new_treasury_for_testing(sc.ctx());
    let c = cap.mint(500, sc.ctx());
    assert!(coin::value(&c) == 500, 0);
    assert!(coin::total_supply(&cap) == 500, 1);
    cap.burn(c);
    assert!(coin::total_supply(&cap) == 0, 2);
    sui::test_utils::destroy(cap);
    sc.end();
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `sui move test --path move/triloop share_tests`
Expected: FAIL — module `triloop::share` / `SHARE` not found.

- [ ] **Step 3: Write minimal implementation**

`move/triloop/sources/share.move`:
```move
/// LP share token for the TriLoop vault. One concrete coin type for the MVP
/// (single vault deployment); the Vault holds its `TreasuryCap` and mints/burns
/// shares on deposit/withdraw.
module triloop::share;

use sui::coin;

/// One-time witness + LP share coin type.
public struct SHARE has drop {}

fun init(witness: SHARE, ctx: &mut TxContext) {
    let (treasury, metadata) = coin::create_currency(
        witness,
        6,                       // decimals — match 6-dec USD denomination
        b"vTRILOOP",
        b"TriLoop Vault Share",
        b"LP share of the DeepBook BTC Vault",
        option::none(),
        ctx,
    );
    transfer::public_freeze_object(metadata);
    transfer::public_transfer(treasury, ctx.sender());
}

#[test_only]
public fun new_treasury_for_testing(ctx: &mut TxContext): coin::TreasuryCap<SHARE> {
    coin::create_treasury_cap_for_testing<SHARE>(ctx)
}
```

- [ ] **Step 4: Run test to verify it passes**

Run: `sui move test --path move/triloop share_tests`
Expected: PASS (1 test).
> If `coin::create_treasury_cap_for_testing` is absent on sui 1.73.1, fall back to driving the real `init` via `ts::next_tx` + `share::init` is not callable directly — instead use `coin::create_currency` inside the test helper with a freshly-constructed `SHARE {}` witness (witness is `drop`, constructible in-package). Verify the exact symbol with `sui move build` before committing.

- [ ] **Step 5: Commit**

```bash
git add move/triloop/sources/share.move move/triloop/tests/share_tests.move
git commit -m "feat(triloop): SHARE LP coin + treasury (Plan 1b Task 1)"
```

---

### Task 2: `triloop::vault` — struct, state, caps, `create`, getters

**Files:**
- Create: `move/triloop/sources/vault.move`
- Test: `move/triloop/tests/vault_tests.move`

**Interfaces:**
- Consumes: `triloop::share::SHARE`, `TreasuryCap<SHARE>`; `triloop::{errors, nav}`.
- Produces:
  - `public struct Vault<phantom Quote, phantom Sleeve> has key { ... }`
  - `public enum VaultState has copy, drop, store { Idle, InLoop, Settling, Killed }`
  - `public struct AdminCap has key, store { id: UID }`
  - `public struct StrategistCap has key, store { id: UID }`
  - `const VERSION: u64 = 1;`
  - `public fun create<Quote, Sleeve>(treasury: TreasuryCap<SHARE>, ctx: &mut TxContext)` — shares the Vault, transfers `AdminCap` + `StrategistCap` to sender.
  - getters: `total_shares`, `idle_value`, `sleeve_value`, `version`, `current_nav`, `is_killed`.
  - `#[test_only] public fun set_version_for_testing<Q,S>(v: &mut Vault<Q,S>, ver: u64)`

- [ ] **Step 1: Write the failing test**

`move/triloop/tests/vault_tests.move`:
```move
#[test_only]
module triloop::vault_tests;

use sui::test_scenario as ts;
use triloop::share;
use triloop::vault::{Self, Vault, AdminCap, StrategistCap};

// Mock stablecoin types — no external deps; Coin<USDC>/Coin<DUSDC> via mint_for_testing.
public struct USDC has drop {}
public struct DUSDC has drop {}

#[test]
fun create_shares_vault_and_issues_caps() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    let cap = share::new_treasury_for_testing(sc.ctx());
    vault::create<USDC, DUSDC>(cap, sc.ctx());

    sc.next_tx(admin);
    let v = sc.take_shared<Vault<USDC, DUSDC>>();
    assert!(vault::total_shares(&v) == 0, 0);
    assert!(vault::idle_value(&v) == 0, 1);
    assert!(vault::version(&v) == 1, 2);
    assert!(!vault::is_killed(&v), 3);
    ts::return_shared(v);

    // caps landed with the deployer
    assert!(sc.has_most_recent_for_sender<AdminCap>(), 4);
    assert!(sc.has_most_recent_for_sender<StrategistCap>(), 5);
    sc.end();
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `sui move test --path move/triloop vault_tests::create_shares_vault`
Expected: FAIL — module `triloop::vault` not found.

- [ ] **Step 3: Write minimal implementation**

`move/triloop/sources/vault.move`:
```move
/// TriLoop Vault shared object (Plan 1b core: deposit/withdraw, dead-share
/// bootstrap, kill switch, version gate). Generic over the Quote (deposit/NAV)
/// and Sleeve (Predict DUSDC, layout-reserved) stablecoins so it stays
/// dependency-free. Protocol caps + position-derived NAV land in Plan 2.
module triloop::vault;

use sui::balance::{Self, Balance};
use sui::coin::{Self, Coin, TreasuryCap};
use triloop::errors;
use triloop::nav;
use triloop::share::SHARE;

const VERSION: u64 = 1;

public enum VaultState has copy, drop, store { Idle, InLoop, Settling, Killed }

public struct AdminCap has key, store { id: UID }
public struct StrategistCap has key, store { id: UID }

public struct Vault<phantom Quote, phantom Sleeve> has key {
    id: UID,
    version: u64,
    idle: Balance<Quote>,            // deposit/withdraw float (+ iron_bank buffer, Plan 2)
    sleeve: Balance<Sleeve>,         // Predict sleeve — layout-reserved, NAV-excluded in 1b
    keeper_reserve: Balance<Quote>,  // mgmt-fee-funded — layout-reserved, excluded from NAV
    insurance_fund: Balance<Quote>,  // perf-fee-funded — layout-reserved, excluded from NAV
    share_treasury: TreasuryCap<SHARE>,
    total_shares: u64,
    nav_checkpoint: u128,
    epoch: u64,
    last_fee_ts_ms: u64,
    state: VaultState,
}

public fun create<Quote, Sleeve>(treasury: TreasuryCap<SHARE>, ctx: &mut TxContext) {
    let vault = Vault<Quote, Sleeve> {
        id: object::new(ctx),
        version: VERSION,
        idle: balance::zero(),
        sleeve: balance::zero(),
        keeper_reserve: balance::zero(),
        insurance_fund: balance::zero(),
        share_treasury: treasury,
        total_shares: 0,
        nav_checkpoint: 0,
        epoch: 0,
        last_fee_ts_ms: 0,
        state: VaultState::Idle,
    };
    transfer::share_object(vault);
    transfer::public_transfer(AdminCap { id: object::new(ctx) }, ctx.sender());
    transfer::public_transfer(StrategistCap { id: object::new(ctx) }, ctx.sender());
}

/// Conservative live NAV. 1b: idle Quote only — protocol legs (iron_bank value,
/// payoff_floor, sleeve, margin debt) are 0 until Plan 2 wires them.
public fun current_nav<Quote, Sleeve>(vault: &Vault<Quote, Sleeve>): u128 {
    nav::live_nav(balance::value(&vault.idle), 0, 0, 0, 0)
}

public fun total_shares<Q, S>(v: &Vault<Q, S>): u64 { v.total_shares }
public fun idle_value<Q, S>(v: &Vault<Q, S>): u64 { balance::value(&v.idle) }
public fun sleeve_value<Q, S>(v: &Vault<Q, S>): u64 { balance::value(&v.sleeve) }
public fun version<Q, S>(v: &Vault<Q, S>): u64 { v.version }
public fun is_killed<Q, S>(v: &Vault<Q, S>): bool { v.state == VaultState::Killed }

#[test_only]
public fun set_version_for_testing<Q, S>(v: &mut Vault<Q, S>, ver: u64) { v.version = ver; }
```

- [ ] **Step 4: Run test to verify it passes**

Run: `sui move test --path move/triloop vault_tests::create_shares_vault`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add move/triloop/sources/vault.move move/triloop/tests/vault_tests.move
git commit -m "feat(triloop): Vault struct + create + getters (Plan 1b Task 2)"
```

---

### Task 3: `vault::deposit` — dead-share bootstrap + NAV-priced minting

**Files:**
- Modify: `move/triloop/sources/vault.move` (add `deposit`)
- Test: `move/triloop/tests/vault_tests.move` (add cases)

**Interfaces:**
- Consumes: `current_nav`, `nav::shares_for_deposit`, `nav::dead_shares`, `errors`.
- Produces: `public fun deposit<Quote, Sleeve>(vault: &mut Vault<Quote, Sleeve>, payment: Coin<Quote>, ctx: &mut TxContext): Coin<SHARE>`

Behaviour:
- Assert `version == VERSION` (EWrongVersion=15) and not Killed (EKillSwitch=8).
- First deposit: LP shares = `amount - DEAD_SHARES` (via `nav::shares_for_deposit(amount, 0, nav)`, which aborts EZeroShares=5 if `amount <= DEAD_SHARES`); mint `DEAD_SHARES` shares and lock them at `@0x0`; set `total_shares = amount`.
- Subsequent: LP shares = `shares_for_deposit(amount, total_shares, nav)` (priced off pre-deposit NAV, round-down); `total_shares += lp_shares`.
- Join payment into `idle`; refresh `nav_checkpoint`; return minted LP `Coin<SHARE>`.

- [ ] **Step 1: Write the failing tests**

Append to `vault_tests.move`:
```move
use sui::coin;
use triloop::vault::Vault as V; // alias not required; shown for clarity

#[test]
fun first_deposit_locks_dead_shares() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), sc.ctx());
    sc.next_tx(admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();

    let pay = coin::mint_for_testing<USDC>(10_000, sc.ctx());
    let shares = vault::deposit(&mut v, pay, sc.ctx());
    // LP gets amount - 1000 dead shares; total_shares = amount.
    assert!(coin::value(&shares) == 9_000, 0);
    assert!(vault::total_shares(&v) == 10_000, 1);
    assert!(vault::idle_value(&v) == 10_000, 2);

    coin::burn_for_testing(shares);
    ts::return_shared(v);
    sc.end();
}

#[test]
fun second_deposit_priced_off_nav_round_down() {
    let admin = @0xA; let lp = @0xB;
    let mut sc = ts::begin(admin);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), sc.ctx());
    sc.next_tx(admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();

    let d1 = vault::deposit(&mut v, coin::mint_for_testing<USDC>(10_000, sc.ctx()), sc.ctx());
    // NAV now = idle 10_000, total_shares 10_000 → 1:1. Deposit 3_333:
    let d2 = vault::deposit(&mut v, coin::mint_for_testing<USDC>(3_333, sc.ctx()), sc.ctx());
    assert!(coin::value(&d2) == 3_333, 0); // 3333 * 10000 / 10000
    assert!(vault::total_shares(&v) == 13_333, 1);

    coin::burn_for_testing(d1); coin::burn_for_testing(d2);
    let _ = lp;
    ts::return_shared(v);
    sc.end();
}

#[test]
#[expected_failure(abort_code = 5, location = triloop::nav)] // EZeroShares
fun first_deposit_below_dead_shares_aborts() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), sc.ctx());
    sc.next_tx(admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    let bad = coin::mint_for_testing<USDC>(1_000, sc.ctx()); // == DEAD_SHARES, not >
    let s = vault::deposit(&mut v, bad, sc.ctx());
    coin::burn_for_testing(s);
    ts::return_shared(v);
    sc.end();
}
```
> Note: the abort originates in `triloop::nav` (where the `assert!` runs), so pin `location = triloop::nav`. If the build rejects the `location` clause form, drop it and keep only `abort_code = 5` (numeric, module-agnostic) per the Global Constraints.

- [ ] **Step 2: Run tests to verify they fail**

Run: `sui move test --path move/triloop deposit`
Expected: FAIL — `vault::deposit` not defined.

- [ ] **Step 3: Write minimal implementation**

Add to `vault.move`:
```move
/// Permissionless LP deposit. Prices off pre-deposit conservative NAV; first
/// deposit locks DEAD_SHARES (anti-inflation bootstrap). Returns LP shares.
public fun deposit<Quote, Sleeve>(
    vault: &mut Vault<Quote, Sleeve>,
    payment: Coin<Quote>,
    ctx: &mut TxContext,
): Coin<SHARE> {
    assert!(vault.version == VERSION, errors::wrong_version());
    assert!(!is_killed(vault), errors::kill_switch());

    let amount = coin::value(&payment);
    let pre_nav = current_nav(vault);

    let lp_shares = if (vault.total_shares == 0) {
        let s = nav::shares_for_deposit(amount, 0, pre_nav); // amount - DEAD_SHARES
        let dead = coin::mint(&mut vault.share_treasury, nav::dead_shares(), ctx);
        transfer::public_transfer(dead, @0x0); // permanently locked
        vault.total_shares = amount;            // s + DEAD_SHARES
        s
    } else {
        let s = nav::shares_for_deposit(amount, vault.total_shares, pre_nav);
        vault.total_shares = vault.total_shares + s;
        s
    };

    balance::join(&mut vault.idle, coin::into_balance(payment));
    vault.nav_checkpoint = current_nav(vault);
    coin::mint(&mut vault.share_treasury, lp_shares, ctx)
}
```

- [ ] **Step 4: Run tests to verify they pass**

Run: `sui move test --path move/triloop deposit`
Expected: PASS (3 tests: first_deposit_locks_dead_shares, second_deposit_priced_off_nav_round_down, first_deposit_below_dead_shares_aborts).

- [ ] **Step 5: Commit**

```bash
git add move/triloop/sources/vault.move move/triloop/tests/vault_tests.move
git commit -m "feat(triloop): deposit with dead-share bootstrap + NAV pricing (Plan 1b Task 3)"
```

---

### Task 4: `vault::withdraw` — burn shares, round-down payout

**Files:**
- Modify: `move/triloop/sources/vault.move` (add `withdraw`)
- Test: `move/triloop/tests/vault_tests.move` (add cases)

**Interfaces:**
- Consumes: `current_nav`, `nav::assets_for_withdraw`, `errors`.
- Produces: `public fun withdraw<Quote, Sleeve>(vault: &mut Vault<Quote, Sleeve>, shares: Coin<SHARE>, ctx: &mut TxContext): Coin<Quote>`

Behaviour:
- Assert `version == VERSION`. **Allowed even when Killed** (LP exit must never be paused).
- Assert share amount > 0 (EZeroShares=5).
- payout = `assets_for_withdraw(s, total_shares, pre_nav)` (round-down); `total_shares -= s`; burn the `Coin<SHARE>`; split payout out of `idle`; refresh checkpoint.

- [ ] **Step 1: Write the failing tests**

Append to `vault_tests.move`:
```move
#[test]
fun withdraw_returns_proportional_quote() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), sc.ctx());
    sc.next_tx(admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();

    let shares = vault::deposit(&mut v, coin::mint_for_testing<USDC>(10_000, sc.ctx()), sc.ctx());
    // burn 9_000 LP shares: payout = 9000 * 10000 / 10000 = 9000.
    let out = vault::withdraw(&mut v, shares, sc.ctx());
    assert!(coin::value(&out) == 9_000, 0);
    assert!(vault::total_shares(&v) == 1_000, 1); // only dead shares remain
    assert!(vault::idle_value(&v) == 1_000, 2);

    coin::burn_for_testing(out);
    ts::return_shared(v);
    sc.end();
}

#[test]
fun withdraw_allowed_when_killed() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), sc.ctx());
    sc.next_tx(admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    let shares = vault::deposit(&mut v, coin::mint_for_testing<USDC>(10_000, sc.ctx()), sc.ctx());

    let cap = sc.take_from_sender<vault::AdminCap>();
    vault::kill(&cap, &mut v);
    let out = vault::withdraw(&mut v, shares, sc.ctx()); // must NOT abort
    assert!(coin::value(&out) == 9_000, 0);

    coin::burn_for_testing(out);
    sc.return_to_sender(cap);
    ts::return_shared(v);
    sc.end();
}

#[test]
#[expected_failure(abort_code = 5, location = triloop::vault)] // EZeroShares
fun withdraw_zero_shares_aborts() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), sc.ctx());
    sc.next_tx(admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    let _seed = vault::deposit(&mut v, coin::mint_for_testing<USDC>(10_000, sc.ctx()), sc.ctx());
    let empty = coin::zero<SHARE>(sc.ctx());
    let out = vault::withdraw(&mut v, empty, sc.ctx());
    coin::burn_for_testing(out);
    coin::burn_for_testing(_seed);
    ts::return_shared(v);
    sc.end();
}
```
> `kill` is added in Task 5; reorder execution so Task 5 lands before running `withdraw_allowed_when_killed`, OR write that one test in Task 5. Keep `withdraw_returns_proportional_quote` + `withdraw_zero_shares_aborts` here; move the killed-state test to Task 5's step 1. (Plan keeps it here for locality; the implementer runs the kill-dependent test after Task 5.)
> `coin::zero<SHARE>` needs `SHARE` in scope: add `use triloop::share::SHARE;` to the test module imports.

- [ ] **Step 2: Run tests to verify they fail**

Run: `sui move test --path move/triloop withdraw_returns`
Expected: FAIL — `vault::withdraw` not defined.

- [ ] **Step 3: Write minimal implementation**

Add to `vault.move`:
```move
/// Permissionless LP withdraw. Round-down payout from conservative NAV; never
/// paused (allowed even when Killed) so LPs can always exit.
public fun withdraw<Quote, Sleeve>(
    vault: &mut Vault<Quote, Sleeve>,
    shares: Coin<SHARE>,
    ctx: &mut TxContext,
): Coin<Quote> {
    assert!(vault.version == VERSION, errors::wrong_version());
    let s = coin::value(&shares);
    assert!(s > 0, errors::zero_shares());

    let pre_nav = current_nav(vault);
    let payout = nav::assets_for_withdraw(s, vault.total_shares, pre_nav);
    vault.total_shares = vault.total_shares - s;
    coin::burn(&mut vault.share_treasury, shares);

    let out = balance::split(&mut vault.idle, payout);
    vault.nav_checkpoint = current_nav(vault);
    coin::from_balance(out, ctx)
}
```

- [ ] **Step 4: Run tests to verify they pass**

Run: `sui move test --path move/triloop withdraw`
Expected: PASS (`withdraw_returns_proportional_quote`, `withdraw_zero_shares_aborts`; `withdraw_allowed_when_killed` passes after Task 5).

- [ ] **Step 5: Commit**

```bash
git add move/triloop/sources/vault.move move/triloop/tests/vault_tests.move
git commit -m "feat(triloop): withdraw with round-down payout, exit-when-killed (Plan 1b Task 4)"
```

---

### Task 5: Admin surface — kill switch, version gate, sleeve/reserve seeding

**Files:**
- Modify: `move/triloop/sources/vault.move` (add admin fns)
- Test: `move/triloop/tests/vault_tests.move` (add cases)

**Interfaces:**
- Consumes: `AdminCap`, `errors`.
- Produces:
  - `public fun kill<Q, S>(_: &AdminCap, vault: &mut Vault<Q, S>)` — sets `state = Killed`.
  - `public fun resume<Q, S>(_: &AdminCap, vault: &mut Vault<Q, S>)` — sets `state = Idle`.
  - `public fun migrate<Q, S>(_: &AdminCap, vault: &mut Vault<Q, S>)` — bumps `version` to `VERSION` (asserts strictly-less first, EWrongVersion=15).
  - `public fun seed_sleeve<Q, S>(_: &AdminCap, vault: &mut Vault<Q, S>, c: Coin<S>)` — joins admin Sleeve into the layout-reserved sleeve (Plan 2 funds the Predict sleeve here).

- [ ] **Step 1: Write the failing tests**

Append to `vault_tests.move` (and the relocated `withdraw_allowed_when_killed` from Task 4):
```move
#[test]
fun deposit_blocked_when_killed() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), sc.ctx());
    sc.next_tx(admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    let cap = sc.take_from_sender<vault::AdminCap>();
    vault::kill(&cap, &mut v);
    assert!(vault::is_killed(&v), 0);
    vault::resume(&cap, &mut v);
    assert!(!vault::is_killed(&v), 1);
    sc.return_to_sender(cap);
    ts::return_shared(v);
    sc.end();
}

#[test]
#[expected_failure(abort_code = 8, location = triloop::vault)] // EKillSwitch
fun deposit_aborts_when_killed() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), sc.ctx());
    sc.next_tx(admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    let cap = sc.take_from_sender<vault::AdminCap>();
    vault::kill(&cap, &mut v);
    let s = vault::deposit(&mut v, coin::mint_for_testing<USDC>(10_000, sc.ctx()), sc.ctx());
    coin::burn_for_testing(s);
    sc.return_to_sender(cap);
    ts::return_shared(v);
    sc.end();
}

#[test]
#[expected_failure(abort_code = 15, location = triloop::vault)] // EWrongVersion
fun deposit_aborts_on_version_mismatch() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), sc.ctx());
    sc.next_tx(admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    vault::set_version_for_testing(&mut v, 999); // simulate post-upgrade stale entry
    let s = vault::deposit(&mut v, coin::mint_for_testing<USDC>(10_000, sc.ctx()), sc.ctx());
    coin::burn_for_testing(s);
    ts::return_shared(v);
    sc.end();
}

#[test]
fun seed_sleeve_credits_reserved_balance() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), sc.ctx());
    sc.next_tx(admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    let cap = sc.take_from_sender<vault::AdminCap>();
    vault::seed_sleeve(&cap, &mut v, coin::mint_for_testing<DUSDC>(5_000, sc.ctx()));
    assert!(vault::sleeve_value(&v) == 5_000, 0);
    // sleeve is NAV-excluded in 1b: deposit pricing unaffected.
    assert!(vault::current_nav(&v) == 0, 1);
    sc.return_to_sender(cap);
    ts::return_shared(v);
    sc.end();
}
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `sui move test --path move/triloop killed`
Expected: FAIL — `vault::kill` / `resume` / `seed_sleeve` not defined.

- [ ] **Step 3: Write minimal implementation**

Add to `vault.move`:
```move
public fun kill<Q, S>(_: &AdminCap, vault: &mut Vault<Q, S>) {
    vault.state = VaultState::Killed;
}

public fun resume<Q, S>(_: &AdminCap, vault: &mut Vault<Q, S>) {
    vault.state = VaultState::Idle;
}

/// Bump a stale vault to the current module version after an upgrade.
public fun migrate<Q, S>(_: &AdminCap, vault: &mut Vault<Q, S>) {
    assert!(vault.version < VERSION, errors::wrong_version());
    vault.version = VERSION;
}

/// Admin seeds the Predict sleeve (layout-reserved; Plan 2 deploys it to Predict).
public fun seed_sleeve<Q, S>(_: &AdminCap, vault: &mut Vault<Q, S>, c: Coin<S>) {
    balance::join(&mut vault.sleeve, coin::into_balance(c));
}
```

- [ ] **Step 4: Run tests to verify they pass**

Run: `sui move test --path move/triloop`
Expected: PASS — full suite (Plan 1's 22 + Plan 1b's new vault/share tests). Confirm `withdraw_allowed_when_killed` now passes.

- [ ] **Step 5: Commit**

```bash
git add move/triloop/sources/vault.move move/triloop/tests/vault_tests.move
git commit -m "feat(triloop): admin kill switch + version gate + sleeve seeding (Plan 1b Task 5)"
```

---

### Task 6: Monkey/red-team invariant tests + build gate

**Files:**
- Modify: `move/triloop/tests/vault_tests.move` (add property + adversarial tests)

**Interfaces:** none new — exercises Tasks 2–5.

Red-team vectors covered (core money-flow contract): (1) first-deposit inflation/donation → dead shares + round-down; (2) withdraw drain → round-down payout ≤ idle; (3) share-supply ↔ `total_shares` drift; (4) deposit→withdraw round-trip never returns **more** than deposited.

- [ ] **Step 1: Write the failing tests**

Append to `vault_tests.move`:
```move
#[test]
fun roundtrip_never_profits_lp() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), sc.ctx());
    sc.next_tx(admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();

    // First LP seeds; second LP deposits then immediately withdraws.
    let seed = vault::deposit(&mut v, coin::mint_for_testing<USDC>(1_000_000, sc.ctx()), sc.ctx());
    let s2 = vault::deposit(&mut v, coin::mint_for_testing<USDC>(777_777, sc.ctx()), sc.ctx());
    let back = vault::withdraw(&mut v, s2, sc.ctx());
    // Conservative NAV + round-down: round-tripper can never extract more than they put in.
    assert!(coin::value(&back) <= 777_777, 0);

    coin::burn_for_testing(seed); coin::burn_for_testing(back);
    ts::return_shared(v);
    sc.end();
}

#[random_test]
fun prop_total_shares_tracks_supply(a: u64, b: u64) {
    // Bound inputs: avoid u128 overflow in share math, ensure > DEAD_SHARES.
    let d1 = 1_001 + (a % 1_000_000_000);
    let d2 = 1 + (b % 1_000_000_000);
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), sc.ctx());
    sc.next_tx(admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();

    let c1 = vault::deposit(&mut v, coin::mint_for_testing<USDC>(d1, sc.ctx()), sc.ctx());
    let c2 = vault::deposit(&mut v, coin::mint_for_testing<USDC>(d2, sc.ctx()), sc.ctx());
    // total_shares == LP coins held + dead shares == coin supply.
    let supply = coin::value(&c1) + coin::value(&c2) + 1_000;
    assert!(vault::total_shares(&v) == supply, 0);

    coin::burn_for_testing(c1); coin::burn_for_testing(c2);
    ts::return_shared(v);
    sc.end();
}
```
> If a second deposit can mint 0 shares for tiny `d2` (round-down to 0), `nav::shares_for_deposit` aborts EZeroShares — the `+1` floor and `d1 > d2`-typical ranges keep it >0, but if `#[random_test]` flakes, clamp `d2` to `>= d1/1_000_000 + 1`. Verify empirically; the invariant under test is supply-tracking, not mint-nonzero.

- [ ] **Step 2: Run tests to verify they fail / pass**

Run: `sui move test --path move/triloop prop_total_shares`
Expected: PASS if Tasks 2–5 correct (these assert existing behaviour). If `prop_total_shares_tracks_supply` fails, you have a real accounting drift bug — fix `deposit` before proceeding (do NOT weaken the test).

- [ ] **Step 3: Full build + test gate**

Run:
```bash
sui move build --path move/triloop
sui move test --path move/triloop
```
Expected: build clean; all tests pass (Plan 1's 22 + all Plan 1b tests).

- [ ] **Step 4: Commit**

```bash
git add move/triloop/tests/vault_tests.move
git commit -m "test(triloop): vault invariants + red-team round-trip/supply props (Plan 1b Task 6)"
```

- [ ] **Step 5: Update notes**

Append a Plan 1b section to `move-notes.md` (purpose, modules `share`+`vault`, generic-Vault decision + the §7 "not generic" deviation flagged for cleanup, NAV-excludes-sleeve/reserves carry-forward, test count, known risks). Update `tasks/progress.md`. Commit:
```bash
git add move-notes.md tasks/progress.md
git commit -m "docs(triloop): Plan 1b move-notes + progress"
```

---

## Deferred to follow-on plans (named, not placeheld)

- **Plan 1c — `triloop::positions` + `record_and_check`:** `LoopPosition` hot potato, `open_loop_begin`/`finalize_loop`, the read-only-ref invariant taking `&MarginManager<DBTC,DBUSDC>` + Predict position, provenance asserts (design §4).
- **Plan 2 — protocol/PTB integration (testnet):** add the deferred cap fields (`supplier_cap`, three Predict caps, `predict_manager_id`, `margin_manager_id`) + wire position-derived NAV (`current_nav` reads iron_bank value / payoff_floor / margin debt instead of 0s) + fee accrual (`fees::mgmt_fee`/`perf_fee` → `keeper_reserve`/`insurance_fund`) + epoch advancement. Re-pin all design §9 IDs first.

## Self-Review

**1. Spec coverage (design §6 MVP item 1 + §3 object model + §5 NAV/fairness, the 1b slice):**
- §3 `Vault` shared object + `VaultState` + caps → Task 2. (Cap fields + manager IDs explicitly deferred to Plan 2 per the 2026-06-19 scoping decision; struct slots for sleeve/reserves present = layout-reserved, no future migration.)
- §6.1 deposit/withdraw DBUSDC at conservative live NAV + vTriLoop mint/burn + dead-shares → Tasks 3, 4 (generic `Quote`/`Sleeve` stand in for DBUSDC/DUSDC).
- §5 conservative NAV + round-down both directions + dead-share bootstrap → Tasks 3, 4, 6 (`roundtrip_never_profits_lp`, `prop_total_shares_tracks_supply`).
- §6.6 kill switch + version gate → Task 5.
- Items deferred by design to Plan 1c/2 (iron_bank/Predict/margin legs, `record_and_check`, fees, timelock) → not in this plan, listed above.

**2. Placeholder scan:** No "TBD"/"add error handling"/"similar to Task N" — every code step shows full code. Two empirical-verify notes (sui-version test-fn symbols, `location` clause, random_test clamp) are flagged as verification steps, not placeholders.

**3. Type consistency:** `Vault<phantom Quote, phantom Sleeve>`, `SHARE`, `AdminCap`/`StrategistCap`, `current_nav`, `total_shares`, `deposit`/`withdraw`/`kill`/`resume`/`migrate`/`seed_sleeve` used identically across tasks. `nav::{shares_for_deposit, assets_for_withdraw, dead_shares, live_nav}` and `errors::{wrong_version, kill_switch, zero_shares}` match Plan 1's actual signatures (verified against `sources/nav.move`, `sources/errors.move`). Abort codes (5/8/15) match `errors.move` consts.
