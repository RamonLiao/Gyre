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
