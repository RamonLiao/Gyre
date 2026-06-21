# TriLoop Vault — Plan 2b: Predict Leg Design (v2 — LP-supply branch)

_Date: 2026-06-21. Status: APPROVED (brainstorming + §0b live-RPC gate). Predecessor: Plan 2a iron_bank leg (merged `79a800c`)._

> **v2 supersedes v1.** The v1 design assumed a directional `expiry_market::mint` / `ExpiryMarket` model with an oracle-derived payoff floor. The §0b live-RPC gate (Task 0, commits `ba91b51`/`f42a457`/`67f549d`; full detail in `move-notes.md` "Plan 2b §0b" + `.superpowers/sdd/task-0*-report.md`) proved the **deployed testnet Predict package is a different architecture** (an AMM LP vault, not per-expiry markets) and that custody is **M1, not trustless**. Per user decision (Hybrid branch): **Plan 2b = the trustless `predict::supply` LP-yield leg; directional/M1 trading defers to Plan 2c with the margin leg.**

## 1. Purpose & Slice Boundary

Add a **trustless Predict LP-supply leg**: the vault supplies its DUSDC sleeve into the Predict AMM via `predict::supply<DUSDC>`, holds the returned `Coin<PLP>`, and earns market-maker spread yield. Structurally a near-mirror of the merged iron_bank leg (sole-import-site adapter + stub + StrategistCap Idle rebalance + e2e).

**IN scope:**
- `StrategistCap`-gated Idle rebalance: supply DUSDC sleeve → hold `Coin<PLP>`; withdraw `Coin<PLP>` → DUSDC.
- A **keeper-pushed, bounded, conservative `predict_mark`** held in a dynamic field, injected into NAV so LP deposit/withdraw stay fair (decision #4 / F1).
- Permissionless redemption path preserved (funds never custody-trapped).

**OUT of scope (→ Plan 2c):**
- Directional binary/range Predict positions (`predict::mint`/`mint_range`) — these are **M1** (keeper-EOA owns `PredictManager`, no cap delegation) and pair naturally with the margin leg.
- The full multi-leg unified NAV (iron_bank + predict simultaneously) — see §7 CF-1.

**Premise (unchanged, accepted 2026-06-16):** the capital chain is known-broken (margin lends DBUSDC; Predict settles DUSDC). The leg operates on the vault's separately-seeded `sleeve: Balance<DUSDC>` (via existing `seed_sleeve`). Honest "parallel touch across 3 real Mysten testnet protocols," not a recycled loop.

## 2. §0b Verification — RESOLVED (pinned facts)

All DEPLOYED-VERIFIED against testnet (sui 1.73.1):
- Predict pkg `0xf5ea2b3749c65d6e56507cc35388719aadb28f9cab873696a2f8687f5c785138`; shared `Predict` obj `0xc8736204d12f0a7277c86388a68bf8a194b0a14c5538ad13f22cbd8e2a38028a`.
- DUSDC `0xe95040085976bfd54a1a07225cd46c8a2b4e8e2b6732f140a0fc49850ba73e1a::dusdc::DUSDC`. PLP `0xf5ea…5138::plp::PLP` (abilities `Drop`; held as `Coin<PLP>` — the `Coin` wrapper carries `store`).
- `predict::supply<T>(&mut Predict, Coin<T>, &Clock, &mut TxContext): Coin<PLP>` and `predict::withdraw<T>(&mut Predict, Coin<PLP>, &Clock, &mut TxContext): Coin<T>` — both **public/permissionless**, no `PredictManager`/oracle/registry args. No fee, no epoch lock, no min on testnet; `withdrawal_limiter` disabled (`available_withdrawal(&Predict, &Clock)` is the guard if ever enabled).
- **HARD CONSTRAINT — no on-chain value reader:** redeemable value = `plp_amt × (vault.balance − vault.total_max_payout) / plp_total_supply`, but NONE of those three inputs has a public on-chain getter reachable from `&Predict` (`vault::balance`/`total_max_payout` take `&Vault`; no `vault(&Predict): &Vault`; `plp` module exposes 0 public fns; `treasury_cap` is private). ⇒ The iron_bank pattern (read exact value on-chain inside deposit/withdraw) is **IMPOSSIBLE** here. Value must be marked off-chain and pushed in. Live ratio (2026-06-21) ≈ 1.0033; conservative floor ≈ 1.00007.

## 3. NAV Keystone — keeper-pushed bounded conservative mark

Because the position value can't be read on-chain, the vault stores a **`predict_mark`** (value + timestamp) in a dynamic field, written by a `StrategistCap`-gated `update_mark`. LP deposit/withdraw read this mark (injected into NAV like iron_bank's value). The keeper computes the value off-chain (it has the `Predict` object JSON) at the **conservative floor ratio** `(balance − total_max_payout)/plp_supply`.

