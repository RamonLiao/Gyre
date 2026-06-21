# TriLoop Plan 2a — iron_bank Leg Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Wire the iron_bank lending leg (idle DBUSDC → `margin_pool::supply` → exact NAV) behind a thin adapter that is the sole import site for the external margin package, keeping the pure core and `vault` dependency-free and unit-testable.

**Architecture:** Three layers. (1) `triloop::ironbank_adapter` — the ONLY module that imports the external `margin_pool` package; wraps supply/withdraw/value-read and stores the `SupplierCap` in a dynamic field on the Vault's `UID` so the cap type never escapes the adapter. (2) `triloop::vault` — gains dependency-free `public(package)` glue: NAV value-injection (`current_nav_with`), idle-balance move helpers, UID access, rebalance-state assertion; its `deposit`/`withdraw` become `public(package)` and take an injected `ironbank_value: u64`. (3) `triloop::ironbank` — public business layer: LP `deposit`/`withdraw` that read the EXACT supply value from the real `&MarginPool` (0 when no cap installed), one-time `install_supplier_cap`, and StrategistCap-gated `supply_to_pool`/`withdraw_from_pool` rebalances emitting events.

**Tech Stack:** Sui Move 2024.beta, `sui move test`, testnet `margin_pool` + DeepBook deps, `@mysten/sui` TS SDK for the e2e script. Toolchain sui 1.73.1.

## Global Constraints

- **Network:** Sui testnet only.
- **Sui CLI:** 1.73.1 (matches the 49/49 baseline on `main`).
- **Move edition:** `2024.beta` (unchanged from existing `Move.toml`).
- **Margin dependency = a LOCAL INTERFACE STUB** (`move/margin_iface`, package name `deepbook_margin`), NOT the real git dep. Decided 2026-06-21 (Task 0): the real `deepbook_margin@margin-testnet` builds but its own test sources fail to compile (Pyth test-helper missing at its pinned rev), which breaks `sui move test` for the whole graph, and the Pyth override hits a package-identity catch-22. The stub declares only the `margin_pool`/`margin_registry` types + the 4 adapter-called signatures, pinned to the real testnet addresses (`deepbook_margin = 0xb8620c24…` original; `published-at = 0xd6a42f4d…` latest). Published bytecode links to the real upgraded package at runtime; `abort 0` stub bodies never run on-chain. **Because compile uses a stub, the Task 8 testnet e2e is the ONLY real integration check — treat it as mandatory, not optional.**
- **Sole import site:** `triloop::ironbank_adapter` is the ONLY module allowed to `use` the `deepbook_margin` package (the stub) or name `SupplierCap`/`MarginPool`/`MarginRegistry`. `vault.move`, `nav.move`, `ltv.move`, `fees.move`, `share.move` stay external-dependency-free. (Resolves the spec §2-vs-§3 conflict in favour of the §2 locked decision — see Design Deviations.)
- **Adapter + `ironbank` modules touch real external types → NOT Move-unit-testable.** Their only automated verification is `sui move build` clean + the TS testnet e2e script (Task 8). NEVER claim adapter/ironbank unit coverage (CLAUDE Rule 12, fail loud).
- **Adapter functions are `public`/`public(package)`, NEVER `entry`** (Protocol 124: keeps them composable with the 2c margin-loop hot-potato path).
- **Re-pin all testnet IDs before on-chain wiring** (testnet redeploys; see Task 0 / move-notes §0b).

### Verified external `margin_pool` signatures (move-notes §0b, live testnet RPC 2026-06-20)

```
supply<T>(pool: &mut MarginPool<T>, registry: &MarginRegistry, cap: &SupplierCap,
          coin: Coin<T>, referral: Option<ID>, clock: &Clock): u64
withdraw<T>(pool: &mut MarginPool<T>, registry: &MarginRegistry, cap: &SupplierCap,
            amount: Option<u64>, clock: &Clock, ctx): Coin<T>      // amount None = all
user_supply_amount<T>(pool: &MarginPool<T>, supplier_cap_id: ID, clock: &Clock): u64  // principal+accrued
mint_supplier_cap(registry: &MarginRegistry, clock: &Clock, ctx): SupplierCap         // permissionless, key+store
```
- `SupplierCap` abilities = `['Store','Key']` → storable in a dynamic field. ✅
- `&MarginRegistry` + `&Clock` are MANDATORY on supply/withdraw. `referral = option::none()`.
- No cap-ref value reader — derive id via `object::id(cap)` then call `user_supply_amount`.

### Pinned testnet IDs (re-verify in Task 0)

| Object | ID |
|---|---|
| margin pkg (call target / `published-at`) | `0xd6a42f4df4db73d68cbeb52be66698d2fe6a9464f45ad113ca52b0c6ebd918b6` |
| margin ORIGINAL pkg (type identity, upgraded) | `0xb8620c24c9ea1a4a41e79613d2b3d1d93648d1bb6f6b789a7c8f261c94110e4b` |
| MarginRegistry (shared, iv 678163281) | `0x48d7640dfae2c6e9ceeada197a7a1643984b5a24c55a0c6c023dac77e0339f75` |
| MarginPool\<DBUSDC\> (shared, iv 685174154) | `0xf08568da93834e1ee04f09902ac7b1e78d3fdf113ab4d2106c7265e95318b14d` |
| DBUSDC coin type | `0xf7152c05930480cd740d7311b5b8b45c6f488e3a53a11c3f74a6fac36a52e0d7::DBUSDC::DBUSDC` |

---

## Design Deviations from spec (`2026-06-20-triloop-ironbank-leg-design.md`)

Both deviations were chosen to honour the spec's own LOCKED §0/§2 decision ("adapter = sole import site, pure core stays dep-free & unit-testable") over the looser §3 wording. Approved by user 2026-06-21.

