# Architecture Review — TriLoop Vault tech-spec v0.2

**Reviewer lens**: `sui-architect` skill (SUI best practices — object model, capabilities, hot-potato, upgradeability)
**Date**: 2026-05-30
**Targets**: [`../specs/2026-05-28-triloop-vault-tech-spec.md`](../specs/2026-05-28-triloop-vault-tech-spec.md) (v0.2), [`../security/threat-model.md`](../security/threat-model.md)
**Verdict**: Core object model / hot-potato / capability direction is correct and idiomatic. Two economic design holes + one internal contradiction must be closed before `writing-plans`. Mainnet-gate items (F4/F5) can be tracked TODO for hackathon.

**Resolutions locked 2026-05-30 — GTM target architecture** (drove the v0.3 spec edits). The user chose the **GTM version** (fair any-time entry/exit + flexible-trustable governance) over the cheaper MVP fallback:
- **F1 → conservative live NAV, deposit/withdraw any-time, any state.** Priced against `live_nav_conservative` (floor-based, ≤ true NAV) + round-down both ways ⇒ entrant can't dilute, leaver can't drain. No lock-out, no punitive fee. (Idle-only deposit kept only as a demo fallback.) Eliminates the §6-vs-threat-model contradiction.
- **F2 → deleverage incentive decoupled from surplus via `keeper_reserve`.** Fixed gas-reimbursement + `deleverage_bounty_usdsui` paid from `keeper_reserve` (funded by a slice of the **management fee**), NOT from surplus and NOT from the insurance fund. Two separate balances: `keeper_reserve` (ops/liveness) vs `insurance_fund` (LP-loss backstop, perf-fee-funded) — no semantic mixing.
- **F3 → LoopPosition lifecycle split + finalize provenance asserts** (begin-stamps vault_id/epoch/principal + expected manager IDs; finalize derives realized fields from result objects and asserts manager provenance).
- **F4 → in-code hard bounds** on all admin params (`MAX_LEVERAGE_BOUND`/`MAX_PERF_FEE_BOUND`/`MAX_MGMT_FEE_BOUND`); AdminCap made per-vault (`vault_id`).
- **F5 → `version: u64` upgrade gate** + future fields via dynamic field; `StrategyParams` as a dynamic-field struct (strategy slots without layout migration).
- **F6 → ADR-2 netting rationale downgraded** to "v2 only, needs positions-table refactor".
- **Plus (decision #5/ADR-6) → timelocked governance**: `propose_params`/`execute_params` with `effective_at_ms` + `ConfigProposed`/`ConfigUpdated` events, so LPs can exit before a change takes effect.

---

## 🔴 Critical

### F1 — Stale-NAV deposits + spec self-contradiction  *(RESOLVED: Idle-only deposit)*
- **Contradiction**: spec §4.1/§6 say `nav_checkpoint` updates **only at settle**; `threat-model.md` V3 says `mark_nav` runs at the **head of deposit/withdraw`. Direct conflict (CLAUDE.md Rule 7).
- **Hole**: if NAV only updates at settle, an LP depositing *during* a loop transacts against a stale checkpoint. Unrealized gain → new LP buys shares cheap, dilutes existing LPs; unrealized loss → new LP overpays. `withdraw_fee_in_loop` does not cover the **deposit** side. ADR-3's "fair multi-LP join/exit" guarantee does **not** hold in-loop without a conservative live mark.
- **Resolution (GTM)**: conservative live NAV — deposit/withdraw run `mark_nav_conservative` (idle + iron_bank CF value + payoff_floor − margin debt) and price off that floor with round-down both ways. Floor ≤ true NAV ⇒ entrant gets ≤ fair shares (no dilution), leaver gets ≤ fair assets (no drain); unrealized upside crystallized at settle, split pro-rata. Any-time, any-state, no lock-out, no punitive fee. Oracle stale > 90s → pause entry (fail loud), not mis-price. (Rejected: Idle-only deposit — kills UX for DAO LPs; entry-fee spread — imprecise.)
- **Spec done**: §6.2 conservative live NAV + fairness invariant; §5.4 any-time deposit/withdraw; header decision #3. Contradiction removed (NAV computed on read, not settle-only).

### F2 — Deleverage tip sourced from surplus, but deleverage happens in loss  *(RESOLVED: keeper_reserve bounty)*
- **Hole**: §5.2/§4.2 pay the deleverage keeper "from surplus". But deleverage triggers on **LTV breach** — the position is usually **underwater, no surplus** → tip = 0 → no incentive → **liveness fails exactly when it matters most**. This contradicts ADR-4's claim that permissionless deleverage guarantees liveness (true for settle, false for deleverage).
- **Resolution (GTM)**: deleverage incentive decoupled from surplus → fixed gas-reimbursement + `deleverage_bounty_usdsui` from a dedicated **`keeper_reserve`** funded by a slice of the **management fee** (`mgmt_fee_to_keeper_reserve_bps`). Kept **separate** from `insurance_fund` (perf-fee-funded, LP-loss backstop) — no semantic mixing of "pay the keeper" with "insure LPs". Settle keeps surplus-based tip.
- **Spec done**: §4.1 adds `keeper_reserve` + `insurance_fund` balances; §4.2 deleverage row → bounty from keeper_reserve; §5.2 step 4 + §5.3 step 5 fee routing; §15 #9 resolved; ADR-5.

---

## 🟠 High

### F3 — `LoopPosition` field lifecycle is infeasible as written  *(RESOLVED: split + provenance)*
- **Problem**: §4.3 puts `supplied`/`borrowed`/`payoff_floor`/`range_position_id` in the hot-potato as if stamped at `begin`. But borrow (step 3) and mint (step 4) happen **after** `begin` (step 1) and are **external protocol calls that cannot mutate your LoopPosition**. So `begin` can only stamp `vault_id`/`epoch`/`principal`; the rest must be **derived by `finalize_loop` from the passed-in result objects**.
- **Gap**: spec never says how `finalize_loop` **verifies the passed `range_pos`/`ib_receipt` were actually produced in this PTB by this vault's PredictManager/BalanceManager** (provenance). This is the V1 access-control crux — without it, a caller could splice in a position from another manager.
- **Resolution**: split `LoopPosition` into begin-stamped (`vault_id`, `epoch`, `principal`, plus `StrategistCap`-attested intent) vs finalize-derived (`supplied`/`borrowed`/`floor`/`range_id`). `finalize_loop` asserts provenance: e.g. minted range's manager ID == `vault.predict_manager_id`, receipt belongs to vault, epoch matches.
- **Spec actions**: §4.3 rewrite field lifecycle; §5 finalize add explicit provenance asserts; error `EPredictManagerMismatch` (already code 10) wired here.

---

## 🟡 Medium (mainnet gate — TODO acceptable for hackathon)

### F4 — AdminCap "cannot move funds" but can set 100% fees = soft theft
- §4.2 claims AdminCap worst case = halt, not theft. But `admin::*` sets `perf_fee_bps`/`mgmt_fee_bps`; `perf=10000` drains all yield. threat-model V10 hard-caps leverage in code but **not fee bps**.
- Also: `AdminCap` has no `vault_id` field (§4.2) — is one AdminCap global across all vaults, or per-vault? Unspecified.
- **Recommend**: hard-bound **in code** every admin-settable param (e.g. fee ≤ 2000 bps, leverage ≤ 5×); config can only move within bounds. Clarify AdminCap scope (add `vault_id` if per-vault). → tracked TODO; add `EFeeBoundExceeded` error.

### F5 — Vault has no `version` field → upgrade gating impossible
- §13 has UpgradeCap + timelock (good direction). But a `has key` struct's inline fields can't change layout post-upgrade. Standard Sui pattern needs (a) `version: u64` + `assert!(vault.version == CURRENT)` in every entry, (b) future state via dynamic fields. Current Vault is all-inline, no version → first upgrade is blocked.
- **Recommend**: add `version: u64` to Vault; reserve a dynamic-field bag for future fields; version-assert in entries. → tracked TODO (cheap to add now).

### F6 — Single `ironbank_receipt` + single `epoch` contradicts ADR-2's netting rationale
- §4.1 Vault has a **single** `ironbank_receipt` (not a table) + single `epoch` + Idle/InLoop/Settling state machine → architecture is **one-loop-at-a-time**. But ADR-2 justifies per-vault manager partly by "v2 one-PTB-rolls-N-positions netting" — which the single-loop structure can't exercise (MVP has no N concurrent positions).
- Not a bug, an **argument/structure mismatch**. Per-vault still stands on "saves ~2000 shared-objects/yr" + "no transfer tax".
- **Recommend**: downgrade the netting rationale to "v2 only, requires a positions-table refactor"; keep the other two reasons. → spec ADR-2 wording.

---

## 🟢 Low / consistency

- **F7**: §2 draws `Vault<USDsui>` (generic); §4.1 declares non-generic `struct Vault has key` with hardcoded `Balance<USDSUI>`. MVP single-asset hardcode is fine — unify the two depictions.
- **F8**: `state: u8` magic numbers → Move 2024 `public enum VaultState`. §7 `Deleveraged` "emitted by mark_nav" but flow is `deleverage_commit`. Error code 7 holds two names (`ENotAdmin`/`ENotOperator`) — split.
- **F9**: dead-shares inflation defense is in ADR-3 / threat-model V4 but §6 share math doesn't land it (no first-deposit offset / round-down direction written). Add concrete formula to §6.
- **F10**: every margin-touching PTB (including settle's repay) must refresh Pyth; §5 only mentions it at open.

---

## ✅ Passes SUI best-practice validation
- Shared `Vault` + owned caps (owned-object-input = natural gating) — correct.
- Hot-potato (no abilities, must consume same-PTB) — correct atomicity primitive.
- No on-chain orchestrator, orchestration in client PTB — genuinely idiomatic Sui, minimal audit surface. **Strongest aspect of the design.**
- gRPC/GraphQL data layer, explicit DeepBook dep, checkpoint fees — all correct.
- Predict API gated behind `[VERIFY]` before coding — correct discipline.

---

## Severity-ordered action list
1. **F1, F2** (blocking) — resolved above; apply to spec §4/§5/§6 + threat-model.
2. **F3** (blocking — affects Move interface) — resolved; apply to §4.3/§5.
3. **F4, F5** (mainnet gate) — TODO in spec; cheap to add `version` + fee bounds now.
4. **F6** (argument fix) — reword ADR-2.
5. **F7–F10** (consistency) — fold into spec when next editing those sections.