Three safety rails make the *funds* trustless and the *mark* bounded — the keeper is a liveness/accuracy dependency, never a custody one:

1. **Upper bound (anti-inflation, the red-team rail):** `held_plp` amount IS on-chain (`coin::value` of the df-held `Coin<PLP>`). `update_mark` asserts `value ≤ held_plp × MARK_CAP_BPS / 10_000` (`MARK_CAP_BPS = 10_500`, i.e. ≤ 1.05× face). A malicious/compromised keeper therefore cannot inflate NAV to enable a withdrawal drain; it can still mark *down* to capture LP losses (value below `held_plp`).
2. **Staleness asymmetry (CF-4):** `predict_mark` carries `ts_ms`. **Deposit asserts the mark is fresh** (`now − ts ≤ MAX_MARK_AGE_MS`, else `EStaleMark`) — a stale (possibly too-high) mark must not let a depositor under-pay existing LPs. **Withdraw uses the mark regardless of age** — the mark is a conservative floor, so an old floor only ever *under*-pays the withdrawer, which is safe for remaining LPs and guarantees LPs can always exit even if the keeper is dead.
3. **Trustless escape hatch:** `predict::withdraw` is permissionless, so the worst case of a dead/evil keeper is mispriced *new* deposits (blocked by staleness) — never frozen or stolen funds; anyone can redeem the PLP back.

## 4. Components (mirror Plan 2a; vault struct UNCHANGED)

Per decision #7 (future fields via dynamic field, not struct changes), all new state lives in dynamic fields on the vault UID via the adapter — `vault.move`'s struct layout is **untouched** (upgrade-safe).

