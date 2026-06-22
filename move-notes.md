# Move Notes — triloop package

## 2026-06-19 — Plan 1 executed (Move core, TDD)

**Purpose:** Self-contained, fully unit-tested Move core for the DeepBook BTC Vault — locks the keystone risk/NAV/share/fee math before any object or cross-package wiring.

**Modules (all pure: u64/u128 in, u64/u128/bool out — no Balance, objects, or external pkgs):**
- `triloop::errors` — abort-code consts (single source of truth) + u64 getters.
- `triloop::ltv` — `worst_case_payoff_floor`, `leverage_bps`, `ltv_bps` (both round **up** = conservative), `assert_within_bounds`, `ltv_max_sentinel`.
- `triloop::fees` — `mgmt_fee` (pro-rated), `split_mgmt`, `perf_fee`, `assert_fee_bounds` (hard caps: perf 20%, mgmt 3%/yr).
- `triloop::nav` — `live_nav` (sat-at-0), `shares_for_deposit`/`assets_for_withdraw` (round **down**), `dead_shares` (1000 locked on first deposit).

**Tests:** 22/22 pass (`sui move test`), incl. 2 `#[random_test]` property tests (`prop_floor_le_notional`, `prop_no_drain_single_lp`). Build clean on sui 1.73.1.

**Toolchain notes:**
- `edition = "2024.beta"`; framework deps **implicit** (removed explicit `Sui` dep — required for Sui 1.45+, compiler-recommended).
- `#[expected_failure]` uses **numeric literal** `abort_code = 3/12/5` (NOT qualified path) — the qualified form also asserts origin module, which mismatches since `assert!`s run in ltv/fees/nav, not errors. (See lessons.md 2026-06-18.)
- `#[error]` annotation deliberately NOT used — would change abort encoding and break the numeric expected_failure tests.

**Custody/scope:** none in this plan. Vault object + caps + protocol wiring deferred to Plan 1b/1c/2.

### ⚠️ Carry-forward to Plan 1b (security)
1. **Overflow bounds:** `mgmt_fee` multiplies 3×u64 in u128 → can overflow at extreme inputs (→ abort, no fund loss). 1b's caller MUST pass bounded values (bps ≤ 300, 6-dec USD principal). Same for `shares_for_deposit` (amount × total_shares).
2. **NAV source = on-chain position values, NOT raw `balanceOf`** — else first-deposit donation/inflation attack survives the 1000 DEAD_SHARES. `live_nav` inputs must come from real position objects (iron_bank value, payoff_floor, margin_debt), not direct-transfer-inflatable idle balance.

**Known risks:** `leverage_bps`/`ltv_bps` abort (instead of returning sentinel) at tiny-collateral + huge-borrowed extremes — acceptable, abort = rejection in `assert_within_bounds`.

---

## 2026-06-19 — Plan 1b executed (`triloop::vault` shared object, TDD, subagent-driven)

**Purpose:** Wire Plan 1's pure NAV/share math to real `Balance`/`Coin` flows — permissionless deposit/withdraw at conservative live NAV, dead-share bootstrap, kill switch, version gate. Dependency-free (`test_scenario` + mock coins). Plan: `docs/superpowers/plans/2026-06-19-triloop-vault-object.md`.

**Modules added:**
- `triloop::share` — `SHARE` LP coin (OTW + `init` creating `TreasuryCap<SHARE>` + frozen metadata; `#[test_only] new_treasury_for_testing`).
- `triloop::vault` — `Vault<phantom Quote, phantom Sleeve> has key` (shared); `VaultState` enum (Idle/InLoop/Settling/Killed); `AdminCap`/`StrategistCap` (`key,store`); `create`, `deposit`, `withdraw`, admin `kill`/`resume`/`migrate`/`seed_sleeve`; getters; `VERSION=1` gate.

**Tests:** 36/36 pass (`sui move test`), build clean on sui 1.73.1. Plan 1b added 14 vault/share tests incl. `roundtrip_never_profits_lp` + `#[random_test] prop_total_shares_tracks_supply` (supply-invariant). Security-reviewed per task (move-code-quality + sui-security-guard); deposit/withdraw vectors (inflation, drain, supply drift, NAV pre/post, kill asymmetry, last-withdrawer) all clean.

**Key design decisions:**
- **Generic `Vault<Quote, Sleeve>`** (vs design §7 "Vault not generic"): genericity is on the *balances* (keeps unit tests dep-free with `coin::mint_for_testing` mocks); the design §7 statement was about avoiding the *MarginManager* generic — compatible, but **flagged**: Plan 2 must confirm the concrete DBUSDC/DUSDC instantiation matches and decide whether to keep generics or pin types.
- **Share token `SHARE` stays concrete** (not generic): one fungible supply ↔ one vault. MVP = single vault deployment. `TreasuryCap<SHARE>` held inside the Vault (only deposit/withdraw mint/burn).
- **Dead shares inflate `total_shares`, not just the LP cut:** first deposit → `total_shares = amount`, LP gets `amount − 1000`, 1000 minted & locked at `@0x0`. Invariant `total_shares == SHARE supply` holds after every entry (property-tested).
- **Kill asymmetry:** `deposit` aborts when Killed (EKillSwitch); `withdraw` never does (LP exit must never be paused).
- **Admin param order = cap-first** (`_: &AdminCap` first) — deviates from move-code-quality's object-first preference; chosen for consistency + Mysten/DeepBook idiom (Rule 7 pick-one). Capability presence IS the authorization (no sender check).
- **`create` transfers caps to `ctx.sender()`** → emits a benign `self_transfer` lint. Acceptable for hackathon; Plan 2/prod may return caps for PTB composability.

