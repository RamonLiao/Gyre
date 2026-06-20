# DESIGN — Plan 2a: iron_bank leg (adapter pattern)

**Date**: 2026-06-20
**Status**: Design approved (brainstorming) → next: `writing-plans`
**Parent design**: `docs/superpowers/specs/2026-06-18-deepbook-btc-vault-design.md` (DeepBook BTC Vault). This slice = design §6 build-phase P1's *first* leg (iron_bank only; Predict deferred to 2b, margin to 2c).
**Builds on**: Plan 1 (pure core), Plan 1b (`vault`/`share`), Plan 1c (`positions` hot-potato). 49/49 tests on `main`.
**Network**: Sui testnet only.

---

## 0. Decisions locked in brainstorming

- **External-dependency strategy = Adapter pattern (choice A).** A thin `triloop::ironbank_adapter` module is the *only* place that imports the external margin package. The pure core (`ltv`/`fees`/`nav`/share math) stays dependency-free and unit-testable with mock coins. Dependency risk is isolated to the thin adapter, validated by build + TS e2e.
- **First leg = iron_bank (choice A).** Simplest, fully trustless, no proof model, no read-only-ref invariant. Treads the dep + adapter + e2e pipeline at lowest cost; margin/Predict reuse the pattern.
- **Type strategy = vault stays generic; `Quote` pinned to DBUSDC at the call/deploy site (choice A).** Adapter functions are generic over `Quote`; `margin_pool` coin type aligned at the call site (compile-time guaranteed). No `Vault` layout change for type. Keeps design §7 future-proofing; first real DBUSDC instantiation. Resolves Plan 1b CF-1.
- **NAV reads iron_bank value EXACT and DIRECTLY from the real object.** `deposit`/`withdraw` take `&MarginPool<Quote>` and read `supply_value` themselves via the Vault's `SupplierCap`. **Rationale (security, deterministic — not a preference):**
  - A caller-supplied `ironbank_value: u64` into permissionless `deposit` is forgeable — a depositor would report a low value to over-issue themselves shares (CF-3: never trust self-reported). Rejected.
  - A keeper-refreshed *cached* value introduces a staleness window: a stale-low cache understates NAV at `deposit` time → over-issues shares → dilutes existing LPs (wrong direction). Rejected.
  - Reading directly from the real `&MarginPool` shared object is unforgeable (object IDs are runtime-validated) and exact → fair pricing, no staleness window. **Chosen.**
  - Cost: `deposit`/`withdraw` signatures gain a `&MarginPool<Quote>` (and `&Clock` if accrual requires it); PTBs and tests updated. The pure `live_nav` stays unit-tested; only the "read value and plug in" glue is e2e-tested — consistent with the adapter test boundary.
- **iron_bank value is EXACT, not floored.** The floor-conservatism (intentional lower bound) applies only to the Predict leg; its deposit-direction dilution analysis is deferred to slice 2b. iron_bank supply value (principal + accrued) is read exact → NAV fair, no direction hazard in this slice.

---

## 0b. BLOCKING verification gate (writing-plans Task 0)

**Before any code, verify against the pinned testnet margin package (`sui-decompile` / on-chain):**

1. **🔴 `SupplierCap` abilities — does it have `store`?** The entire "Vault holds `supplier_cap`" design (§3) requires `SupplierCap has store` so it can live in a struct field. Parent design §1.3 establishes a custody wall: `MarginManager` is `key`-only and **cannot** be wrapped. Parent §3 *assumes* `SupplierCap` has `store` but never verified it. **If `SupplierCap` is `key`-only, the trustless iron_bank leg as designed is impossible and must be reworked** (e.g. cap held by an admin/strategist EOA driving supply in a PTB, losing in-Vault custody). This is the first thing to confirm — everything downstream depends on it.
2. Exact external fn names/signatures, `MarginPool` type path, margin package git rev, and whether `&Clock` is required for accrual (§2).
3. **DeepBook + margin must be EXPLICIT `Move.toml` deps** (SUI v1.47+: DeepBook is no longer implicit). `margin_pool` likely transitively needs DeepBook core. Plan 1 made the *framework* implicit and removed the explicit `Sui` dep — this leg goes the other way and adds explicit external deps.

---

## 1. Scope (single slice)

Wire the **iron_bank lending leg + adapter + real external dependency + e2e test pipeline** as the first of three legs.

**In scope:**
- idle DBUSDC → `margin_pool::supply` (earn lender interest); `withdraw` back to idle.
- Exact iron_bank `supply_value` included in `live_nav`.
- Vault holds `SupplierCap`.
- Generic `Quote` pinned to DBUSDC at deploy/call site.

**Out of scope (later slices):** margin leg + `record_and_check` real types (2c), Predict leg + floor (2b), keeper TS script + frontend (P3), epoch bump, `&Clock` staleness window on the loop, limit bounds-validation.

---

## 2. New module `triloop::ironbank_adapter` (thin isolation layer)

The single import site for the external margin package. Three functions, all generic over `Quote`:

- `supply<Quote>(cap: &SupplierCap, pool: &mut MarginPool<Quote>, funds: Balance<Quote>, clock: &Clock, ctx)` → calls `margin_pool::supply`.
- `withdraw<Quote>(cap: &SupplierCap, pool: &mut MarginPool<Quote>, amount: u64, clock: &Clock, ctx): Balance<Quote>`.
- `supply_value<Quote>(cap: &SupplierCap, pool: &MarginPool<Quote>, clock: &Clock): u64` — principal + accrued, for NAV.