1. **Public LP entry lives in `triloop::ironbank`, not `vault`.** Spec §3 says "`vault::deposit`/`withdraw` gain `&MarginPool<Quote>`". That would import the external type into `vault.move`, breaking §2. Instead: `vault::deposit`/`withdraw` become `public(package)` and take an injected `ironbank_value: u64`; the public NAV-aware entry is `ironbank::deposit`/`ironbank::withdraw`, which read the exact value from the real `&MarginPool` (via the adapter) and forward it. `vault` stays dep-free.
2. **`SupplierCap` stored as a dynamic field on the Vault `UID`, not as a typed `supplier_cap: Option<SupplierCap>` field.** Spec §3 names a typed field, which would import `SupplierCap` into `vault.move`. Instead the adapter owns a `CapKey {}` dynamic field on `vault.uid_mut()`, so the `SupplierCap` type appears ONLY in the adapter. `vault` exposes `public(package) uid`/`uid_mut`. Functionally identical (one-time install, vault-custodied), but keeps the sole-import-site invariant exact.

---

## File Structure

- **Create** `move/triloop/sources/ironbank_adapter.move` — sole external import site; cap dynamic-field storage + supply/withdraw/value wrappers. Build + e2e only.
- **Create** `move/triloop/sources/ironbank.move` — public business layer: install, LP deposit/withdraw, StrategistCap rebalance, events. Build + e2e only.
- **Modify** `move/triloop/sources/vault.move` — NAV value-injection, idle-move helpers, UID access, rebalance-state assert; `deposit`/`withdraw` → `public(package)` + `ironbank_value` param.
- **Modify** `move/triloop/sources/errors.move` — add `ECapAlreadyInstalled = 16`, `ENoSupplierCap = 18`.
- **Modify** `move/triloop/Move.toml` — explicit `MarginPool`/DeepBook git deps + named addresses.
- **Modify** `move/triloop/tests/vault_tests.move` — thread `ironbank_value` (`0`) through the 17 existing `deposit`/`withdraw` call sites.
- **Create** `move/triloop/tests/vault_ironbank_tests.move` — unit tests for the new dep-free vault glue (NAV injection, idle move, rebalance gate, monkey).
- **Create** `scripts/e2e/ironbank-roundtrip.ts` — testnet TS e2e: mint cap → install → supply → exact-value deposit pricing → withdraw_from_pool → round-trip.

---

## Task 0: External dependencies + build smoke

**Files:**
- Modify: `move/triloop/Move.toml`

**Interfaces:**
- Consumes: nothing (first task).
- Produces: a buildable package with the external margin + DeepBook deps resolvable, so later tasks can `use` `margin_pool`.

- [ ] **Step 1: Re-verify the pinned IDs are still live on testnet**

Run:
```bash
sui client switch --env testnet
sui client object 0xf08568da93834e1ee04f09902ac7b1e78d3fdf113ab4d2106c7265e95318b14d --json | grep -i '"type"'
sui client object 0x48d7640dfae2c6e9ceeada197a7a1643984b5a24c55a0c6c023dac77e0339f75 --json | grep -i '"type"'
```
Expected: the MarginPool object type contains `::margin_pool::MarginPool<...::DBUSDC::DBUSDC>` and the registry resolves to `::margin_registry::MarginRegistry` (or the module name the deployed pkg uses). If an ID 404s, re-pin from `MystenLabs/deepbookv3` testnet config and update the table above + `move-notes.md` before proceeding. **This is the §0b re-pin gate — do not skip.**

- [ ] **Step 2: Determine the margin package git rev for `Move.toml`**

Run:
```bash
# Find the testnet-deployed rev of the margin package source.
git ls-remote https://github.com/MystenLabs/deepbookv3 | grep -iE 'testnet|main' | head
```
Pick the rev whose published bytecode matches pkg `0xd6a42f4d…` (prefer a tagged `testnet` branch/rev; fall back to `main` only if no testnet tag, and record the exact commit SHA). Record the chosen rev + SHA in `move-notes.md`.

- [ ] **Step 3: Add explicit deps to `Move.toml`**

```toml
[package]
name = "triloop"
edition = "2024.beta"

[dependencies]
# Explicit external deps (SUI v1.47+: DeepBook no longer implicit; margin pulls DeepBook core transitively).
# rev pinned in Step 2; subdir paths per MystenLabs/deepbookv3 layout — verify the on-disk path names during build.
DeepBookMargin = { git = "https://github.com/MystenLabs/deepbookv3.git", subdir = "packages/deepbook-margin", rev = "<REV_FROM_STEP_2>" }

[addresses]
triloop = "0x0"

[r.published-at]
# margin published-at (call target) vs original (type identity) — see move-notes §0b.
```
> If the resolver complains about a missing transitive `DeepBook`/`token` dep, add it explicitly with the same `rev`. The exact `subdir` names (`deepbook-margin` vs `margin_trading` etc.) MUST be confirmed against the repo tree at the chosen rev — adjust to whatever the published path actually is.

- [ ] **Step 4: Build to confirm the dep tree resolves clean**

Run: `cd move/triloop && sui move build`
Expected: PASS — deps fetch and the existing 7 modules still compile (no code uses the dep yet). If edition/framework conflict surfaces, resolve here (this is the §7 "external dep tree" risk gate) before any adapter code.

- [ ] **Step 5: Run the existing suite to confirm no regression**

Run: `sui move test`
Expected: `Test result: OK. Total tests: 49; passed: 49`.

- [ ] **Step 6: Commit**

```bash
git add move/triloop/Move.toml move-notes.md
git commit -m "build(triloop): add explicit margin+DeepBook deps for iron_bank leg (Plan 2a Task 0)"
```

---

## Task 1: vault NAV value-injection + `deposit`/`withdraw` threading (dep-free, unit-tested)

**Files:**
- Modify: `move/triloop/sources/vault.move`
- Modify: `move/triloop/tests/vault_tests.move` (17 call sites)
- Test: `move/triloop/tests/vault_ironbank_tests.move` (create)

**Interfaces:**
- Consumes: `nav::live_nav` (existing).
- Produces:
  - `vault::current_nav_with<Q,S>(v: &Vault<Q,S>, ironbank_value: u64): u128`
  - `vault::deposit<Q,S>(v: &mut Vault<Q,S>, payment: Coin<Q>, ironbank_value: u64, ctx): Coin<SHARE>` — now `public(package)`
  - `vault::withdraw<Q,S>(v: &mut Vault<Q,S>, shares: Coin<SHARE>, ironbank_value: u64, ctx): Coin<Q>` — now `public(package)`
  - `vault::current_nav<Q,S>(v): u128` — unchanged signature, now delegates to `current_nav_with(v, 0)`.

