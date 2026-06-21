# Plan 2c Design — Directional Predict + Margin leg + Unified multi-leg NAV

_Date: 2026-06-22 · Status: DESIGN (design-only; implementation deferred per user) · Track: 2-DeepBook-Predict / 03-three-protocol-margin-loop_

## 0. Context & relationship to prior work

- 2a (`iron_bank` leg) — **trustless** (vault holds `SupplierCap`), read-exact NAV, e2e-proven on testnet, merged.
- 2b (Predict **LP-supply** leg) — **trustless** (permissionless `predict::supply<DUSDC>→Coin<PLP>`), NAV via bounded keeper mark, merged; e2e BLOCKED on external testnet Sui-rev skew.
- 2c (this) — adds the two **M1 keeper-EOA-custody** legs (margin borrow side + directional Predict) and unifies NAV so a vault can run multiple legs at once.

**Capital-flow framing (LOCKED 2026-06-16, reconfirmed 2026-06-22): PARALLEL TOUCHES, not a recycled loop.** Testnet asset chain is broken (margin borrows `DBUSDC`, directional Predict settles `DUSDC`, no swap route). The product story is "one atomic PTB across 3 real Mysten testnet protocols", NOT "recycled capital loop". Each leg draws from its own funding source; legs do not hand assets to each other.

**Custody regression (must be surfaced).** 2a/2b legs are trustless because the vault custodies a `key,store` cap. Both 2c legs are M1: `PredictManager` and `MarginManager` are `key`-only (no `store`) → the vault cannot wrap or hold them → a keeper EOA owns them and can rug the standing position for its lifetime. This is a deliberate trust assumption, bounded (not eliminated) by the three-layer defense in §5.

## 1. Scope & slice boundary

Plan 2c is decomposed into **three independently-shippable slices**, each its own spec→plan→impl cycle. A is a prerequisite for B and C.

| Slice | Title | Trust model | Depends on |
|-------|-------|-------------|------------|
| **A** | Unified multi-leg NAV + epoch-bump | trustless refactor | — |
| **B** | Margin leg (borrow side) | M1 keeper-EOA | A |
| **C** | Directional Predict leg | M1 keeper-EOA | A |

This document is the **umbrella design** for all three. Each slice gets its own `writing-plans` pass when scheduled (new chat per Move conventions).

OUT of scope: keeper TS service, frontend (→ P3); restoring a true capital loop via a DBUSDC↔DUSDC swap (no route exists).

## 2. §0b BLOCKING gate (zero code, run BEFORE A/B/C plans)

Per the 2026-06-22 lesson ("verify the DEPLOYED package ABI, not the repo `main`"), each slice's plan is gated on a live-RPC verification task. Run against the live testnet packages and record results in `move-notes.md`.

1. **`MarginManager` shared-vs-owned (drives NAV source for B — see F1).** The gating question is **object ownership, NOT getter existence.** In a PTB you may only pass as input objects (a) **owned by the signer** or (b) **shared**. `deposit`/`withdraw` are called by **LPs**, so the LP-facing NAV path can only reference shared objects or df-stored marks. Inspect deployed margin pkg `0xd6a42f4d…` (`sui_getNormalizedMoveModulesByPackage` + `sui_getObject showOwner` on a live `MarginManager`):
   - **Shared object** (internal `owner` field, auth-gated) → LPs *can* reference it → margin NAV = **read-exact** in the LP path (closes CF-3 fully), IF a collateral/borrowed getter also exists.
   - **Address-owned by keeper** → LPs **cannot** reference it → margin LP-path NAV **MUST use the bounded keeper mark** (the §4.3 fallback becomes the *default*). Read-exact via `&MarginManager` is then only usable inside **keeper-driven txs** (`record_and_check`/`finalize_loop`) → CF-3 closes for the loop risk-gate only, NOT for LP NAV. Document loudly (Rule-12).
   Also confirm a collateral/borrowed getter (or value reader) exists at all.
