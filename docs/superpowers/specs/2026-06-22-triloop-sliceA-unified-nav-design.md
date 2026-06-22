# Slice A — Unified multi-leg NAV (design)

_2026-06-22. Refines the Plan 2c umbrella (`docs/superpowers/specs/2026-06-22-triloop-plan2c-design.md` §3). Trustless refactor; no new external dep. sui-architect-reviewed (F1–F8 folded)._

## 0. Goal & scope

One LP-facing deposit/withdraw path that prices off **all installed legs simultaneously**, replacing the one-leg-per-vault fence that was masking a NAV-undercount bug. Turn `epoch` from inert to live (replay defense, CF-1). Make risk limits a vault property snapshotted at loop-open instead of a strategist-passed param (CF-5).

**Topology decision (locked):** the only product vault is a single **DBUSDC-denominated** vault running iron_bank + predict (+ margin in Slice B), all over `Quote = DBUSDC`. Standalone predict-only / non-DBUSDC vaults are NOT a deployment target (they were 2b build/test artifacts). This lets the unified LP entry always take a shared `&MarginPool<Q>` at zero cost.

**Out of scope:** the margin leg itself (Slice B), directional predict (Slice C), df-based governance/timelock (mainnet-hardening). Margin only reserves its NAV slot here.

## 1. Remove the one-leg fence (F2 — atomic)

Delete, in a **single published version** (never split across upgrades, or both legs run with mutual zeroing):
- the install asserts at `ironbank.move:28` and `predict.move:23`;
- `errors.move` `ELegConflict = 23` const + `leg_conflict()` helper (dead after this);
- the per-leg `deposit`/`withdraw` wrappers + their `read_value`/`read_fresh_mark` helpers in `ironbank.move` / `predict.move` (logic relocates to `triloop::lp`).

A vault may now install iron_bank + predict simultaneously.

## 2. New module `triloop::lp` — sole LP entry (F3, F6)

```move
public fun deposit<Q, S>(
    vault: &mut Vault<Q, S>, payment: Coin<Q>,
    pool: &MarginPool<Q>, clock: &Clock, ctx: &mut TxContext,
): Coin<SHARE>

public fun withdraw<Q, S>(
    vault: &mut Vault<Q, S>, shares: Coin<SHARE>,
    pool: &MarginPool<Q>, clock: &Clock, ctx: &mut TxContext,
): Coin<Q>
```

Reads **every** leg, then calls the existing `vault::deposit` / `vault::withdraw` (which already thread `(ironbank_value, predict_value)` — no vault-layer change):
- `ib` = iron_bank exact value via `ironbank_adapter::supply_value(uid, pool, clock)`; `0` when no cap installed.
- `pv` = predict df-mark via `predict_adapter::read_mark(uid)`; on **deposit**, if `predict_adapter::has_plp(uid)` then `assert!(nav::mark_fresh(ts, now), EStaleMark)` (a stale/high mark must not let a depositor dilute LPs); on **withdraw**, used as a conservative floor (no freshness assert — an old floor only under-pays the withdrawer).

**Constraints (sui-architect):**
- **F3:** `pool: &MarginPool<Q>` is **immutable** (`&`, never `&mut`) → concurrent LP deposits parallelize through consensus. `supply_value` is a pure getter. The pool ref is **always required**; when the iron_bank leg is dormant the value is just `0` (signature does not lie via `Option`).
- **F6:** `lp` is **orchestration-only, zero arithmetic**. All testable logic stays in pure modules: NAV/share math in `nav.move`, freshness predicate `nav::mark_fresh`, conservative pricing in `vault`. `lp` imports both adapters + `nav` → it is **build + e2e only**, like the modules it replaces; that is acceptable precisely because it holds no logic to unit-test.

`ironbank.move` / `predict.move` keep `install_*`, StrategistCap rebalance (`supply_to_pool`/`withdraw_from_pool`, `supply_to_predict`/`withdraw_from_predict`), and `predict::update_mark`.

## 3. epoch-bump — CF-1 (F4, F8)

- New `vault::bump_epoch<Q,S>(&mut Vault)` — `public(package)`, increments `epoch`.
- `positions::finalize_loop` does `record_and_check(...)` → `end_loop` → `bump_epoch`, **in that order** (bump strictly after the potato is consumed).
- Effect: a stale `LoopPosition{epoch:N}` re-submitted after finalize aborts at the existing `EEpochMismatch=6` assert in `record_and_check`. The hot-potato has no abilities → non-duplicable → exactly one finalize per loop → no replay.
- **F4 invariant:** `bump_epoch` MUST be reachable **only** from `finalize_loop`. If any other path (admin, `start_loop`, attacker-triggerable) can bump between `open_loop_begin` (stamps epoch N) and `finalize_loop`, the in-flight position bricks (funds locked mid-loop, DoS). Enforced by `public(package)` + a grep-verified single caller + a test.
- **F8:** grep every reader of `vault.epoch` / `pos.epoch`; confirm `record_and_check`'s `==` is the only epoch comparison and `open_loop_begin` stamps the current epoch. (Off-chain indexers keying by epoch now see it advance — note for P3 keeper/frontend.)