- [ ] **Step 1: Write the failing unit test (NAV includes injected value; deposit prices off it)**

Add to a new file `move/triloop/tests/vault_ironbank_tests.move`:
```move
#[test_only]
module triloop::vault_ironbank_tests;

use sui::coin;
use sui::test_scenario as ts;
use triloop::vault::{Self, Vault};
use triloop::share::SHARE;

public struct USDC has drop {}
public struct DUSDC has drop {}

#[test_only]
fun new_vault(sc: &mut ts::Scenario): Vault<USDC, DUSDC> {
    let treasury = coin::create_treasury_cap_for_testing<SHARE>(sc.ctx());
    vault::create<USDC, DUSDC>(treasury, sc.ctx());
    sc.next_tx(@0xA);
    ts::take_shared<Vault<USDC, DUSDC>>(sc)
}

#[test]
fun nav_with_includes_ironbank_value() {
    let mut sc = ts::begin(@0xA);
    let mut v = new_vault(&mut sc);
    // idle 0 + injected iron_bank value 5_000 => NAV 5_000
    assert!(vault::current_nav_with(&v, 5_000) == 5_000, 0);
    assert!(vault::current_nav(&v) == 0, 1); // back-compat: value=0
    ts::return_shared(v);
    sc.end();
}

#[test]
fun deposit_prices_off_ironbank_value_no_dilution() {
    let mut sc = ts::begin(@0xA);
    let mut v = new_vault(&mut sc);
    // seed: first deposit 10_000 idle, value 0 -> total_shares 10_000 (incl dead)
    let s1 = vault::deposit(&mut v, coin::mint_for_testing<USDC>(10_000, sc.ctx()), 0, sc.ctx());
    // now iron_bank holds 10_000 of value (idle moved to pool conceptually);
    // a 10_000 deposit at NAV=10_000(value)+0(idle) must mint ~ (10_000*10_000)/10_000 shares.
    let s2 = vault::deposit(&mut v, coin::mint_for_testing<USDC>(10_000, sc.ctx()), 10_000, sc.ctx());
    // second depositor must NOT get more shares than the seeder's economic stake (no dilution).
    assert!(coin::value(&s2) <= coin::value(&s1), 0);
    coin::burn_for_testing(s1);
    coin::burn_for_testing(s2);
    ts::return_shared(v);
    sc.end();
}
```

- [ ] **Step 2: Run to verify failure**

Run: `cd move/triloop && sui move test vault_ironbank`
Expected: FAIL — `current_nav_with` / new `deposit` arity not defined.

- [ ] **Step 3: Implement the value-injection in `vault.move`**

Replace `current_nav` (lines ~55-59) with:
```move
/// Conservative live NAV with an externally-read iron_bank value injected.
/// `public(package)`: only triloop::ironbank (after reading the real &MarginPool)
/// supplies a non-zero value; keeps vault dependency-free.
public(package) fun current_nav_with<Quote, Sleeve>(
    vault: &Vault<Quote, Sleeve>,
    ironbank_value: u64,
): u128 {
    nav::live_nav(balance::value(&vault.idle), ironbank_value, 0, 0, 0)
}

/// Idle-only NAV (iron_bank value 0). Used pre-install and by pure queries.
public fun current_nav<Quote, Sleeve>(vault: &Vault<Quote, Sleeve>): u128 {
    current_nav_with(vault, 0)
}
```

Change `deposit` (line 86) signature + the two `current_nav(vault)` calls inside it:
```move
public(package) fun deposit<Quote, Sleeve>(
    vault: &mut Vault<Quote, Sleeve>,
    payment: Coin<Quote>,
    ironbank_value: u64,
    ctx: &mut TxContext,
): Coin<SHARE> {
    assert!(vault.version == VERSION, errors::wrong_version());
    assert!(!is_killed(vault), errors::kill_switch());

    let amount = coin::value(&payment);
    let pre_nav = current_nav_with(vault, ironbank_value);
    // ... (unchanged share-mint branch) ...
    balance::join(&mut vault.idle, coin::into_balance(payment));
    vault.nav_checkpoint = current_nav_with(vault, ironbank_value);
    coin::mint(&mut vault.share_treasury, lp_shares, ctx)
}
```

Change `withdraw` (line 116) the same way:
```move
public(package) fun withdraw<Quote, Sleeve>(
    vault: &mut Vault<Quote, Sleeve>,
    shares: Coin<SHARE>,
    ironbank_value: u64,
    ctx: &mut TxContext,
): Coin<Quote> {
    assert!(vault.version == VERSION, errors::wrong_version());
    let s = coin::value(&shares);
    assert!(s > 0, errors::zero_shares());

    let pre_nav = current_nav_with(vault, ironbank_value);
    let payout = nav::assets_for_withdraw(s, vault.total_shares, pre_nav);
    vault.total_shares = vault.total_shares - s;
    coin::burn(&mut vault.share_treasury, shares);

    let out = balance::split(&mut vault.idle, payout);
    vault.nav_checkpoint = current_nav_with(vault, ironbank_value);
    coin::from_balance(out, ctx)
}
```
> Note: `withdraw` payout still splits from **idle** only. Plan 2a does not auto-unwind the pool on LP exit (spec §7: idle-exit unaffected; pool→idle is a StrategistCap rebalance). The NAV used for pricing includes the pool value, but a withdraw larger than idle aborts on `balance::split` — acceptable MVP, flagged in move-notes.

- [ ] **Step 4: Update the 17 existing call sites in `vault_tests.move`**

Add `, 0` as the `ironbank_value` arg to every `vault::deposit(...)` / `vault::withdraw(...)` (lines 43, 62, 64, 82, 84, 102, 104, 118, 122, 157, 172, 204, 219, 220, 221, 241, 242). Example:
```move
let shares = vault::deposit(&mut v, pay, 0, sc.ctx());
let out = vault::withdraw(&mut v, shares, 0, sc.ctx());
```