2. **Directional Predict signatures + manager ownership (drives C — see F2).** Re-verify `predict::mint` / `mint_range` / `redeem` / `redeem_permissionless` signatures + `MarketKey`/`RangeKey` abilities against deployed pkg `0xf5ea…5138`. Confirm `PredictManager` ability set AND **shared-vs-owned**. **LOAD-BEARING for §5 layer-3:** verify `redeem_permissionless` does NOT require the keeper-owned `PredictManager` as a signer-owned input — if it does, a non-owner cannot actually call it and the "permissionless settle" custody layer collapses. (If `PredictManager` is shared, this is fine; if address-owned, confirm the settled-branch redeem takes it as a shared/`&` arg, not an owned input.)
3. **Re-pin all testnet IDs** (testnet redeploys) before any wiring.
4. **Framework-rev skew check** (per 2026-06-22 lesson): confirm the whole dep closure (margin + predict + deepbook) agrees on one Sui framework rev matching live testnet, BEFORE committing to a publish-time e2e as the verification gate. If still skewed (2b's blocker), document e2e as a known external blocker rather than a slice exit criterion.
5. **Transport (F4, P126):** JSON-RPC is deprecated (Quorum Driver off; hard-off 2026-07-31). Run §0b verification + e2e + the P3 keeper over **gRPC** (GA), not JSON-RPC.

**The gate output (shared-vs-owned) determines B's NAV design** (read-exact only if `MarginManager` is shared; else bounded mark). The spec below carries both branches.

## 3. Slice A — Unified multi-leg NAV

### 3.1 Goal
One `current_nav` that reads ALL installed legs simultaneously; remove the one-leg-per-vault fence; turn epoch from inert to live (replay defense).

### 3.2 Changes
- **Remove `ELegConflict=23` fence** at `ironbank.move:28` and `predict.move:23`. A vault may now install iron_bank + predict (+ margin) simultaneously.
- **`nav::live_nav`** already takes `(idle, ironbank_value, payoff_floor, predict_dusdc, margin_debt)`. Keep the conservative form (sum assets, subtract debt, saturate at 0). Audit that each arg is sourced independently and that NO leg's wrapper zeros another leg's value (the bug `b431327`'s fence was masking — see §3.4).
- **`vault::current_nav_with`** generalized to thread every installed leg's value. `deposit`/`withdraw` wrappers updated to read each installed leg's value instead of hardcoding the other legs to 0. **F3 constraint: the LP-path value sources may ONLY be shared objects (`&MarginPool`) or df-stored marks — NEVER owned-object refs.** Margin therefore contributes via a df-stored mark in the LP path (unless §0b proves `MarginManager` is shared). This keeps `deposit`/`withdraw` callable by any LP (fair any-time entry/exit) and prevents accidentally requiring a keeper-owned input.
- **epoch-bump (CF-1 fix):** `positions::finalize_loop` does `vault::end_loop` AND increments `vault.epoch`. After bump, `record_and_check`'s epoch provenance assert (`EEpochMismatch=6`) becomes live — a stale `LoopPosition` from a prior epoch now aborts. Add a test that a replayed potato from epoch N fails at epoch N+1.

### 3.3 CF-5 (limit bounds) — folded into A
`record_and_check` currently takes `max_leverage_bps` / `ltv_limit_bps` as free params. A adds vault-configured hard maximums (governance/AdminCap-set, stored in df or struct) and asserts the passed limits don't exceed them. Prevents a strategist from passing a permissive limit to bypass the risk gate.

### 3.4 Risk — multi-leg NAV correctness (the reason the fence existed)
The one-leg fence was added in `b431327` because each leg's deposit/withdraw wrapper assumed the other leg flat (iron_bank passed `predict_value=0`, predict passed `ironbank_value=0`), so running both would undercount NAV. A MUST replace that with a wrapper that reads every installed leg, and unit tests MUST cover: (a) both legs installed + funded → NAV = sum, no undercount; (b) one leg installed → other contributes 0 correctly; (c) double-count guard (same leg not summed twice).

### 3.5 A exit criteria
- Fence removed; multi-leg vault deposit/withdraw priced off true summed NAV.
- epoch bumps on finalize; stale-potato replay test passes.
- Limit-bounds test: strategist-passed limit > vault max → abort.
- All existing 62 unit tests green + new multi-leg/epoch/limit tests.

## 4. Slice B — Margin leg (M1 keeper-EOA)

### 4.1 Components (follow iron_bank adapter pattern)
- **`triloop::margin_adapter`** — SOLE import site for the external margin pkg's directional/borrow types (`MarginManager`, `MarginRegistry`, pool types). df keys pin the manager ID + pool ID (anti-bait-and-switch, like `PoolKey`). `public(package)` only, never `entry`.
- **`triloop::margin`** — business layer: StrategistCap-gated open/borrow/repay/close, NAV-aware deposit/withdraw threading, events.

### 4.2 record_and_check fed real refs (CF-3 fix — THE keystone of B)
`record_and_check` / `finalize_loop` run in **keeper-driven txs**, so the keeper-owned `&MarginManager` IS a valid input there (regardless of shared-vs-owned). They are called with a real `&MarginManager` ref (by-reference; no `store` needed). The adapter derives `collateral` / `borrowed` **on-chain** from the manager — NEVER from strategist self-reported primitives. The `LoopPosition` hot-potato pins `margin_manager_id`; `record_and_check` asserts the passed manager's `object::id` matches (`EPredictManagerMismatch=10` reused, or a new `EMarginManagerMismatch` per Rule-9 if a test must distinguish — decide at plan time). **CF-3 closes here for the loop risk-gate even when LP-path NAV uses a mark.**
- If §0b finds no getter at all → the loop gate falls back to a capped keeper mark too; self-report stays forbidden (mark is keeper-pushed + capped, not strategist-passed). Document loudly per Rule-12.

### 4.3 NAV (split by call path — see F1/F3)
Two distinct paths; the LP path and the keeper loop-gate path have different object-input rights:
- **LP path (`deposit`/`withdraw`, any caller):** can reference only shared objects + df marks. Margin value here = **bounded keeper mark** (cap + staleness, `nav::mark_within_bound`/`mark_fresh`), UNLESS §0b proves `MarginManager` is a shared object (then read-exact `collateral − borrowed` via `&MarginManager` is allowed here too).
- **Keeper loop-gate path (`record_and_check`/`finalize_loop`, keeper caller):** read-exact `collateral − borrowed` from `&MarginManager` (keeper owns it → valid input). This is the anti-self-report guarantee for the risk check, independent of the LP-path source.
- Debt is subtracted via `live_nav`'s `margin_debt` arg in both paths.

### 4.4 CF-4 (`&Clock` staleness) — folded into B
Margin is the most price-staleness-sensitive leg (Pyth-gated borrow/liquidation). B threads `&Clock` into the value read and asserts price/mark freshness on deposit (dilution direction) with the deposit-fresh / withdraw-floor asymmetry from 2b.

### 4.5 Custody — M1, three-layer defense (see §5).

### 4.6 B exit criteria
- `margin_adapter` is the only file importing margin directional types; pool + manager IDs pinned, mismatched ref aborts.
- `record_and_check` derives collateral/borrowed from real `&MarginManager` (or capped mark in fallback); strategist self-report impossible.
- Clock-staleness test: stale price on deposit aborts; on withdraw floors.
- Red-team chain (`move-code-quality → sui-security-guard → sui-red-team`) clean.

## 5. M1 custody — three-layer defense (applies to B and C)

The keeper EOA owns the standing margin/predict position and can rug for its lifetime. Bounded, not eliminated, by:

1. **Multisig keeper EOA** — the owner is a multisig, not a single hot key. Operational, documented as a deployment requirement.
2. **Bounded keeper mark in NAV** — NAV never trusts an unbounded keeper number. Upper-bound cap (`mark_within_bound`, ≤ held×1.05) prevents inflation→over-mint; deposit-fresh / withdraw-floor staleness asymmetry prevents stale-mark dilution. Same keystone as 2b.
3. **Permissionless settle/redeem** — `redeem_permissionless` (settled branch) keeps settled Predict funds redeemable by anyone → funds are never custody-trapped once a market settles. Reduces (does not remove) the live-position rug window. **F2 load-bearing check (§0b):** this layer only holds if `redeem_permissionless` does NOT take the keeper-owned `PredictManager` as a signer-owned input. If `PredictManager` is address-owned AND the settled-branch redeem requires it as an owned input, a non-owner cannot call it and this layer collapses → re-scope layer 3 or accept a weaker custody bound. Verify before relying on it.

**Residual risk (Rule-12, document loudly):** while a position is LIVE (pre-settlement), the keeper-owned manager can be drained by the keeper. Window = position lifetime. This is the honest M1 boundary; add as a new vector in `docs/security/threat-model.md` with these three mitigations.

## 6. Slice C — Directional Predict leg (M1 keeper-EOA)

### 6.1 Components
- Extend **`predict_adapter`**: `mint` / `mint_range` / `redeem` / `redeem_permissionless` through the keeper-owned `PredictManager` (M1; pinned manager ID, anti-bait-and-switch).
- **`predict`** business layer: StrategistCap-gated open (mint/mint_range), close (redeem), permissionless settle path preserved.

### 6.2 NAV
No on-chain position-value reader (same as PLP) → **bounded keeper mark** (cap + staleness), reuse 2b's `set_mark`/`read_mark`/`mark_within_bound`/`mark_fresh`. Directional positions and LP-supply PLP are distinct df entries; NAV sums both predict sub-marks without double-counting.

### 6.3 Custody — M1, three-layer defense (§5). Permissionless `redeem_permissionless` is layer 3.

### 6.4 C exit criteria
- Directional mint/redeem wired through pinned `PredictManager`; mismatched manager aborts.
- NAV reads bounded mark; inflation cap + staleness tested.
- `redeem_permissionless` path preserved & tested (settled funds redeemable by non-owner).
- Red-team chain clean.

## 7. Error codes
Reuse where semantics match: `EWrongPool=19` (margin pool-pin), `EPredictManagerMismatch=10` (manager-id; split into `EMarginManagerMismatch` only if a test must distinguish the two asserts — Rule-9, decide at plan time), `EEpochMismatch=6` (now live), `ELeverageExceeded=2`/`ELtvExceeded=3` (limit bounds). **Remove** `ELegConflict=23` usage (A). Per the 2026-06-20 Rule-9 lesson: distinct failure modes that a test must pin get distinct codes.

## 8. Carry-forward disposition after 2c
- **CF-1** (epoch bump) → FIXED in A.
- **CF-3** (real position refs) → FIXED in B (read-exact) or partially-open + documented (mark fallback).
- **CF-4** (`&Clock` staleness) → FIXED in B.
- **CF-5** (limit bounds vs vault max) → FIXED in A.
- **CF-2** (Settling state / upside crystallization) → still deferred (P3).
- **M1 live-position rug** → NEW residual risk, documented, bounded by §5.

## 9. Cross-slice deliverables
- `docs/security/threat-model.md`: add M1-custody vector + §5 mitigations.
- `move-notes.md`: §0b gate results; per-slice notes.
- e2e scripts per slice (may stay BLOCKED on the testnet framework-rev skew — document, don't claim completion; per 2026-06-22 lesson).

## 10. Open decisions for plan time (not blocking design)
- Margin LP-path NAV branch (read-exact vs mark) — resolved by §0b **shared-vs-owned** output (F1), NOT getter existence.
- Whether `redeem_permissionless` is truly caller-agnostic given `PredictManager` ownership (F2) — resolved by §0b; gates §5 layer-3.
- New error code split for margin manager mismatch — resolved by whether a test must distinguish it from predict manager mismatch (Rule-9).
- Where vault-configured limit maximums live (struct field vs df) — A plan decides.