### 4.1 `triloop::predict_adapter` — SOLE import site for the predict package
Mirror of `ironbank_adapter`. NOT Move-unit-testable (calls `abort 0` stubs) — build + e2e only.
- df keys: `PlpKey` (holds the vault's `Coin<PLP>`), `PredictKey` (pinned `Predict` object ID), `MarkKey` (`Mark { value: u64, ts_ms: u64 }`).
- `public(package)` fns (all `public(package)`, NEVER `entry`):
  - `install(vault_uid, predict)` — one-time; `ECapAlreadyInstalled`; pins `object::id(predict)`.
  - `assert_predict(vault_uid, predict)` → `EWrongPredict` on every supply/withdraw/read (mirror `assert_pool`).
  - `supply(vault_uid, predict, coin: Coin<DUSDC>, clock)` — `predict::supply`; `coin::join`s the returned `Coin<PLP>` into the `PlpKey` df (creates it on first supply).
  - `withdraw(vault_uid, predict, plp_amount: Option<u64>, clock, ctx): Coin<DUSDC>` — splits PLP from the df, `predict::withdraw`.
  - `held_plp(vault_uid): u64` — `coin::value` of the df-held PLP (0 if none); on-chain readable.
  - `set_mark(vault_uid, value, ts_ms)` — asserts `value ≤ held_plp × MARK_CAP_BPS / 10_000` (`EMarkTooHigh`); writes `MarkKey`.
  - `read_mark(vault_uid): (u64, u64)` — returns `(value, ts_ms)`; `(0,0)` if unset.
  - `has_plp(vault_uid): bool`.

### 4.2 `triloop::predict` — business layer (mirror `ironbank.move`)
- `install_predict<Q,S>(_: &AdminCap, vault, predict)` — admin one-time, delegates to `adapter::install` (mirror `ironbank::install_supplier_cap`).
- `deposit<Q,S>(vault, payment: Coin<Q>, clock, ctx): Coin<SHARE>` — reads the mark, asserts fresh (`EStaleMark`) when a position exists, forwards the value to vault pricing.
- `withdraw<Q,S>(vault, shares: Coin<SHARE>, clock, ctx): Coin<Q>` — reads the mark (no freshness assert; conservative floor), forwards to vault pricing.
- `supply_to_predict<Q,S>(_: &StrategistCap, vault, predict: &mut Predict, amount, clock, ctx)` — `assert_rebalanceable`; `take_sleeve(amount)`; `adapter::supply`; emit `PredictSupplied`.
- `withdraw_from_predict<Q,S>(_: &StrategistCap, vault, predict: &mut Predict, plp_amount: Option<u64>, clock, ctx)` — `adapter::withdraw`; `return_sleeve`; emit `PredictWithdrawn`.
- `update_mark<Q,S>(_: &StrategistCap, vault, value, clock)` — `adapter::set_mark(value, clock.timestamp_ms())`; emit `MarkUpdated`.
- Events carry `vault_id`, the relevant amount/value, `epoch` (mirror `SupplyExecuted`).

### 4.3 `triloop::vault` glue
- Extend `current_nav_with` to `current_nav_with(vault, ironbank_value, predict_value): u128` (today: 2-arg incl. ironbank). The `predict_value` flows into `nav::live_nav`'s existing `predict_dusdc` slot.
- Add `public(package) take_sleeve` / `return_sleeve` (`Balance<Sleeve>`; mirror `take_idle`/`return_idle`).
- `deposit`/`withdraw` gain a `predict_value: u64` param (after `ironbank_value`). The struct layout is **unchanged**.

### 4.4 `triloop::nav` — pure, unit-tested safety math
- `live_nav` already has the `predict_dusdc` slot — thread the mark into it; no signature change.
- Add two **pure** helpers (the keystone safety rails, so they are unit-testable — Rule 9):
  - `fun mark_within_bound(value: u64, held_plp: u64): bool` → `value ≤ held_plp × MARK_CAP_BPS / 10_000` (use u128 intermediate). `MARK_CAP_BPS = 10_500`.
  - `fun mark_fresh(ts_ms: u64, now_ms: u64): bool` → `now_ms ≥ ts_ms && now_ms − ts_ms ≤ MAX_MARK_AGE_MS`. `MAX_MARK_AGE_MS = 3_600_000` (1h).
  - The adapter/business layer call these so the arithmetic is tested without the external dep.

### 4.5 `move/margin_iface` stub extension
- Add a predict-package stub: a `predict` module (`Predict has key`; `supply`/`withdraw` with the §0b sigs, `abort 0` bodies) and a `plp` module (`PLP has drop`), pinned to addr `0xf5ea…5138`. Keeps `sui move test` green; PUBLISH swaps to the real git dep + `--skip-dependency-verification` (same as 2a).

## 5. Testing
- **Unit (pure, Move-testable):**
  - `nav::mark_within_bound` — passes at/under `1.05× held_plp`, fails above; boundary + zero-held cases. **Must FAIL if the cap is removed or widened** (Rule 9).
  - `nav::mark_fresh` — fresh/stale boundary at `MAX_MARK_AGE_MS`; `now < ts` (clock skew) → not fresh.
  - `vault` NAV threading (3-arg `current_nav_with`) + the **deposit-direction property test**: with a `predict_value` marked, deposit-then-withdraw never extracts more than deposited (no drain) and an existing LP's share value never drops on a new deposit (no dilution). Must FAIL if `predict_value` is fed unbounded.
- **Build + e2e only (not unit-testable, like iron_bank):** `scripts/e2e/predict-roundtrip.sh` — seed sleeve DUSDC → `supply_to_predict` → `update_mark` (assert NAV reflects it; assert an over-cap mark aborts `EMarkTooHigh`) → `deposit`/`withdraw` priced off the mark → `withdraw_from_predict` (assert real DUSDC + spread returns) → assert a stale-mark deposit aborts `EStaleMark`. Real deployed predict package (stub-ABI ↔ deployed-pkg linkage proof, as in 2a).

## 6. Error Codes (centralized in `triloop::errors`, numeric-literal `expected_failure`)
- `EWrongPredict = 20`, `EStaleMark = 21`, `EMarkTooHigh = 22`. (`ECapAlreadyInstalled = 16` reused for one-time install.)

## 7. Known Risks / Carry-forwards
- **CF-1 (multi-leg NAV):** each leg's `deposit`/`withdraw` wrapper assumes the *other* leg is flat (iron_bank's passes `predict_value = 0`; predict's passes `ironbank_value = 0`). A vault running BOTH legs simultaneously needs a unified deposit reading both — deferred to a 2c+ integration task. Flag loudly; demo legs separately.
- **CF-4 (staleness):** handled here for the mark via the deposit-fresh / withdraw-floor asymmetry.
- **Keeper-mark trust:** funds are trustless (permissionless withdraw); the mark is a bounded liveness/accuracy dependency (§3 rails). Red-team focus: the `MARK_CAP_BPS` upper bound (drain via inflated mark), the staleness asymmetry (dilution via stale-low mark on deposit), and `PredictKey`/`PlpKey` df forgery.
- **M1 directional leg** (`predict::mint`) + unified multi-leg NAV → Plan 2c.
- Re-pin all IDs before mainnet; PLP `Drop`-only ability means it is held as `Coin<PLP>` (verify `Coin<PLP>` df-storability at build — `Coin` carries `store` independent of phantom `T`).