- [ ] **Step 5: Run the full suite**

Run: `cd move/triloop && sui move test`
Expected: PASS — 49 existing + 2 new = 51 tests OK.

- [ ] **Step 6: Commit**

```bash
git add move/triloop/sources/vault.move move/triloop/tests/vault_tests.move move/triloop/tests/vault_ironbank_tests.move
git commit -m "feat(triloop): inject exact iron_bank value into vault NAV/deposit/withdraw (Plan 2a Task 1)"
```

---

## Task 2: vault idle-move + rebalance-state + UID helpers (dep-free, unit-tested)

**Files:**
- Modify: `move/triloop/sources/vault.move`
- Test: `move/triloop/tests/vault_ironbank_tests.move`

**Interfaces:**
- Consumes: vault internals.
- Produces:
  - `vault::take_idle<Q,S>(v: &mut Vault<Q,S>, amount: u64): Balance<Q>`
  - `vault::return_idle<Q,S>(v: &mut Vault<Q,S>, funds: Balance<Q>)`
  - `vault::assert_rebalanceable<Q,S>(v: &Vault<Q,S>)` — asserts version + !killed + Idle (no state flip)
  - `vault::uid<Q,S>(v: &Vault<Q,S>): &UID`
  - `vault::uid_mut<Q,S>(v: &mut Vault<Q,S>): &mut UID`

- [ ] **Step 1: Write the failing tests**

Append to `vault_ironbank_tests.move`:
```move
use sui::balance;

#[test]
fun idle_move_conserves_balance() {
    let mut sc = ts::begin(@0xA);
    let mut v = new_vault(&mut sc);
    let s = vault::deposit(&mut v, coin::mint_for_testing<USDC>(10_000, sc.ctx()), 0, sc.ctx());
    coin::burn_for_testing(s);
    assert!(vault::idle_value(&v) == 10_000, 0);
    let out = vault::take_idle(&mut v, 4_000);
    assert!(balance::value(&out) == 4_000, 1);
    assert!(vault::idle_value(&v) == 6_000, 2);
    vault::return_idle(&mut v, out);
    assert!(vault::idle_value(&v) == 10_000, 3); // conserved
    ts::return_shared(v);
    sc.end();
}

#[test]
#[expected_failure(abort_code = 1)] // EWrongState — assert_rebalanceable rejects non-Idle
fun rebalance_blocked_when_in_loop() {
    let mut sc = ts::begin(@0xA);
    let mut v = new_vault(&mut sc);
    vault::start_loop(&mut v); // Idle -> InLoop (public(package), same package)
    vault::assert_rebalanceable(&v); // must abort
    abort 99
}

#[test]
#[expected_failure(abort_code = 8)] // EKillSwitch — assert_rebalanceable rejects Killed
fun rebalance_blocked_when_killed() {
    let mut sc = ts::begin(@0xA);
    let mut v = new_vault(&mut sc);
    // need an AdminCap to kill; mint via create flow:
    sc.next_tx(@0xA);
    let admin = ts::take_from_address<vault::AdminCap>(&sc, @0xA);
    vault::kill(&admin, &mut v);
    vault::assert_rebalanceable(&v); // must abort
    ts::return_to_address(@0xA, admin);
    abort 99
}
```
> If `start_loop`/`AdminCap` access from the test module is awkward, simplify the kill test to drive state via the existing public `kill` flow already covered in `vault_tests.move`; the point is that `assert_rebalanceable` aborts in non-Idle states.

- [ ] **Step 2: Run to verify failure**

Run: `cd move/triloop && sui move test vault_ironbank`
Expected: FAIL — helpers not defined.

- [ ] **Step 3: Implement the helpers in `vault.move`**

Add after `end_loop` (line ~82):
```move
/// Move `amount` out of idle for a rebalance into a protocol leg. `public(package)`:
/// only triloop::ironbank (via the adapter) moves idle funds. Aborts if amount > idle
/// (balance::split). Does NOT change state — the caller asserts rebalanceable first.
public(package) fun take_idle<Quote, Sleeve>(
    vault: &mut Vault<Quote, Sleeve>,
    amount: u64,
): Balance<Quote> {
    balance::split(&mut vault.idle, amount)
}

/// Return funds withdrawn from a protocol leg back to idle.
public(package) fun return_idle<Quote, Sleeve>(
    vault: &mut Vault<Quote, Sleeve>,
    funds: Balance<Quote>,
) {
    balance::join(&mut vault.idle, funds);
}

/// Precondition for an iron_bank rebalance: same checks as start_loop but no state flip.
public(package) fun assert_rebalanceable<Quote, Sleeve>(vault: &Vault<Quote, Sleeve>) {
    assert!(vault.version == VERSION, errors::wrong_version());
    assert!(!is_killed(vault), errors::kill_switch());
    assert!(vault.state == VaultState::Idle, errors::wrong_state());
}

/// Dynamic-field anchor for adapter-managed external caps. `public(package)`:
/// only triloop::ironbank_adapter attaches/reads the SupplierCap df, keeping that
/// external type out of vault.move.
public(package) fun uid<Quote, Sleeve>(vault: &Vault<Quote, Sleeve>): &UID { &vault.id }
public(package) fun uid_mut<Quote, Sleeve>(vault: &mut Vault<Quote, Sleeve>): &mut UID { &mut vault.id }
```
> Ordering in `assert_rebalanceable`: version → killed → state, matching `start_loop` so abort codes are deterministic for the tests.

- [ ] **Step 4: Run the suite**

Run: `cd move/triloop && sui move test`
Expected: PASS — 51 + 3 = 54 tests OK (adjust count to actual).

- [ ] **Step 5: Commit**

```bash
git add move/triloop/sources/vault.move move/triloop/tests/vault_ironbank_tests.move
git commit -m "feat(triloop): vault idle-move + rebalance-gate + UID helpers for iron_bank (Plan 2a Task 2)"
```

---

## Task 3: error codes + `triloop::ironbank_adapter` (sole import site; build-only)

**Files:**
- Modify: `move/triloop/sources/errors.move`
- Create: `move/triloop/sources/ironbank_adapter.move`