### ⚠️ Carry-forward to Plan 2
1. **NAV is idle-Quote-only in 1b** — `current_nav = live_nav(idle, 0,0,0,0)`. `sleeve`/`keeper_reserve`/`insurance_fund` are layout-reserved but NAV-excluded. Plan 2 must wire position-derived NAV (iron_bank value / payoff_floor / margin debt) — and re-review the inflation analysis once NAV ≠ idle (Plan 1 carry-forward #2 still open).
2. **Cap fields + manager IDs deferred:** `supplier_cap`, three Predict caps, `predict_manager_id`, `margin_manager_id` not in the struct yet — add in Plan 2 (no layout migration needed for the reserved balance slots).
3. **u128 overflow input-bound** (Plan 1 carry-forward #1) still unguarded: `amount × total_shares` / fee math can overflow at near-u64-max inputs (→ abort, no loss). Economically impossible at 6-dec stablecoin scale; add an explicit input bound or doc when protocol legs land.
4. **Version gate can pause `withdraw` (I-1, whole-branch review):** `withdraw` asserts `version == VERSION`, so a stale-version vault after a layout upgrade blocks LP *exit* until an admin calls `migrate` — this is the ONE thing that can pause withdraw (it survives `kill`, not a version bump). Inert at VERSION=1. **Plan 2 decision:** either drop the version assert in `withdraw` (exit always safe) or make `migrate` callable in the same PTB / permissionless. Tie to the chosen upgrade strategy (stale layout may itself make withdraw unsafe → keeping the gate may be correct).
5. **`StrategistCap` intentionally inert until Plan 2 (I-2):** created/transferred by `create` but required by no 1b function (no `errors::not_strategist()` consumer yet). Kept on purpose — Plan 2 strategist ops (loop open/finalize, rebalance) + `ENotStrategist=11` are already designed for it; removing would churn the `create` signature/object set. Not dead-code-to-remove.
6. **Minor style sweep (non-blocking):** Move-2024 method syntax (`coin.value()`/`balance.join()`/`treasury.mint()`), `assert_eq!` in tests, merged `#[test, expected_failure]` on the two earliest tests, doc comments on `kill`/`resume`. Logged in `.superpowers/sdd/progress.md`.

**Branch:** `plan-1b-vault` (base `5fe831e`); 8 commits (plan + 5 task features + 2 cleanups + tests). Merged to `main`.

---

## 2026-06-19 — Plan 1c executed (`triloop::positions` hot-potato loop lifecycle, TDD, subagent-driven)

**Purpose:** Add the loop-lifecycle layer on top of Plan 1b's vault — `LoopPosition` hot potato enforces a complete open→record→finalize round-trip, making the risk gate structurally unskippable. Dependency-free (primitives in, no external package types): Plan 2 adds the `&MarginManager`/`&PredictPosition` adapter. Spec: `docs/superpowers/specs/2026-06-19-triloop-positions-design.md`.

**Modules added:**

- `triloop::vault` (extended — loop-state surface):
  - `epoch(): u64` / `is_in_loop(): bool` getters (read-only).
  - `public(package) start_loop` / `end_loop` — package-internal state transitions (Idle↔InLoop); called only by `positions`.

- `triloop::positions` (new):
  - `LoopPosition` — hot potato (NO abilities; fields: `vault_id: ID`, `epoch: u64`, `expected_manager_id: ID`).
  - `open_loop_begin(_: &StrategistCap, vault: &mut Vault, expected_manager_id: ID): LoopPosition` — transitions Vault Idle→InLoop; emits the potato.
  - `record_and_check<Q,S>(pos: &LoopPosition, vault: &Vault, collateral, borrowed, payoff_floor, actual_manager_id, max_leverage_bps, ltv_limit_bps)` — read-only-ref: validates vault_id provenance + epoch match + manager-id match, then calls `ltv::assert_within_bounds`. Pure invariant check, no state mutation.
  - `finalize_loop<Q,S>(vault: &mut Vault, pos: LoopPosition, collateral, borrowed, payoff_floor, actual_manager_id, max_leverage_bps, ltv_limit_bps)` — SOLE potato consumer (hot-potato no-drop makes risk gate structurally unskippable); calls `record_and_check` then `end_loop`; transitions InLoop→Idle.

**Tests:** 49/49 pass (`sui move test`), build clean on sui 1.73.1. Plan 1c added 13 tests (suite 36→49):
- Task 1 (+4 vault loop-state): `start_loop` / `end_loop` happy paths + double-open abort + end-when-idle abort.
- `positions_tests` (+9): happy round-trip (1); invariant aborts — manager-swap, cross-vault, leverage-exceeded, ltv-exceeded (4); open aborts — double-open, killed (2); property/monkey — `#[random_test]` round-trip at-bounds, monkey at-limit (2).

**Key design decisions:**

- **Dependency-injected boundary (primitives, not external types):** `record_and_check` and `finalize_loop` accept raw `u64` collateral/borrowed/payoff_floor rather than `&MarginManager`/`&PredictPosition`. Keeps Plan 1c fully dependency-free; Plan 2 MUST source these from real position objects — never from strategist-self-reported inputs (CF-3).
- **`EVaultMismatch = 9` added (split from `EEpochMismatch = 6`):** vault_id provenance failure and epoch mismatch are distinct failure modes (Rule 9: test encodes why behavior matters). Original design said "reuse EEpochMismatch / no new error codes" — overridden per user-approved review finding.
- **`StrategistCap` now LIVE:** consumed by `open_loop_begin` (closes Plan 1b carry-forward I-2; cap was previously inert).

### ⚠️ Carry-forward to Plan 2

1. **CF-1 — Epoch provenance INERT (shape-only):** `epoch` field in `LoopPosition` is stored and checked for match, but `Vault.epoch` is currently static at 0 (never incremented). Stale-epoch replay is NOT defended against — the field is structural scaffolding only. Plan 2 must add epoch-bump logic (on loop close / settlement) to make this guard meaningful. Do NOT claim replay-defended.
2. **CF-2 — State machine stops at Idle↔InLoop:** `Settling` state, epoch increment, and upside crystallization are Plan 2. Current `end_loop` transitions directly InLoop→Idle without passing through Settling.
3. **CF-3 — `record_and_check` trusts primitives:** collateral/borrowed/payoff_floor are caller-supplied `u64` with no on-chain source enforcement. Plan 2 MUST derive these from real `&MarginManager` / `&PredictPosition` objects — never from strategist-self-reported values.
4. **CF-4 — No `&Clock` / staleness guard:** price/position staleness is not checked. Plan 2 adds `&Clock` and a staleness window to `record_and_check` / `finalize_loop`.
5. **CF-5 — Limit bounds-validation deferred:** `max_leverage_bps` / `ltv_limit_bps` are passed in as free `u64` params with no range check against vault-configured limits. Plan 2 must validate that the caller-supplied limits do not exceed vault-configured maximums.

**Branch:** `plan-1c-positions`.

---

## 2026-06-20 — Plan 2a §0b BLOCKING verification (iron_bank leg, on-chain, NOT yet coded)

Pre-`writing-plans` Task 0. Verified against **live testnet RPC** (sui 1.73.1) — not docs/source.

**🔴 BLOCKER RESOLVED:** `margin_pool::SupplierCap` abilities = **`['Store', 'Key']`** → HAS `store`. The "Vault holds `supplier_cap: Option<SupplierCap>` field" design (spec §3) is VALID. No rework.

**⚠️ Spec §2 adapter signatures were WRONG — `writing-plans` MUST use these actual sigs** (`margin_pool` module, pkg `0xd6a42f4d…`):
- `supply<T>(pool: &mut MarginPool<T>, registry: &MarginRegistry, cap: &SupplierCap, coin: Coin<T>, referral: Option<ID>, clock: &Clock): u64`
- `withdraw<T>(pool: &mut MarginPool<T>, registry: &MarginRegistry, cap: &SupplierCap, amount: Option<u64>, clock: &Clock, ctx): Coin<T>`
- value reader: NO cap-ref fn. Use `user_supply_amount<T>(pool: &MarginPool<T>, supplier_cap_id: object::ID, clock: &Clock): u64` — adapter derives id via `object::id(cap)`. (`total_supply_with_interest`/`get_available_withdrawal` also clock-gated.)
- `mint_supplier_cap(registry: &MarginRegistry, clock: &Clock, ctx): SupplierCap` — permissionless, returns key+store cap → PTB mint → `install_supplier_cap`.

**Divergences to fold into the plan:**
1. **`&MarginRegistry` is a NEW required arg** on supply/withdraw → vault `deposit`/`withdraw` PTBs pass BOTH `&mut MarginPool<Quote>` AND `&MarginRegistry` (+ `&Clock`). Adapter sigs gain `registry`.
2. **`Coin<T>` not `Balance<T>`** at margin boundary → adapter wraps `coin::from_balance`/`coin::into_balance`; vault idle stays `Balance`.
3. **`&Clock` is REQUIRED** (not optional) on all three → deposit/withdraw definitely gain `&Clock`.
4. `withdraw` amount = `Option<u64>` (None=all) → Coin; `supply` returns `u64` shares; referral = `option::none()`.

**Re-pinned testnet IDs (2026-06-20):**
- margin pkg (call target / published-at): `0xd6a42f4df4db73d68cbeb52be66698d2fe6a9464f45ad113ca52b0c6ebd918b6`
- margin ORIGINAL pkg (type identity — pkg was UPGRADED; use for Move.toml `published-at` vs source): `0xb8620c24c9ea1a4a41e79613d2b3d1d93648d1bb6f6b789a7c8f261c94110e4b`
- MarginRegistry (shared, initial_shared_version 678163281): `0x48d7640dfae2c6e9ceeada197a7a1643984b5a24c55a0c6c023dac77e0339f75`
- MarginPool<DBUSDC> (shared, iv 685174154): `0xf08568da93834e1ee04f09902ac7b1e78d3fdf113ab4d2106c7265e95318b14d`
- DBUSDC: `0xf7152c05930480cd740d7311b5b8b45c6f488e3a53a11c3f74a6fac36a52e0d7::DBUSDC::DBUSDC`
- (other margin pools confirmed: SUI `0xcdbbe6a7…`, DEEP `0x61064061…`, DBTC `0xf3440b4a…`)

**Still TODO for `writing-plans`:** margin package git rev for Move.toml (source repo `MystenLabs/deepbookv3`, pick testnet-matching rev); confirm DeepBook core transitive dep pulled by margin pkg builds clean on sui 1.73.1.

---

## 2026-06-21 — Brand Selection, README Initialisation, and GitHub Repository Setup

**Purpose:** Finalise branding for the project (selected "Gyre"), establish the initial `README.md` in British English, update `.gitignore` to exclude `plan.md`, and push the initialised repository to GitHub.

**Actions Taken:**
- **Branding:** Selected **Gyre** as the official brand name to align with the "Margin Loop" current mechanics and clean modern Web3/Sui naming aesthetics.
- **Documentation:** Created [README.md](file:///Users/ramonliao/Documents/Code/Project/Web3/Hackathon/2026_Sui_Overflow/Tracks/2-DeepBook-Predict/03-three-protocol-margin-loop/README.md) in British English, outlining the pain points, solution, atomic PTB core loop, and option-bounded risk mitigation.
- **Git & Remote Setup:**
  - Added `plan.md` to `.gitignore` to prevent accidental commits of local planning scratchpads.
  - Renamed the working branch to `main` (`git branch -M main`).
  - Added the remote origin `git@github.com:RamonLiao/Gyre.git`.
  - Pushed the codebase to `origin/main`.

**Next Steps / TODO:**
- Proceed to implementation of Plan 2 (wiring up the actual `deepbook_margin`, `iron_bank`, and `predict` modules in Move and the client-side TS SDK).


---

## 2026-06-21 — Plan 2a EXECUTED: iron_bank leg (subagent-driven, Tasks 0-7 done)

**Status:** Code COMPLETE + fully reviewed = READY TO MERGE (final red-team verdict). Branch `plan-2a-ironbank` (base `8b6afb3`). **Build green, 57/57 unit tests.** Remaining: Task 8 (testnet e2e — the ONLY real stub-ABI/linking check, not yet run) + Task 9 finish/merge.

### What shipped
- **`triloop::ironbank_adapter`** — SOLE import site for the external margin pkg. Stores `SupplierCap` in a `CapKey()` dynamic field on the vault UID; pins the pool object id in a `PoolKey()` df. Fns (all `public(package)`, none `entry`): `install_cap<T>`, `has_cap`, `assert_pool<T>` (private), `supply_value<T>`, `supply<T>`, `withdraw<T>`. NOT Move-unit-testable (external types) → build + e2e only.
- **`triloop::ironbank`** — public business layer: `install_supplier_cap<Q,S>(&AdminCap, vault, pool, registry, clock, ctx)` (one-time, pool-pinning); public LP `deposit`/`withdraw` reading EXACT iron_bank value (0 pre-install) via adapter, forwarding to vault pricing; StrategistCap-gated `supply_to_pool`/`withdraw_from_pool` (Idle-only, `assert_rebalanceable` first) emitting `SupplyExecuted`/`WithdrawExecuted {vault_id, amount, supply_value_after, epoch}`.
- **`triloop::vault`** — dep-free glue: `current_nav_with(v, ironbank_value)`; `deposit`/`withdraw` now `public(package)` taking injected `ironbank_value: u64`; `take_idle`/`return_idle`/`assert_rebalanceable`/`uid`/`uid_mut`.
- **`triloop::errors`** — added `ECapAlreadyInstalled=16`, `ENoSupplierCap=18`, `EWrongPool=19`.

### KEY DECISION — margin dep = LOCAL INTERFACE STUB (`move/margin_iface`), not the git dep
`deepbook_margin@margin-testnet` (`git`, SHA `012346589506b773343c9b1a09664ca23464e607`) `sui move build`s fine BUT its own `tests/helper/*.move` call `pyth::price_info::new_price_info_object_for_test`, absent from the Pyth rev it pins (`sui-contract-testnet`) → `sui move test` cannot compile the dep graph. Pyth override is a package-identity catch-22 (pro-compatible rev is named `PythProCompatible`, base is `pyth`; capital `Pyth` = fatal rename note, lowercase `pyth` = "address defined more than once", `override=true` doesn't fix). **Resolution (user-approved):** a local stub package named `deepbook_margin` declaring ONLY the 4 used signatures + `MarginPool<phantom Asset> key,store` / `SupplierCap key,store` / `MarginRegistry key`, pinned `published-at=0xd6a42f4d`, addr `deepbook_margin=0xb8620c24`. Move links external types by (addr,module,name) handle + fns by signature, not body/layout → `abort 0` bodies never run on-chain; the real upgraded pkg executes at runtime. **CONSEQUENCE: the stub ABI must match the deployed pkg exactly; only the Task 8 testnet e2e can confirm linking. Do NOT claim integration coverage until e2e passes (Rule 12).**

### Final red-team review (opus, move-code-quality→sui-security-guard→sui-red-team)
READY TO MERGE. 6 vectors DEFENDED. **1 Important finding FIXED** (`f767d98`): caller-supplied `&MarginPool<Q>` was unpinned → a different type-correct DBUSDC pool yields `user_supply_amount`=0 → NAV under-report → LP dilution. Now `install` pins `object::id(pool)` and `assert_pool` aborts `EWrongPool` on every read/supply/withdraw.

### Verified testnet IDs (re-pin before on-chain wiring — testnet redeploys)
margin pkg `0xd6a42f4d…` (published-at), original `0xb8620c24…`, MarginRegistry `0x48d7640d…` (iv 678163281), MarginPool<DBUSDC> `0xf08568da…` (iv 685174154), DBUSDC `0xf7152c05…::DBUSDC::DBUSDC`.

### Carry-forwards
- **Closed:** 1b CF-1 (generics → DBUSDC instantiation at call site), 1b CF-2 (cap now df-stored), 1 CF-2 *partial* (iron_bank NAV position-derived & exact).
- **Still open (2b/2c/P3):** margin leg (2c), Predict leg + floor + deposit-direction analysis (2b), 1c CF-1 (epoch bump — `epoch_mismatch` still inert), CF-3 (real `&MarginManager`/`&PredictPosition` in `record_and_check`), CF-4 (`&Clock` staleness window on the loop), CF-5 (limit bounds-validation).
- **New accepted-risk (this slice):** LP `withdraw` splits idle only (no auto-unwind — large exit aborts if idle<payout); pool `withdraw` may abort on low pool liquidity; `uid_mut` is `public(package)` → future same-package modules must not attach colliding df (discipline note for 2b/2c).

## 2026-06-21 — Plan 2a Task 8: testnet e2e round-trip PASSED ✅ (stub-ABI linking PROVEN against real deepbook_margin)

**The interface-stub approach is validated end-to-end on testnet.** Published triloop built with the REAL `deepbook_margin` git dep (the stub can't supply the on-chain linkage closure → `PublishUpgradeMissingDependency`; published with `--skip-dependency-verification`). Every margin call fired the REAL package's events. Script: `scripts/e2e/ironbank-roundtrip.sh`. Coin-agnostic proof: used SUI→`MarginPool<SUI>` (no DBUSDC/DUSDC needed); same `mint_supplier_cap/supply/withdraw/user_supply_amount` entrypoints as DBUSDC.

**Type-identity confirmed:** real on-chain `MarginPool<DBUSDC>` objType = `0xb8620c24…::margin_pool::MarginPool<…DBUSDC>` → defining pkg `0xb8620c24` == stub's named address. Stub references link to real types; fns resolve via published-at `0xd6a42f4d`.

**Run IDs (testnet, 2026-06-21):** triloop PKG `0x63a79d379253694585d2aaf2eeb6c8b127cf4cf27212fb262023c632639b98b7`; Vault<SUI,DUSDC> `0x11179cc15031be532f7823bfe2cfcc23b3fe6c45e9f3b0941b78f35bee223150`; AdminCap `0xa1b5ce37cf66b48faa6f97ac0ed45257d10441ceb3c2f3980efb38f60791d027`; StrategistCap `0x81675fccaeb87a9166ccfee10f08d5c7536d9317a875dd18d2638e46bdbb66c0`; SupplierCap (in vault df) `0x47ca24f54016e34f0ca273ff9dc9c8e5f6722e5f69391cc3e57a96cbba6a36f3`; MarginPool<SUI> `0xcdbbe6a72e639b647296788e2e4b1cac5cea4246028ba388ba1332ff9a382eea`.

**Steps verified:**
1. ✅ install_supplier_cap → real `margin_pool::SupplierCapMinted`; cap stored in vault df, pool pinned.
2. ✅ install again → ABORT in `ironbank_adapter::install_cap` code **16** (ECapAlreadyInstalled) — one-time guard holds on-chain.
3. ✅ deposit 2 SUI pre-supply (value=0 branch).
4. ✅ supply_to_pool 1 SUI → real `margin_pool::AssetSupplied` (shares 922188730) + our `SupplyExecuted{amount 1e9, supply_value_after 999999999, epoch 0}` — `adapter::supply_value` read exact value back from the real pool.
5. ✅ deposit 1 SUI again → priced off EXACT NAV; dep2 shares = 999999911 (<1:1) confirms no dilution (real `user_supply_amount` included in NAV).
6. ✅ withdraw_from_pool(None) → real `margin_pool::AssetWithdrawn{withdraw_amount 1000000388}` (+388 mist accrued LENDING INTEREST in ~50s) + our `WithdrawExecuted{amount 1000000388 = ACTUAL returned (validates actual-amount fix), supply_value_after 0}`.
7. ✅ LP withdraw all → ~3 SUI back to LP; vault left with dead-share dust.

**Conclusion:** stub ABI matches deployed pkg; exact-NAV anti-forgery + pool-pinning + one-time install + StrategistCap gating + actual-amount events all work on real chain; real iron_bank lending yield earned. **iron_bank leg DONE.** (Re-pin IDs before any future on-chain run; SUI pool is a stand-in — production target is `MarginPool<DBUSDC>` `0xf08568da…`.)

---

## 2026-06-21 — Plan 2b §0b BLOCKING verification (Predict leg, live testnet RPC, NO code)

_All facts DEPLOYED-VERIFIED (sui 1.73.1, testnet) unless marked._

### 🚨 CUSTODY VERDICT: M1 — GATE ESCALATION, DESIGN BRANCH NEEDED

**Predict is M1 (NOT trustless).** A shared Vault cannot be `ctx.sender()` for `predict::mint`/`redeem`. The deployed testnet package does not expose a cap-proof delegation path. See detail below and full report at `.superpowers/sdd/task-0-report.md`.

### Package + Shared Object IDs (deployed-verified)

| Object | Full ID |
|--------|---------|
| Predict package | `0xf5ea2b3749c65d6e56507cc35388719aadb28f9cab873696a2f8687f5c785138` |
| Predict shared `Predict` object | `0xc8736204d12f0a7277c86388a68bf8a194b0a14c5538ad13f22cbd8e2a38028a` (iv 829857685) |
| balance_manager dep pkg | `0xfb28c4cbc6865bd1c897d26aecbe1f8792d1509a20ffec692c800660cbec6982` |
| DUSDC coin type | `0xe95040085976bfd54a1a07225cd46c8a2b4e8e2b6732f140a0fc49850ba73e1a::dusdc::DUSDC` |

DUSDC confirmed from `Predict.treasury_config.accepted_quotes` on-chain.

### Architecture Divergence from June 1 Spec

The deployed testnet Predict package is a **MATERIALLY DIFFERENT** version from what `docs/specs/2026-06-01-verified-protocol-api.md` documented (which was from `MystenLabs/deepbookv3 main` source). Key differences:

- NO `expiry_market` module — replaced by `predict` module (AMM LP vault model)
- ONE shared `Predict` object (AMM) instead of per-expiry `ExpiryMarket` objects
- No `PythSource` parameter — oracle is `OracleSVI` (on-chain SVI model, NOT real-time Pyth)
- No `lower_strike/higher_strike/leverage` in `mint` — uses `MarketKey{oracle_id,expiry,strike,direction}` for binary options, `RangeKey{oracle_id,expiry,lower_strike,higher_strike}` for ranges
- `redeem_permissionless` IS a real separate function (not just a dispatch branch) — CONFIRMED

### Key Struct Abilities (deployed-verified)

| Struct | Abilities |
|--------|-----------|
| `predict::Predict` | `Key` only |
| `predict_manager::PredictManager` | `Key` ONLY — **NO store** |
| `oracle::OracleSVI` | `Key` |
| `oracle::OracleSVICap` | `Store, Key` |
| `market_key::MarketKey` | `Copy, Drop, Store` |
| `range_key::RangeKey` | `Copy, Drop, Store` |
| `plp::PLP` | `Drop` only |
| `balance_manager::TradeCap` (0xfb28) | `Store, Key` |

`PredictManager` wraps `BalanceManager + DepositCap + WithdrawCap` (from 0xfb28 balance_manager) internally. No getter exposes these caps outside the predict package.

### Real Signatures (deployed-verified)

```
// OPEN binary option — draws from manager internal balance
// auth: ctx.sender() == manager.owner (inferred — no external cap param)
predict::mint(predict: &mut Predict, manager: &mut PredictManager, oracle: &OracleSVI,
    key: MarketKey, quantity: u64, clock: &Clock, ctx: &mut TxContext)

// OPEN range option
predict::mint_range(predict: &mut Predict, manager: &mut PredictManager, oracle: &OracleSVI,
    key: RangeKey, quantity: u64, clock: &Clock, ctx: &mut TxContext)

// CLOSE — OWNER-ONLY (live market), PERMISSIONLESS (settled market — separate fn)
predict::redeem(predict: &mut Predict, manager: &mut PredictManager, oracle: &OracleSVI,
    key: MarketKey, quantity: u64, clock: &Clock, ctx: &mut TxContext)
predict::redeem_permissionless(predict: &mut Predict, manager: &mut PredictManager, oracle: &OracleSVI,
    key: MarketKey, quantity: u64, clock: &Clock, ctx: &mut TxContext)
predict::redeem_range(predict: &mut Predict, manager: &mut PredictManager, oracle: &OracleSVI,
    key: RangeKey, quantity: u64, clock: &Clock, ctx: &mut TxContext)

// FUND manager (OWNER-ONLY, but deposit_permissionless is public — anyone can fund)
predict_manager::deposit(manager: &mut PredictManager, coin: Coin<T>, ctx: &TxContext)
predict_manager::deposit_permissionless(manager: &mut PredictManager, coin: Coin<T>, ctx: &TxContext)

// WITHDRAW from manager (OWNER-ONLY)
predict_manager::withdraw(manager: &mut PredictManager, amount: u64, ctx: &mut TxContext) -> Coin<T>

// LP supply (permissionless — ANYONE including vault can call)
predict::supply<T>(predict: &mut Predict, coin: Coin<T>, clock: &Clock, ctx: &mut TxContext) -> Coin<PLP>
predict::withdraw<T>(predict: &mut Predict, plp: Coin<PLP>, clock: &Clock, ctx: &mut TxContext) -> Coin<T>
```

### Floor Reader

No `&PythSource` required. Floor reads from `&OracleSVI` only:

- `oracle::is_settled(&OracleSVI) -> bool`
- `oracle::settlement_price(&OracleSVI) -> Option<u64>` — None until settled
- `oracle::forward_price(&OracleSVI) -> u64` — current stored forward price
- `oracle::timestamp(&OracleSVI) -> u64` — last update time (for staleness check vs `&Clock`)
- `predict_manager::position(&manager, key) -> u64` — quantity held
- `predict_manager::range_position(&manager, key) -> u64` — range quantity held

**Conservative floor formula**: for all open positions, floor = 0 (binary options and range options can expire worthless). For settled positions: compute payout from settlement_price and strike(s).

### DUSDC Funding Path

- Vault can fund a keeper's PredictManager via `deposit_permissionless` (no owner check)
- Vault can also participate as LP via `predict::supply<DUSDC>` → `Coin<PLP>` (fully permissionless)
- BUT: `mint` (directional trading) requires keeper EOA ownership of PredictManager
- After permissionless `redeem_permissionless`, keeper must call `withdraw` (owner-only) to extract DUSDC

### Custody Conflict with iron_bank

Iron_bank leg = TRUSTLESS (Vault holds `SupplierCap has key,store`)
Predict leg = M1 (Vault cannot own/drive PredictManager)

**Design branch decision required before Plan 2b code:**

1. **M1-accept**: keeper EOA owns PredictManager; vault pins ID; trust = StrategistCap multisig
2. **LP-supply-only**: vault supplies DUSDC as LP (permissionless); yield without directional exposure
3. **M3-drop**: drop Predict directional trading from trustless core

### Progress.md Conflict Resolution

The June 16 "CUSTODY WALL" entry claimed `PredictTradeCap/DepositCap/WithdrawCap are key,store; generate_proof_as_trader→proof drives mint/redeem`. This is WRONG for the deployed testnet package. The June 1 `verified-protocol-api.md` was correct about the custody model (no cap delegation for trading), even though its ABI signatures were from a different source version. Both should be considered superseded by this deployed-verified verification.

---

## Plan 2b §0b ADDENDUM — PLP LP-supply leg (2026-06-21, DEPLOYED-VERIFIED)

Focused verification of the LP-supply path: vault supplies DUSDC → holds `Coin<PLP>` → must value PLP for NAV.

### 1. PLP Redeemable-Value Reader (NAV Formula)

**No dedicated `plp_value` / `plp_to_underlying` view function exists on-chain.** The PLP value must be computed from two fields on the shared `Predict` object (`&Predict` only — no `&OracleSVI` or `&Clock` required for the ratio itself):

```
// From Predict shared object:
predict.vault.balance          -> u64   // total DUSDC in pool (vault::balance(&vault))
predict.treasury_cap.total_supply.value -> u64  // PLP total supply (Coin<PLP> minted)

// Naive ratio (optimistic):
redeemable_dusdc = plp_amount * vault.balance / plp_total_supply

// Conservative floor (subtract max option payout obligation):
vault_net = vault.balance - predict.vault.total_max_payout
redeemable_dusdc_floor = plp_amount * vault_net / plp_total_supply
```

**Available on-chain accessors** (all take `&Predict`, return `u64`, require NO oracle/clock):
- `vault::balance(&vault) -> u64` — raw DUSDC balance in pool (= `predict.vault.balance`)
- `vault::vault_value(&vault) -> u64` — same as `balance` (confirmed same param shape, likely = balance net of MtM)
- `vault::total_max_payout(&vault) -> u64` — worst-case option payout owed to traders
- `vault::total_mtm(&vault) -> u64` — current mark-to-market of all open positions
- `predict.treasury_cap.total_supply.value` — PLP total supply (read via `sui_getObject`)

**Live values (2026-06-21 snapshot, DEPLOYED-VERIFIED):**
- `vault.balance` = 1,018,464,998,795 (DUSDC micro-units, 9-decimal → ~1018.46 DUSDC)
- `treasury_cap.total_supply` = 1,015,149,439,825 PLP
- Naive PLP/DUSDC ratio = **1.003266** (pool earned ~0.33% LP yield above par)
- `total_max_payout` = 3,242,248,251
- Conservative floor ratio = `(1018464998795 - 3242248251) / 1015149439825` = **1.000072** (barely below naive)
- `withdrawal_limiter.enabled` = **false** (capacity=0, no rate-limit active on testnet)

**For vault NAV use**: read `vault.balance` and `treasury_cap.total_supply.value` via `sui_getObject` on the `Predict` shared object; compute ratio off-chain. No Move view call needed. If a Move-level view is required, `vault::balance` and `vault::vault_value` take `&vault` (a field of `&Predict`).

### 2. Exact `supply` / `withdraw` Signatures (DEPLOYED-VERIFIED)

```move
// PERMISSIONLESS — no PredictManager, no cap, no oracle
public fun supply<T>(
    predict: &mut Predict,
    coin: Coin<T>,          // Coin<DUSDC>
    clock: &Clock,
    ctx: &mut TxContext
): Coin<PLP>

public fun withdraw<T>(
    predict: &mut Predict,
    plp: Coin<PLP>,
    clock: &Clock,
    ctx: &mut TxContext
): Coin<T>                  // Coin<DUSDC>

// Rate-limit check (withdrawal limiter — currently disabled on testnet):
public fun available_withdrawal(
    predict: &Predict,
    clock: &Clock
): u64
```

Both `supply` and `withdraw` are `Public`, NOT `Entry` (must be called via PTB or wrapper). NO `PredictManager`, NO `OracleSVI`, NO registry arg required. The `&Clock` arg is used for the withdrawal rate limiter check only.

### 3. PLP Type + Abilities

- Full type: `0xf5ea2b3749c65d6e56507cc35388719aadb28f9cab873696a2f8687f5c785138::plp::PLP`
- Abilities: `['Drop']` only — **no `store`, no `key`**
- **CRITICAL**: `PLP` has `Drop` only. This means `Coin<PLP>` CANNOT be held in `Balance<PLP>` inside a Sui object field, because `Balance<T>` requires `T: store` — and `PLP` lacks `store`.
- **Workaround**: Hold the PLP as `Coin<PLP>` by wrapping it in a `vector<Coin<PLP>>` field (since `Coin` itself has `store` regardless of `T`... actually `Coin<T>` has `store` only if `T: store` — verify). ALTERNATIVE: Hold as `Option<Coin<PLP>>` — same issue.
- **ACTUAL CONCLUSION**: `Coin<T>` has abilities `key + store`, but only if `T` is a one-time-witness coin type — `Coin` struct itself has `key` and `store`. The `T` phantom type parameter doesn't affect `Coin`'s own abilities. So `Coin<PLP>` CAN be stored in an object field (the `Coin` wrapper has `store`; `PLP` is only a phantom type param). `Balance<PLP>` CANNOT be used (Balance requires `T: store`). Use `Coin<PLP>` as the field type.

SOURCE-DERIVED caveat: the `Coin<T> has store` vs phantom T abilities is a Move standard-library property, not directly RPC-verified here. But `Coin` is a stdlib type; its abilities don't depend on phantom T's abilities.

### 4. Fee / Lockup / Min Constraints

- **Withdrawal rate limiter**: `RateLimiter{available, capacity, refill_rate_per_ms, enabled}` — DEPLOYED-VERIFIED: `enabled=false`, `capacity=0` on testnet. When enabled, `predict::withdraw` would check `available_withdrawal(&predict, &clock)` against the PLP-equivalent DUSDC value; excess would abort. NAV floor implication: if limiter is enabled in production, redemption may be temporarily blocked.
- **No epoch lock or minimum deposit** found in any module (`treasury_config`, `rate_limiter`, `vault`). No lockup period struct detected.
- **No fee on `supply`/`withdraw`**: No fee struct or fee deduction visible in the `predict` module function list. The LP yield is captured via the option spread (traders pay premium → pool earns).
- **Conservative NAV floor**: use `(vault.balance - total_max_payout) / plp_supply` to conservatively floor PLP value (worst case all options pay out at max).

### 5. Args Beyond `&mut Predict` + coin + `&Clock`

`supply` and `withdraw` need ONLY: `&mut Predict` + coin/plp + `&Clock` + `ctx`. No registry, no oracle, no cap, no `PredictManager`. FULLY PERMISSIONLESS from vault context.

### Summary Table (LP Leg)

| Item | Value | Confidence |
|------|-------|------------|
| PLP value reader | `vault.balance / treasury_cap.total_supply` (read from `&Predict` fields) | DEPLOYED-VERIFIED |
| Needs `&OracleSVI` for PLP NAV | NO | DEPLOYED-VERIFIED |
| `supply` is permissionless | YES (Public, no cap) | DEPLOYED-VERIFIED |
| `withdraw` is permissionless | YES (Public, no cap) | DEPLOYED-VERIFIED |
| PLP full type | `0xf5ea...5138::plp::PLP` | DEPLOYED-VERIFIED |
| PLP abilities | `['Drop']` only — use `Coin<PLP>` not `Balance<PLP>` | DEPLOYED-VERIFIED |
| Withdrawal limiter active | NO (disabled, capacity=0 on testnet) | DEPLOYED-VERIFIED |
| Fee on supply/withdraw | NONE detected | DEPLOYED-VERIFIED |
| Epoch lock / min deposit | NONE detected | DEPLOYED-VERIFIED |
| Args for supply/withdraw | `(&mut Predict, Coin<T>, &Clock, ctx)` only | DEPLOYED-VERIFIED |
| Live PLP/DUSDC ratio | ~1.003266 naive / ~1.000072 conservative | DEPLOYED-VERIFIED (2026-06-21) |

---

## Plan 2b §0b ADDENDUM-2 — on-chain PLP supply accessor

_Verified 2026-06-21 via `sui_getNormalizedMoveModulesByPackage` against live testnet bytecode._
_Package: `0xf5ea2b3749c65d6e56507cc35388719aadb28f9cab873696a2f8687f5c785138`_

### Hard Answer: NO direct on-chain PLP-supply getter from `&Predict`

There is **NO public function** in the deployed `predict`, `vault`, or `plp` modules that takes `&Predict` (or `&Vault`) and returns the PLP total supply as a `u64`.

### What IS reachable from bytecode (DEPLOYED-VERIFIED)

**`vault` module public functions (all take `&Vault`):**

| Function | Signature | Returns |
|----------|-----------|---------|
| `vault::balance` | `(&Vault) -> u64` | Raw DUSDC balance in pool |
| `vault::vault_value` | `(&Vault) -> u64` | Pool value net of MtM |
| `vault::total_max_payout` | `(&Vault) -> u64` | Worst-case option payout owed |
| `vault::total_mtm` | `(&Vault) -> u64` | Current mark-to-market of open positions |
| `vault::asset_balance<T>` | `(&Vault) -> u64` | Asset balance by type param |

All five take `&Vault` NOT `&Predict`. **There is no public `vault()` accessor on `Predict` returning `&Vault`** — the `predict` module's public functions return ONLY: `Coin<PLP>` (from `supply`), `Coin<T>` (from `withdraw`), and `u64` (from `available_withdrawal`, `base_spread`, `min_spread`, `utilization_multiplier`, `max_total_exposure_pct`, `accepted_quotes`, `ask_bounds`, `get_trade_amounts`, `get_range_trade_amounts`, `trading_paused`). None return `&Vault`.

**`plp` module:** zero public functions, only the `PLP` OTW struct with `Drop` ability.

**`predict` module:** no PLP-supply getter of any kind.

### The indirect path: `coin::total_supply(&TreasuryCap<PLP>): u64`

The Sui framework's `0x2::coin` module exposes:

```move
// DEPLOYED-VERIFIED (sui framework coin module)
public fun total_supply<T>(cap: &TreasuryCap<T>): u64
```

`Predict` holds a `treasury_cap: TreasuryCap<PLP>` field. However:

- This field is **private** to the `predict` module (Move struct fields are always module-private).
- No public getter exposing `&TreasuryCap<PLP>` exists in the `predict` module.
- Therefore, `coin::total_supply` **cannot be called from an external module** on the PLP treasury cap.

### Conclusion: On-chain NAV computation is blocked

An external Move module computing `plp_amount * (vault_balance - total_max_payout) / plp_total_supply` cannot call any on-chain function to obtain `plp_total_supply` from `&Predict`. The formula requires:

1. `vault::balance(&vault)` — blocked: no `&Vault` accessor on `Predict`
2. `vault::total_max_payout(&vault)` — same blockage
3. `coin::total_supply(&treasury_cap)` — blocked: treasury_cap field is private

All three inputs are structurally inaccessible from outside the `predict` package.

### Alternatives for NAV valuation

| Method | Feasibility | Notes |
|--------|-------------|-------|
| **Off-chain RPC** (`sui_getObject` on Predict shared obj) | FULLY FEASIBLE | Parse `content.vault.balance`, `content.vault.total_max_payout`, `content.treasury_cap.total_supply.value` directly from JSON — no PTB needed |
| **`dev_inspect` PTB** calling internal fns | Only within same package | Cannot be used by Gyre's module |
| **Oracle/price-feed** publishing PLP/DUSDC ratio | Feasible if Predict protocol publishes one | None detected in deployed package |
| **Hardcode PLP_TOTAL_SUPPLY** | RISKY — changes every supply/withdraw | Not viable for dynamic NAV |
| **Use `supply::value` from a `Supply<PLP>` ref** | Not reachable — `TreasuryCap` is private | Same blockage as `coin::total_supply` |

**Recommended for Gyre**: NAV computation is done **off-chain** (TypeScript): read Predict shared object, compute ratio, pass as a parameter to the on-chain PTB if needed. For the iron_bank leg, this is already the approach — confirmed valid.

### Exact call paths (for reference)

From `&Predict` → values needed:

```
// These do NOT exist as callable fns from outside the predict package:
predict.vault.balance          // field access — private
predict.vault.total_max_payout // field access — private
predict.treasury_cap.total_supply.value  // field access — private

// What external modules CAN call:
// NONE that return vault or plp supply data
```

---

# Plan 2b — Predict LP-supply leg — EXECUTED (2026-06-22, branch `plan-2b-predict`)

**What shipped (trustless Predict LP-yield leg, NOT directional):** `triloop::predict_adapter` (SOLE predict import site; holds vault `Coin<PLP>` in `PlpKey()` df, pins `Predict` id via `PredictKey()`, keeper `Mark{value,ts_ms}` in `MarkKey()`; `assert_predict`→EWrongPredict on every supply/withdraw; one-time install) + `triloop::predict` (AdminCap install, LP deposit/withdraw priced off the mark, StrategistCap `supply_to_predict`/`withdraw_from_predict`/`update_mark`, events PredictSupplied/Withdrawn/MarkUpdated) + `triloop::nav` pure `mark_within_bound`/`mark_fresh` + consts (MARK_CAP_BPS=10500, MAX_MARK_AGE_MS=3_600_000) + vault glue (3-arg `current_nav_with(ironbank,predict)`, `take_sleeve`/`return_sleeve`, `assert_version`) + `move/predict_iface` stub (separate pkg, addr `0xf5ea…5138`). Errors 20 EWrongPredict / 21 EStaleMark / 22 EMarkTooHigh / 23 ELegConflict. **62/62 unit tests.**

**PIVOT — §0b gate redirected the whole plan.** Original directional design (`expiry_market::mint`) was built on the stale `deepbookv3 main` ABI. Live-RPC verification (commits ba91b51/f42a457/67f549d; full detail above in "Plan 2b §0b") proved the DEPLOYED testnet predict (`0xf5ea2b37…5138`, shared `Predict` `0xc8736204…028a`) is a DIFFERENT architecture: an AMM LP vault, custody **M1** (PredictManager key-only, no cap delegation). Per user (Hybrid branch): **2b = trustless `predict::supply<DUSDC>→Coin<PLP>` LP leg; directional/M1 trading → Plan 2c with the margin leg.**

**NAV KEYSTONE — keeper-pushed bounded mark (no on-chain reader exists).** None of `vault.balance`/`total_max_payout`/`plp_total_supply` is readable on-chain from `&Predict`, so iron_bank's exact-on-chain-NAV trick is impossible. Instead a StrategistCap `update_mark` pushes a conservative value, made safe by 3 rails: (1) UPPER BOUND `value ≤ held_plp×1.05` enforced on-chain (`held_plp`=`coin::value` of df PLP) → no inflation-drain; (2) STALENESS ASYMMETRY — deposit asserts fresh (EStaleMark, ≤1h), withdraw uses the mark as a conservative floor with NO freshness assert (old floor only under-pays withdrawer → safe for remaining LPs + LPs always exit); (3) **funds stay trustless** — `predict::supply`/`withdraw` permissionless, so a dead/evil keeper can't trap/steal (anyone redeems PLP→DUSDC). Keeper is a bounded liveness/accuracy dependency, never custody.

**Review (opus chain move-code-quality→sui-security-guard→sui-red-team):** 0 Critical, 2 Important FIXED (`b431327`), 6 red-team vectors — V1 inflated-mark drain DEFENDED, V2 stale-deposit dilution DEFENDED, V3 withdraw stale-high DEFENDED (custody; bounded LP-dilution by design), V4 df-forgery DEFENDED, V6 gating DEFENDED, V5 both-legs NAV undercount EXPLOITABLE→FIXED.
- **FIX V5 — one-leg-per-vault at install** (`ELegConflict=23`): `predict::install_predict` aborts if iron_bank cap present; `ironbank::install_supplier_cap` aborts if predict installed. A vault holds AT MOST ONE leg this slice; **Plan 2c must replace this with a unified multi-leg `current_nav` reading both legs** (then relax the fence).
- **FIX S1 — version gate**: `vault::assert_version` added; `update_mark` was the only state-mutating public path skipping the version gate — now gated.

**KEY RISK — e2e NOT run on-chain (external blocker, NOT a code defect).** Task 6 testnet publish is BLOCKED by Sui-rev skew: testnet upgraded to framework v52 (`718ae563`); `deepbook_margin@margin-testnet` (the iron_bank leg's dep) still pins old rev `041c5f2b`; triloop source uses `df::exists` (v52-only, vs old `df::exists_`) so it can't compile at the old rev, and old-rev bytecode is rejected by live v52. Confirmed unfixable our side (spike task-6b) — needs MystenLabs to rebuild `margin-testnet` @ v52. iron_bank's OWN e2e (`79a800c`) was proven BEFORE the upgrade so that linkage stands; the **predict stub↔deployed linkage is unproven on-chain** (the e2e script `scripts/e2e/predict-roundtrip.sh` is written + committed, ready to run once upstream moves). RESIDUAL RISK same shape as 2a's "stub ABI must match real pkg — only e2e confirms," but here the e2e can't yet run.

**Carry-forwards → Plan 2c:** unified multi-leg NAV (remove the one-leg fence); directional Predict (`predict::mint`/`mint_range`, M1 keeper-EOA); margin leg + real `record_and_check` refs; governance-tunable MARK_CAP_BPS/MAX_MARK_AGE_MS; re-run the predict e2e once `margin-testnet` is rebuilt @ v52.

---

# Plan 2c — Slice A — Unified multi-leg NAV — EXECUTED (2026-06-22, branch `plan-sliceA-unified-nav`)

**Purpose:** Replace the one-leg-per-vault fence (ELegConflict=23) with a unified multi-leg NAV that reads both iron_bank and predict legs simultaneously. Introduce governance-tunable risk limits (max_leverage_bps, ltv_limit_bps) snapshotted at loop open so mid-run governance changes can't retroactively affect in-flight positions.

**Modules touched:**
- `triloop::lp` — NEW: unified LP entry point (`deposit`, `withdraw`) replacing per-leg wrappers; build+e2e-only (imports DeepBook/margin/predict external types; no unit-testable path without live packages)
- `triloop::vault` — added `max_leverage_bps`/`ltv_limit_bps` fields to `Vault` struct; `create` gains 2 new params; `set_risk_limits` (StrategistCap); `current_nav_with` callsite annotated with named-arg comments (`/* payoff_floor */ 0` and `/* margin_debt */ 0`)
- `triloop::positions` — `record_and_check` reads snapshotted limits from `LoopPosition`; `finalize_loop` calls `bump_epoch`; removed per-leg wrapper fns
- `triloop::ironbank` — updated to call unified `current_nav_with`
- `triloop::predict` — updated to call unified `current_nav_with`
- `triloop::errors` — added `EInvalidLimit=24`; removed `ELegConflict=23`

**Chain constraints:**

**F1 — Testnet: redeploy-fresh, NO in-place upgrade.** The `Vault` struct gained 2 fields (`max_leverage_bps`, `ltv_limit_bps`). On Sui, published key-structs (structs with `key` ability) cannot have their field set changed via `upgrade` — the upgrade validator rejects it. This package was testnet-only and `margin-testnet` was never published successfully due to the Sui v52 external blocker (Plan 2b Task 6b), so there is no live state to migrate. Deployment path = `sui client publish` (fresh publish) + re-create vaults. `df::remove` / df-migrate approach deferred to mainnet-hardening phase.

**F7 — NAV callsite comments.** `nav::live_nav` positional zeros now annotated: `/* payoff_floor */ 0` (directional predict leg, Slice C) and `/* margin_debt */ 0` (margin leg, Slice B). Values unchanged.

**F8 — Epoch-reader audit.** `grep -rn "\.epoch\|epoch(" sources/` result:
- `positions.move:51` — ONLY `==` comparison: `assert!(pos.epoch == vault::epoch(vault), ...)` in `record_and_check`. Correct and intentional.
- `positions.move:31`, `ironbank.move:58/78`, `predict.move:28/42/57` — all read-only stamps at open (`let epoch = vault::epoch(vault)`). No other equality comparisons.
- `vault.move:88` — accessor; `vault.move:113` — increment in `bump_epoch`; `vault.move:256` — test helper.
- **Conclusion:** epoch gating is sound. No rogue comparisons found.

**Risk limits — CF-5 disposition (FIXED + hardened):**
- Limits stored in `Vault` (governance-settable via `set_risk_limits`); must satisfy 0 < x ≤ 10_000 or abort EInvalidLimit=24.
- At `open_loop_begin`, limits are **snapshotted into `LoopPosition`** so governance changes mid-position are harmless.
- `record_and_check` validates the position against the snapshotted values (not live vault values).

**Epoch bump — CF-1 disposition (FIXED):**
- `finalize_loop` now calls `vault::bump_epoch` so every completed loop advances the epoch monotonically.
- `positions::record_and_check` epoch-check is now live (was previously inert).

**CF-3 / CF-4 → Slice B** (margin leg partial-unwind / forced liquidation). **CF-2 → P3** (governance timelock).

**Test results:** 71/71 unit tests pass. Build clean (only pre-existing deprecated-usage linter warnings on external stubs).

**Known residual risks:**
- `triloop::lp` is e2e-only; the full leg-read path (deposit/withdraw touching live DeepBook + margin + predict packages) is unproven on-chain until `margin-testnet` is rebuilt at Sui v52 (external MystenLabs blocker, unchanged from Plan 2b).
- Multi-leg NAV math is unit-proven at the vault primitive level (`nav_tests`, `share_tests`, `vault_tests`).
- Unified `current_nav_with` calling both legs simultaneously is proven in unit tests but the combined on-chain path awaits the same v52 rebuild.