## 4. Risk limits — CF-5, snapshot-at-open (F5)

Risk limits become a vault property, snapshotted into the loop at open so neither the strategist nor a mid-loop AdminCap change can move the gate.

- **Vault struct gains** `max_leverage_bps: u64`, `ltv_limit_bps: u64`. Set at `create` (gains 2 params) and via `set_risk_limits(_: &AdminCap, vault, max_leverage_bps, ltv_limit_bps)`.
- **`set_risk_limits` validates** (footgun guard): `assert!(ltv_limit_bps <= 10_000 && max_leverage_bps >= 10_000 && max_leverage_bps <= MAX_LEVERAGE_CEIL, EInvalidLimit)`. New error code `EInvalidLimit` (distinct failure mode → Rule-9). `MAX_LEVERAGE_CEIL` = a sane const (e.g. 100_000 bps = 10×).
- **`LoopPosition` gains** `max_leverage_bps: u64`, `ltv_limit_bps: u64` (no abilities → free to add). `open_loop_begin` stamps them from the vault's current fields.
- **`record_and_check` / `finalize_loop` DROP** the `max_leverage_bps` / `ltv_limit_bps` params; `record_and_check` reads them from `pos` and calls `ltv::assert_within_bounds(collateral, borrowed, payoff_floor, pos.max_leverage_bps, pos.ltv_limit_bps)`.
- Result: strategist cannot pass a permissive limit (no param); AdminCap loosening limits between open and finalize does not affect an already-open loop (the gate is the rule in force at open). CF-5 closed.

## 5. NAV correctness audit (F7)

- `vault::current_nav_with` already calls `nav::live_nav(idle, ib, 0, pv, 0)`. The two zeros are intentional placeholders: 3rd = `payoff_floor` (directional predict, Slice C — LP-supply uses the mark `pv` directly), 5th = `margin_debt` (Slice B). Add named-arg comments at the callsite (`/*payoff_floor*/ 0`, `/*margin_debt*/ 0`) so they read as reserved slots, not latent "zero the other leg" bugs. (Optional refactor to a `LegValues` struct deferred — not needed for A.)
- Conservative form unchanged: sum assets, subtract debt, saturate at 0.

## 6. Error codes

- **Remove** `ELegConflict=23` (const + helper + usage).
- **Add** `EInvalidLimit` (next free code; for `set_risk_limits` validation).
- Reuse: `EEpochMismatch=6` (now live), `ELeverageExceeded=2` / `ELtvExceeded=3` (limit gate), `EStaleMark` (deposit freshness), `EVaultMismatch=9`, `EPredictManagerMismatch=10`.

## 7. Testing

`lp.move` is e2e-only (imports external types), but **the key risk — multi-leg NAV undercount/double-count — is unit-testable** because it lives in `vault`/`nav` primitive interfaces.

New unit tests:
- **(a) multi-leg NAV** (`vault_tests`/`nav_tests`): both legs funded → `current_nav_with(v, ib, pv) == idle + ib + pv` (no undercount, the F2 regression); single leg → other contributes 0; same leg not summed twice (double-count guard). deposit/withdraw priced off two-leg NAV → no dilution.
- **(b) epoch replay** (`positions_tests`): epoch-N potato finalized once bumps to N+1; a second `record_and_check` against the consumed/stale epoch aborts `EEpochMismatch=6`. Plus F4: confirm no caller other than `finalize_loop` can `bump_epoch` (compile-surface check).
- **(c) limit bounds** (`positions_tests`): `open_loop_begin` snapshots vault limits into the potato; actual leverage > snapshotted max → `ELeverageExceeded`; changing vault limits via `set_risk_limits` AFTER open does not change the gate for the open loop (snapshot semantics); `set_risk_limits` with `ltv_limit_bps > 10_000` → `EInvalidLimit`.

**Signature-change blast radius (update existing tests):**
- `record_and_check` / `finalize_loop` lose 2 params → all `positions_tests` callsites updated to set limits via `create`/`set_risk_limits` instead.
- `vault::create` gains 2 params → all `create` callsites (tests + any glue) updated.

Exit = all existing 62 unit tests green (after signature updates) + new (a)/(b)/(c) green; `sui move build` clean.

## 8. Deployment note (F1)

Adding fields to the `Vault` struct is a **breaking upgrade on Sui** (published `key` structs cannot change their field set). This project is testnet-only and 2b never published (external Sui-rev blocker), so the path is **redeploy fresh + re-create vaults** — there is NO in-place upgrade of existing on-chain vaults for Slice A. A df-based, version-gated `migrate` is the mainnet-hardening alternative, deferred. State this in `move-notes.md` on completion.

## 9. Carry-forward disposition

- **CF-1** (epoch bump) → FIXED (§3).
- **CF-5** (limit bounds vs vault max) → FIXED, hardened to snapshot-at-open (§4).
- **CF-3** (real `&MarginManager` refs) → Slice B.
- **CF-4** (`&Clock` staleness on margin) → Slice B.
- **CF-2** (Settling/upside crystallization) → P3.