**Interfaces:**
- Consumes: external `margin_pool` (verified sigs above); `vault::uid`/`uid_mut`.
- Produces:
  - `ironbank_adapter::install_cap(vault_uid: &mut UID, registry, clock, ctx)` — mints + stores cap in df.
  - `ironbank_adapter::has_cap(vault_uid: &UID): bool`
  - `ironbank_adapter::supply_value<T>(vault_uid: &UID, pool: &MarginPool<T>, clock): u64`
  - `ironbank_adapter::supply<T>(vault_uid: &UID, pool: &mut MarginPool<T>, registry, coin: Coin<T>, clock): u64`
  - `ironbank_adapter::withdraw<T>(vault_uid: &UID, pool: &mut MarginPool<T>, registry, amount: Option<u64>, clock, ctx): Coin<T>`
  - `errors::cap_already_installed()` (16), `errors::no_supplier_cap()` (18)

- [ ] **Step 1: Add error codes**

In `errors.move`, after `EWrongVersion` (line 17) and `EAlreadySettled` (line 18):
```move
const ECapAlreadyInstalled: u64 = 16;
// EAlreadySettled = 17 (existing)
const ENoSupplierCap: u64 = 18;
```
Add accessors:
```move
public fun cap_already_installed(): u64 { ECapAlreadyInstalled }
public fun no_supplier_cap(): u64 { ENoSupplierCap }
```

- [ ] **Step 2: Write the adapter module**

Create `move/triloop/sources/ironbank_adapter.move`. **The exact `use` path + module name (`margin_pool` vs `deepbook_margin::margin_pool`) MUST be confirmed against the dep resolved in Task 0** — adjust the import to whatever the package actually exports.
```move
/// SOLE import site for the external margin package (Plan 2a iron_bank leg).
/// Stores the vault's SupplierCap in a dynamic field on the vault UID so the
/// external cap type never appears in vault.move. NOT Move-unit-testable —
/// validated by `sui move build` + the TS e2e script only (CLAUDE Rule 12).
module triloop::ironbank_adapter;

use std::option::Option;
use sui::clock::Clock;
use sui::coin::Coin;
use sui::dynamic_field as df;
use triloop::errors;
// ⚠️ Confirm this path against the Task-0 dep:
use deepbook_margin::margin_pool::{Self as margin_pool, MarginPool, SupplierCap};
use deepbook_margin::margin_registry::MarginRegistry;

/// Dynamic-field key for the vault-custodied SupplierCap.
public struct CapKey has copy, drop, store {}

/// One-time: mint a SupplierCap and attach it to the vault UID.
/// Aborts ECapAlreadyInstalled if one is already present.
public(package) fun install_cap(
    vault_uid: &mut UID,
    registry: &MarginRegistry,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    assert!(!df::exists_(vault_uid, CapKey {}), errors::cap_already_installed());
    let cap = margin_pool::mint_supplier_cap(registry, clock, ctx);
    df::add(vault_uid, CapKey {}, cap);
}

public(package) fun has_cap(vault_uid: &UID): bool {
    df::exists_(vault_uid, CapKey {})
}

fun borrow_cap(vault_uid: &UID): &SupplierCap {
    assert!(df::exists_(vault_uid, CapKey {}), errors::no_supplier_cap());
    df::borrow(vault_uid, CapKey {})
}

/// Exact supply value (principal + accrued) for NAV. Reads the real &MarginPool.
public(package) fun supply_value<T>(
    vault_uid: &UID,
    pool: &MarginPool<T>,
    clock: &Clock,
): u64 {
    let cap = borrow_cap(vault_uid);
    margin_pool::user_supply_amount(pool, object::id(cap), clock)
}

/// Supply `coin` into the pool; returns the new share/principal figure.
public(package) fun supply<T>(
    vault_uid: &UID,
    pool: &mut MarginPool<T>,
    registry: &MarginRegistry,
    coin: Coin<T>,
    clock: &Clock,
): u64 {
    let cap = borrow_cap(vault_uid);
    margin_pool::supply(pool, registry, cap, coin, option::none(), clock)
}

/// Withdraw `amount` (None = all) from the pool back to a Coin.
public(package) fun withdraw<T>(
    vault_uid: &UID,
    pool: &mut MarginPool<T>,
    registry: &MarginRegistry,
    amount: Option<u64>,
    clock: &Clock,
    ctx: &mut TxContext,
): Coin<T> {
    let cap = borrow_cap(vault_uid);
    margin_pool::withdraw(pool, registry, cap, amount, clock, ctx)
}
```
> All five public functions are `public(package)`, none `entry` (Global Constraints). `borrow_cap` is private. If `MarginRegistry` lives in `margin_pool` rather than `margin_registry`, fix the `use`.

- [ ] **Step 3: Build (no unit test — adapter is build+e2e only)**

Run: `cd move/triloop && sui move build`
Expected: PASS. If the external `use` path / signatures mismatch, this is where you reconcile against the real package — update both the adapter and the move-notes signature record.

- [ ] **Step 4: Run the suite (unchanged — confirm no regression)**

Run: `sui move test`
Expected: still 54 OK (adapter has no tests by design).

- [ ] **Step 5: Commit**

```bash
git add move/triloop/sources/errors.move move/triloop/sources/ironbank_adapter.move
git commit -m "feat(triloop): ironbank_adapter (sole margin import site) + cap df storage (Plan 2a Task 3)"
```

---

## Task 4: `triloop::ironbank` — install + LP deposit/withdraw (public; build + e2e)

**Files:**
- Create: `move/triloop/sources/ironbank.move`

**Interfaces:**
- Consumes: `ironbank_adapter::*`, `vault::{deposit, withdraw, uid, uid_mut, current_nav_with, AdminCap}`.
- Produces:
  - `ironbank::install_supplier_cap<Q,S>(_: &vault::AdminCap, vault: &mut Vault<Q,S>, registry: &MarginRegistry, clock: &Clock, ctx)`
  - `ironbank::deposit<Q,S>(vault: &mut Vault<Q,S>, payment: Coin<Q>, pool: &MarginPool<Q>, clock: &Clock, ctx): Coin<SHARE>`
  - `ironbank::withdraw<Q,S>(vault: &mut Vault<Q,S>, shares: Coin<SHARE>, pool: &MarginPool<Q>, clock: &Clock, ctx): Coin<Q>`