All three are `public` (or `public(package)`) — **never `entry`** (Protocol 124: non-public entry functions cannot have hot-potato-entangled arguments; keeping the adapter non-entry stays compatible with the 2c margin-loop potato path and avoids the entry signature-check change).

> ⚠️ **Verification gate (implementation):** the exact external function names/signatures, the `MarginPool` type path, the margin package git rev, and whether `&Clock` is required for accrual MUST be verified against the *pinned* testnet margin package (`sui-deepbook` skill / `sui-decompile` / on-chain) — see §0b. DeepBook + margin are added as **explicit** `Move.toml` deps. This spec fixes intent, not signatures. Re-pin all IDs per parent design §9 (testnet redeploys).
>
> ⚠️ **Test boundary (Rule 12, fail loud):** the adapter touches real external types and is **NOT Move-unit-testable**. It is validated only by `sui move build` + a TS e2e script on testnet. The plan and notes must state this explicitly — do not claim adapter unit coverage.

---

## 3. `triloop::vault` changes

- **New field** `supplier_cap: Option<SupplierCap>` (requires `SupplierCap has store` — see §0b #1). `create` signature unchanged; an admin function `install_supplier_cap(_: &AdminCap, vault, cap)` installs it post-create (cap minted separately). **One-time install: assert `option::is_none` (abort `ECapAlreadyInstalled` if already set)** — no silent cap replacement. Avoids `create` churn; no migration (not yet deployed). Resolves Plan 1b CF-2.
- **`public(package)` surface for the adapter** (mirrors the Plan 1c loop-state pattern — private state, package functions):
  - `take_idle<Q,S>(vault: &mut Vault<Q,S>, amount: u64): Balance<Q>`
  - `return_idle<Q,S>(vault: &mut Vault<Q,S>, funds: Balance<Q>)`
  - `borrow_supplier_cap<Q,S>(vault: &Vault<Q,S>): &SupplierCap` (aborts if `Option` empty)
- **`deposit` / `withdraw`** gain `&MarginPool<Quote>` (+ `&Clock` if accrual needs it); internal `current_nav` reads exact `supply_value` and feeds the pure `live_nav`.
- **iron_bank supply/withdraw entry** = design §4 rebalance flow: **StrategistCap-gated**, performed in **Idle** state, does **not** touch `LoopPosition`/`InLoop` (that is the margin loop, slice 2c).
- **Events:** emit `SupplyExecuted` / `WithdrawExecuted { vault_id, amount, supply_value_after, epoch }` on each rebalance, so the keeper TS script (P3) and any indexer can track the iron_bank position off-chain. (SUI best practice: state changes emit events.)

---

## 4. NAV / fairness

```
live_nav = idle_dbusdc + ironbank_supply_value(exact, via SupplierCap + &MarginPool)
// predict sleeve, keeper_reserve, insurance_fund still NAV-excluded (later legs)
```

iron_bank value is exact (not floored) → fair pricing, no staleness dilution window. Dead-shares + round-down unchanged. Partially closes **Plan 1 CF-2** (NAV is now position-derived for the iron_bank leg; Predict/margin NAV legs still open — re-run the inflation analysis when each lands).

---

## 5. Testing

- **Unit (mock coins, dep-free):**
  - vault `take_idle`/`return_idle` accounting (idle balance conserved across move-out/move-in).
  - `current_nav` includes the supply value → share math (`live_nav` already unit-tested in Plan 1).
  - State gating: supply/withdraw abort when not Idle.
  - Cap auth: abort when `supplier_cap` Option empty; abort without `StrategistCap`.
- **Monkey:** supply > idle; withdraw > supplied; amount at u64 extremes; supply before `install_supplier_cap`.
- **Adapter:** e2e-only — `sui move build` clean + TS testnet script (supply → read value → withdraw round-trip). Explicitly flagged as not unit-covered.

---

## 6. Carry-forward status

- **Closed:** Plan 1b CF-1 (generics → choice A, first DBUSDC instantiation); Plan 1b CF-2 (`supplier_cap` field added); Plan 1 CF-2 *partial* (iron_bank NAV position-derived).
- **Still open (2b/2c/P3):** margin leg (2c), Predict leg + floor + deposit-direction analysis (2b), Plan 1c CF-1 (epoch bump), CF-3 (real `&MarginManager`/`&PredictPosition` in `record_and_check`), CF-4 (`&Clock` staleness window), CF-5 (limit bounds-validation).

---

## 7. Risks & honest disclosures

- **External dep tree:** adding the margin package to `Move.toml` pulls its full dependency tree; possible edition/framework conflict. Mitigated by isolating the import in `ironbank_adapter` and verifying `build` first.
- **iron_bank `withdraw` liquidity:** may abort if the pool is illiquid (utilization too high). MVP accepts; flagged. LP exit from *idle* is unaffected — only the idle→pool→idle rebalance can stall.
- **Adapter unit-untestable:** see §2/§5; coverage is build + e2e only.
- **M1 / Predict trust assumptions:** not touched in this slice.

---

## 8. References

- `docs/superpowers/specs/2026-06-18-deepbook-btc-vault-design.md` — parent design (custody, NAV keystone, on-chain IDs §9).
- `move-notes.md` — Plan 1/1b/1c carry-forwards.
- `docs/superpowers/plans/` — prior plans (move-core, vault-object, positions).