- [ ] **Step 1: Write the module (install + LP entries)**

Create `move/triloop/sources/ironbank.move`:
```move
/// Public iron_bank business layer (Plan 2a). LP deposit/withdraw read the EXACT
/// supply value from the real &MarginPool (0 when no cap installed) and forward it
/// to the dep-free vault pricing. NOT Move-unit-testable — build + TS e2e only.
module triloop::ironbank;

use sui::clock::Clock;
use sui::coin::Coin;
use triloop::ironbank_adapter as adapter;
use triloop::share::SHARE;
use triloop::vault::{Self, Vault, AdminCap};
use deepbook_margin::margin_pool::MarginPool;       // ⚠️ confirm path (Task 0)
use deepbook_margin::margin_registry::MarginRegistry;

/// Admin one-time cap install. Delegates the one-time assert to the adapter
/// (ECapAlreadyInstalled). `Q` must equal the pool coin (DBUSDC) at the call site.
public fun install_supplier_cap<Q, S>(
    _: &AdminCap,
    vault: &mut Vault<Q, S>,
    registry: &MarginRegistry,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    adapter::install_cap(vault::uid_mut(vault), registry, clock, ctx);
}

/// Read exact iron_bank value (0 if no cap yet), then price the deposit off it.
public fun deposit<Q, S>(
    vault: &mut Vault<Q, S>,
    payment: Coin<Q>,
    pool: &MarginPool<Q>,
    clock: &Clock,
    ctx: &mut TxContext,
): Coin<SHARE> {
    let value = read_value(vault, pool, clock);
    vault::deposit(vault, payment, value, ctx)
}

public fun withdraw<Q, S>(
    vault: &mut Vault<Q, S>,
    shares: Coin<SHARE>,
    pool: &MarginPool<Q>,
    clock: &Clock,
    ctx: &mut TxContext,
): Coin<Q> {
    let value = read_value(vault, pool, clock);
    vault::withdraw(vault, shares, value, ctx)
}

/// Exact value via the adapter, or 0 before install (so deposit works pre-iron_bank).
fun read_value<Q, S>(vault: &Vault<Q, S>, pool: &MarginPool<Q>, clock: &Clock): u64 {
    if (adapter::has_cap(vault::uid(vault))) {
        adapter::supply_value(vault::uid(vault), pool, clock)
    } else {
        0
    }
}
```
> `read_value` borrows `vault::uid` immutably twice — fine (both `&`). The `pool` param is mandatory even pre-install (the testnet `MarginPool<DBUSDC>` always exists); when no cap, its value is ignored.

- [ ] **Step 2: Build**

Run: `cd move/triloop && sui move build`
Expected: PASS.

- [ ] **Step 3: Run the suite (no regression)**

Run: `sui move test`
Expected: 54 OK.

- [ ] **Step 4: Commit**

```bash
git add move/triloop/sources/ironbank.move
git commit -m "feat(triloop): ironbank install + NAV-aware LP deposit/withdraw (Plan 2a Task 4)"
```

---

## Task 5: `triloop::ironbank` — StrategistCap rebalance + events (public; build + e2e)

**Files:**
- Modify: `move/triloop/sources/ironbank.move`

**Interfaces:**
- Consumes: `vault::{take_idle, return_idle, assert_rebalanceable, uid, uid_mut, StrategistCap}`, `adapter::{supply, withdraw, supply_value}`.
- Produces:
  - `ironbank::supply_to_pool<Q,S>(_: &StrategistCap, vault, pool: &mut MarginPool<Q>, registry, amount: u64, clock, ctx)`
  - `ironbank::withdraw_from_pool<Q,S>(_: &StrategistCap, vault, pool: &mut MarginPool<Q>, registry, amount: Option<u64>, clock, ctx)`
  - events `SupplyExecuted`, `WithdrawExecuted`

- [ ] **Step 1: Add events + rebalance functions**

Append to `ironbank.move`:
```move
use sui::balance;
use sui::coin;
use sui::event;
use triloop::vault::StrategistCap;
use std::option::Option;

public struct SupplyExecuted has copy, drop {
    vault_id: ID,
    amount: u64,
    supply_value_after: u64,
    epoch: u64,
}

public struct WithdrawExecuted has copy, drop {
    vault_id: ID,
    amount: u64,
    supply_value_after: u64,
    epoch: u64,
}

/// StrategistCap-gated. Idle-only rebalance: move `amount` idle DBUSDC into the
/// pool. Does NOT touch LoopPosition/InLoop (that is the 2c margin loop).
public fun supply_to_pool<Q, S>(
    _: &StrategistCap,
    vault: &mut Vault<Q, S>,
    pool: &mut MarginPool<Q>,
    registry: &MarginRegistry,
    amount: u64,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    vault::assert_rebalanceable(vault);
    let vault_id = object::id(vault);
    let epoch = vault::epoch(vault);
    let funds = vault::take_idle(vault, amount);              // aborts if amount > idle
    let c = coin::from_balance(funds, ctx);
    adapter::supply(vault::uid(vault), pool, registry, c, clock);
    let value_after = adapter::supply_value(vault::uid(vault), pool, clock);
    event::emit(SupplyExecuted { vault_id, amount, supply_value_after: value_after, epoch });
}

/// StrategistCap-gated. Pull `amount` (None = all) from the pool back to idle.
public fun withdraw_from_pool<Q, S>(
    _: &StrategistCap,
    vault: &mut Vault<Q, S>,
    pool: &mut MarginPool<Q>,
    registry: &MarginRegistry,
    amount: Option<u64>,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    vault::assert_rebalanceable(vault);
    let vault_id = object::id(vault);
    let epoch = vault::epoch(vault);
    let c = adapter::withdraw(vault::uid(vault), pool, registry, amount, clock, ctx);
    let got = coin::value(&c);
    vault::return_idle(vault, coin::into_balance(c));
    let value_after = adapter::supply_value(vault::uid(vault), pool, clock);
    event::emit(WithdrawExecuted { vault_id, amount: got, supply_value_after: value_after, epoch });
}
```
> `supply_to_pool` borrows `vault` `&mut` for `take_idle`, then `&` for `uid`/`epoch` — sequence the `take_idle` (returns owned `Balance`, releasing the `&mut`) before the `uid` borrows. `withdraw_from_pool` reports the actual `got` (post-withdraw amount) since the pool may return less than requested.

- [ ] **Step 2: Build**

Run: `cd move/triloop && sui move build`
Expected: PASS.

- [ ] **Step 3: Run the suite (no regression)**

Run: `sui move test`
Expected: 54 OK.

- [ ] **Step 4: Commit**

```bash
git add move/triloop/sources/ironbank.move
git commit -m "feat(triloop): StrategistCap iron_bank rebalance + Supply/WithdrawExecuted events (Plan 2a Task 5)"
```

---

## Task 6: Unit monkey tests for the dep-free vault glue

**Files:**
- Test: `move/triloop/tests/vault_ironbank_tests.move`

**Interfaces:**
- Consumes: vault glue from Tasks 1-2.
- Produces: nothing (tests only).

- [ ] **Step 1: Write the monkey tests**

Append to `vault_ironbank_tests.move`:
```move
#[test]
#[expected_failure] // balance::split aborts: take_idle more than idle
fun monkey_take_more_than_idle() {
    let mut sc = ts::begin(@0xA);
    let mut v = new_vault(&mut sc);
    let s = vault::deposit(&mut v, coin::mint_for_testing<USDC>(1_000, sc.ctx()), 0, sc.ctx());
    coin::burn_for_testing(s);
    let out = vault::take_idle(&mut v, 5_000); // > idle -> abort
    balance::destroy_for_testing(out);
    ts::return_shared(v);
    sc.end();
}

#[test]
fun monkey_nav_with_u64_max_value_no_overflow() {
    let mut sc = ts::begin(@0xA);
    let v = new_vault(&mut sc);
    // u128 accumulation in nav::live_nav must not overflow at u64 max injected value.
    let n = vault::current_nav_with(&v, 18_446_744_073_709_551_615);
    assert!(n == 18_446_744_073_709_551_615, 0);
    ts::return_shared(v);
    sc.end();
}

#[test]
#[expected_failure(abort_code = 5)] // EZeroShares: withdraw payout 0 path / zero shares guard
fun monkey_withdraw_zero_shares() {
    let mut sc = ts::begin(@0xA);
    let mut v = new_vault(&mut sc);
    let empty = coin::zero<SHARE>(sc.ctx());
    let out = vault::withdraw(&mut v, empty, 0, sc.ctx());
    coin::burn_for_testing(out);
    ts::return_shared(v);
    sc.end();
}
```

- [ ] **Step 2: Run**

Run: `cd move/triloop && sui move test vault_ironbank`
Expected: PASS — all monkey cases abort/behave as asserted.

- [ ] **Step 3: Full suite**

Run: `sui move test`
Expected: 57 OK (adjust to actual).

- [ ] **Step 4: Commit**

```bash
git add move/triloop/tests/vault_ironbank_tests.move
git commit -m "test(triloop): monkey tests for iron_bank vault glue (Plan 2a Task 6)"
```

---

## Task 7: Move-code-quality + security review of the new modules

**Files:** none (review task)

- [ ] **Step 1: Run the Move review chain on the branch diff**

Per project `.claude/rules/skill-routing.md` (Move code MUST NOT use the generic reviewer):
1. `move-code-quality` skill on `vault.move`, `ironbank_adapter.move`, `ironbank.move`, `errors.move`.
2. `sui-security-guard` skill — scan for cap-leak, df-key collision, missing state gate, event-spoofing.
3. `sui-red-team` skill — the adapter + StrategistCap rebalance are access-control + economic surfaces (core contract): enumerate ≤5 vectors (install-twice, supply-without-cap, rebalance-while-InLoop/Killed, value-read forgery via wrong pool, idle-drain via take_idle).

- [ ] **Step 2: Triage findings**

Fold Critical/Important into the code (new commits). Log Minor/deferred into `move-notes.md`. **Surface any plan-vs-finding conflict to the user (subagent-driven-development), do not silently override** (cf. the 2026-06-20 Rule-9 lesson).

- [ ] **Step 3: Commit any fixes**

```bash
git add -A && git commit -m "review(triloop): fold iron_bank leg review findings (Plan 2a Task 7)"
```

---

## Task 8: TS e2e round-trip on testnet (the ONLY behavioural verification for adapter/ironbank)

**Files:**
- Create: `scripts/e2e/ironbank-roundtrip.ts`

**Interfaces:**
- Consumes: deployed `triloop` package + the pinned testnet margin IDs.
- Produces: a pass/fail e2e log.

- [ ] **Step 1: Publish the package to testnet**

Run: `cd move/triloop && sui client publish --gas-budget 500000000`
Record the new `triloop` package ID + the created `AdminCap`/`StrategistCap` + the shared `Vault<DBUSDC, DUSDC>` (after a `create` call). Update `move-notes.md`.

- [ ] **Step 2: Write the e2e script**

Create `scripts/e2e/ironbank-roundtrip.ts` (`@mysten/sui`, testnet). The script MUST assert, in order:
```
1. install_supplier_cap(AdminCap, vault, REGISTRY, CLOCK)            -> has_cap == true
2. install_supplier_cap again                                       -> aborts ECapAlreadyInstalled (16)
3. ironbank::deposit(vault, 1_000_000 DBUSDC, POOL, CLOCK)          -> shares minted; NAV value branch = 0 (no supply yet)
4. supply_to_pool(StrategistCap, vault, POOL, REGISTRY, 500_000, CLOCK)
   -> SupplyExecuted event; supply_value_after ~ 500_000; idle drops 500_000
5. ironbank::deposit(vault, 1_000_000 DBUSDC, POOL, CLOCK)
   -> prices off exact NAV (idle 500_000 + supply ~500_000); shares consistent (no dilution vs step 3)
6. withdraw_from_pool(StrategistCap, vault, POOL, REGISTRY, None, CLOCK)
   -> WithdrawExecuted; funds back in idle; supply_value_after ~ 0
7. ironbank::withdraw(vault, shares, POOL, CLOCK)                   -> DBUSDC returned, round-trip within rounding
```
Use the pinned IDs (REGISTRY `0x48d7640d…`, POOL `0xf08568da…`, DBUSDC type, `CLOCK = 0x6`). Each PTB passes `&mut MarginPool`, `&MarginRegistry`, `&Clock` per the verified sigs.

- [ ] **Step 3: Run the e2e**

Run: `cd scripts/e2e && npx tsx ironbank-roundtrip.ts`
Expected: all 7 assertions pass; step 2 aborts with code 16; events observed. **If any leg aborts (e.g. pool illiquid on withdraw — spec §7 risk), log it loudly in `move-notes.md`; do not mark the leg "done" silently** (Rule 12).

- [ ] **Step 4: Commit**

```bash
git add scripts/e2e/ironbank-roundtrip.ts move-notes.md
git commit -m "test(triloop): testnet e2e round-trip for iron_bank leg (Plan 2a Task 8)"
```

---

## Task 9: move-notes + carry-forward update; dual-review

**Files:**
- Modify: `move-notes.md`
- Modify: `tasks/progress.md`

- [ ] **Step 1: Write the Plan 2a notes section**

Append to `move-notes.md`: purpose, modules added (`ironbank_adapter`, `ironbank`), vault changes, the chosen NAV-read design (adapter wraps entry), the two Design Deviations, test counts, the build+e2e-only boundary for adapter/ironbank, and:
- **Closed:** Plan 1b CF-1 (generics → DBUSDC instantiation), CF-2 (`supplier_cap` now df-stored), Plan 1 CF-2 *partial* (iron_bank NAV position-derived & exact).
- **Still open (2b/2c/P3):** margin leg (2c), Predict leg + floor + deposit-direction analysis (2b), 1c CF-1 (epoch bump — `epoch_mismatch` still inert), CF-3 (real `&MarginManager`/`&PredictPosition` in `record_and_check`), CF-4 (`&Clock` staleness window on the loop), CF-5 (limit bounds-validation).
- **New risks logged:** LP `withdraw` splits idle only (no auto-unwind — large exit aborts if idle < payout); pool `withdraw` may abort on low pool liquidity.

- [ ] **Step 2: Run dual-review on the whole branch**

Invoke the `dual-review` skill (round 1 generic codex on the TS e2e + Move.toml; round 2 the SUI Move skills already run in Task 7). Integrate findings.

- [ ] **Step 3: Update progress + commit**

```bash
git add move-notes.md tasks/progress.md
git commit -m "docs(triloop): Plan 2a move-notes + carry-forwards (iron_bank leg complete)"
```

- [ ] **Step 4: Finishing the branch**

Use `superpowers:finishing-a-development-branch` to present merge/PR options to the user. Branch: `plan-2a-ironbank` (base = current `main` HEAD).

---

## Self-Review (writing-plans checklist)

**Spec coverage:**
- §0 adapter pattern → Task 3 (`ironbank_adapter` sole import site). ✅
- §0 first leg iron_bank / generic Quote pinned DBUSDC → call-site `Q = DBUSDC` in Tasks 4-5 + e2e Task 8. ✅
- §0 exact NAV from real `&MarginPool` → `adapter::supply_value` + `ironbank::read_value` + `vault::current_nav_with` (Tasks 1,3,4). ✅
- §0 value exact not floored → `live_nav` adds `ironbank_value` raw (Task 1). ✅
- §0b blocking gate / re-pin / git rev / DeepBook transitive build → Task 0. ✅ (`SupplierCap has store` already resolved; df-storage uses it.)
- §2 adapter 3 fns + non-entry → Task 3 (4 fns incl. `install_cap`/`has_cap`, all `public(package)`). ✅
- §3 `supplier_cap` storage + one-time install (`ECapAlreadyInstalled`) → df storage + Task 3/4 (Deviation 2). ✅
- §3 `take_idle`/`return_idle`/borrow-cap surface → Task 2 + adapter `borrow_cap` (private). ✅
- §3 deposit/withdraw gain value → Task 1 (via `ironbank_value` injection, Deviation 1). ✅
- §3 StrategistCap-gated Idle rebalance, no LoopPosition → Task 5 (`assert_rebalanceable`, no `start_loop`). ✅
- §3 events SupplyExecuted/WithdrawExecuted → Task 5. ✅
- §4 NAV formula → `current_nav_with` (Task 1). ✅
- §5 unit tests (idle accounting, NAV incl value, state gating, cap-empty abort) → Tasks 1,2,6. Cap-empty abort (`ENoSupplierCap`) is adapter-internal → exercised in e2e Task 8 (build+e2e boundary; flagged). ✅
- §5 monkey (supply>idle, withdraw>supplied, u64 extremes, supply-before-install) → Task 6 (unit, dep-free subset) + Task 8 (external subset, e2e). ✅
- §5 adapter e2e-only → Task 8. ✅
- §6 carry-forwards → Task 9. ✅
- §7 risks (dep tree, pool illiquidity, adapter untestable) → Task 0 build gate, Task 8 abort-loud, Global Constraints. ✅

**Placeholder scan:** No TBD/“add error handling”/“similar to Task N”. External `use` paths + the margin git rev are explicitly flagged as Task-0/Task-3 verification points (not placeholders — they are the §0b verification gate the spec mandates, and cannot be pinned offline). ✅

**Type consistency:** `current_nav_with(v, ironbank_value)`, `deposit(v, payment, ironbank_value, ctx)`, `withdraw(v, shares, ironbank_value, ctx)`, `take_idle(v, amount): Balance<Q>`, `return_idle(v, funds)`, `assert_rebalanceable(v)`, `uid`/`uid_mut`, `adapter::supply_value(uid, pool, clock): u64`, `adapter::supply(uid, pool, registry, coin, clock): u64`, `adapter::withdraw(uid, pool, registry, amount: Option<u64>, clock, ctx): Coin<T>`, error accessors `cap_already_installed()`=16 / `no_supplier_cap()`=18 — consistent across Tasks 1-8. ✅
