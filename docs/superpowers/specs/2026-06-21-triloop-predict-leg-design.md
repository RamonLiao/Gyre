# TriLoop Vault — Plan 2b: Predict Leg Design

_Date: 2026-06-21. Status: APPROVED (brainstorming). Predecessor: Plan 2a iron_bank leg (merged `79a800c`). This slice = Predict leg only; margin leg + real `record_and_check` refs = Plan 2c._

## 1. Purpose & Slice Boundary

Add the **Predict protocol leg** to the TriLoop vault, mirroring the Plan 2a iron_bank playbook (adapter pattern + sole import site + dep-stub for tests + live-RPC verification gate + e2e).

**IN scope:**
- Open/settle a Predict range position as a `StrategistCap`-gated **Idle rebalance** over the vault's `sleeve: Balance<DUSDC>`.
- Inject an **oracle-derived worst-case floor** of the open position into NAV so LP deposit/withdraw stay fair any-state (decision #4 / F1).
- Settle via the permissionless settled-branch of `redeem` (payout back to sleeve/idle).

**OUT of scope (→ Plan 2c):**
- Margin borrow leg.
- Wiring the real `&PredictPosition` / `&MarginManager` refs into `record_and_check` (1c invariant).
- LoopPosition / InLoop full-loop wiring. The Predict-open path is a **standalone Idle rebalance**, identical in shape to iron_bank's `supply_to_pool` / `withdraw_from_pool` — it does NOT touch `LoopPosition`.

**Premise (accepted, see progress 2026-06-16):** the capital chain is known-broken (margin lends DBUSDC; Predict settles DUSDC — different coins). So the Predict leg operates on the vault's separately-seeded `sleeve: Balance<DUSDC>` (via existing `seed_sleeve`), NOT on margin-borrowed funds. This makes Plan 2b self-contained: seed sleeve → mint range → redeem → floored NAV. Product framing = honest "parallel touch across 3 real Mysten testnet protocols," NOT a recycled capital loop.

## 2. CONFLICT RESOLVED → §0b Verification Gate (Task 0, BLOCKING, no code)

Two of our own notes contradict each other on Predict custody:

- `docs/specs/2026-06-01-verified-protocol-api.md` (THE CRUX): `mint`/`redeem` are **owner-only** (`ctx.sender() == balance_manager.owner()`); PredictManager exposes **only DepositCap, NO TradeCap** → a shared Vault can never drive Predict.
- `tasks/progress.md` 2026-06-16 CUSTODY WALL: explicitly *corrects* that — "Predict CAN be vault-custodied via CAPS: `PredictTradeCap/DepositCap/WithdrawCap` are `key,store`; `generate_proof_as_trader(cap)`→proof drives deposit/withdraw/trade as non-owner."

These cannot both be true on the deployed package. Per the 2026-06-16 lesson ("verify the CUSTODY/ability model before locking a 'vault wraps X' design") and the Plan 2a §0b precedent, **Task 0 is a BLOCKING live-RPC verification with zero code**, and it must produce:

1. **Custody resolution:** Do `PredictTradeCap`/`DepositCap`/`WithdrawCap` really have `key+store` on the *deployed testnet* predict package? Does `generate_proof_as_trader(cap)` (or equivalent) let a non-owner drive `mint`/`redeem`? → decides **trustless (vault holds caps)** vs **M1 keeper-EOA fallback**.
2. **Pinned signatures + IDs:** real `expiry_market::mint` / `redeem` signatures, `MarketOracle` / `ExpiryMarket` / `PredictManager` types, testnet package + shared-object IDs, DUSDC coin type.
3. **Floor readability:** confirm the worst-case redeemable value is computable from on-chain state — which fn/field (`strike_exposure`, `MarketOracle`, `allocated_capital`, position record). If no direct reader exists, define the floor formula from strikes + oracle and confirm each input is on-chain readable.
4. **Floor price source (A-5):** confirm whether the worst-case floor reads `MarketOracle`'s stored price (+ its timestamp for the `EOracleStale` check) or requires a live `&PythSource`. If live Pyth is required, `position_floor_value` and the NAV read path gain a `&PythSource` arg + Pyth-freshness gating, not just a `&Clock` check.

**Live-RPC note (A-7, Protocol 126):** JSON-RPC is deprecated (Quorum Driver disabled; permanent deactivation 2026-07-31). The §0b verification and the e2e script should use gRPC/GraphQL where practical to avoid breakage near the deadline.

Output → `move-notes.md` "Plan 2b §0b". **GATE:** if the cap-proof model is absent on the deployed package, STOP — custody falls back to M1 keeper-EOA, which conflicts with the iron_bank trustless model; surface to the user as a design-branch decision (Rule 7/12) before proceeding to code.

## 3. NAV Keystone — `payoff_floor` (oracle-derived worst-case)

An open leveraged range position can lose principal, so valuing it at cost over-reports when underwater → dilution on deposit / drain on withdraw. NAV therefore values the open position at its **worst-case redeemable floor**, read from on-chain oracle + strikes at deposit/withdraw time.

- This is the design doc's dual-purpose `payoff_floor`: simultaneously the LTV safety lower bound and the fair-NAV pricing lower bound — one conservative number.
- **Cost:** the NAV read path gains the market oracle + `&Clock`. **CF-4 (oracle/Clock staleness) MUST be handled in this slice** — the floor read asserts oracle freshness (`EOracleStale`) so a stale mark can't be used to misprice LP entry/exit.
- **Direction guarantee:** because the floor is a true lower bound, both directions are safe — a new depositor never dilutes existing LPs (position can't be worth less than floor), and a withdrawer never drains (payout computed off the same floor). This is the deposit-direction analysis, encoded as a bidirectional property test.

## 4. Components (four layers, mirror Plan 2a)

### 4.1 `triloop::predict_adapter` — SOLE import site for the predict package
Mirror of `ironbank_adapter`. Stores Predict caps in dynamic fields on the vault UID so the external types never appear in `vault.move`. NOT Move-unit-testable — build + TS e2e only.

**A-2 (M1 branch):** `PredictManager` is `key`-only (NO `store`) → it can NEVER be stored in a df. Under both custody models the manager is a shared object passed as a `&mut` PTB arg; the vault only **pins its ID** (`MarketKey`). The trustless branch additionally stores the delegation caps (which §0b must confirm are `key+store`); the M1 branch stores no external object, only the pinned IDs + the keeper-EOA trust assumption.

**A-1 (order_id persistence):** `expiry_market::mint` returns `order_id: u256`. A shared vault cannot keep it on the stack across PTBs, so `open` writes the `order_id` into a `PositionKey` df; `settle` and `position_floor_value` read it; `settle` removes it. Without this the leg cannot close or value what it opened.

- df keys: `CapKey` (vault-custodied delegation caps, trustless branch only), `MarketKey` (pinned market + manager IDs, mirror of `PoolKey`), `PositionKey` (open position `order_id`).
- `public(package)` fns (all `public(package)`, NEVER `entry` — A-3 / Protocol 124 potato rule + P126 entry-arg rule):
  - `install(...)` — one-time; aborts `ECapAlreadyInstalled`. Pins market/manager IDs. (Gated at the business layer by `&AdminCap` — A-4.)
  - `open(coin: Coin<Sleeve>, lower_strike, higher_strike, quantity, leverage, market, manager, oracle, pyth, config, clock, ctx)` — `expiry_market::mint`; aborts `EPredictPositionExists` if a `PositionKey` already exists (A-6: one position per market this slice); writes `order_id` to `PositionKey`.
  - `settle(market, manager, …, clock, ctx): Coin<Sleeve>` — reads `order_id` from `PositionKey`, `redeem` settled branch (permissionless), removes `PositionKey`.
  - `position_floor_value(vault_uid, market, oracle, [pyth,] clock): u64` — oracle-derived worst-case value for the pinned `order_id`; `assert_oracle_fresh` (`EOracleStale`); 0 when no `PositionKey`. (Pyth arg conditional on §0b A-5.)
  - `has_position(vault_uid): bool`, `assert_market(...)` → `EWrongMarket` on every read/open/settle (mirror `assert_pool`).

### 4.2 `triloop::predict` — business layer (mirror `ironbank.move`)
- `install_predict_caps<Q,S>(_: &AdminCap, …)` — admin one-time install, delegates to `adapter::install` (A-4, mirror of `ironbank::install_supplier_cap`).
- `deposit<Q,S>` / `withdraw<Q,S>` — read floored predict value (0 pre-install), forward to vault pricing.
- `open_position<Q,S>(_: &StrategistCap, …)` — `assert_rebalanceable`; `take_sleeve`; mint; emit `PredictOpened`.
- `settle_position<Q,S>(…)` — settled-branch redeem; `return_sleeve`/`return_idle`; emit `PredictSettled`.
- Events carry `vault_id`, `amount`, `floor_value_after`, `epoch` (mirror `SupplyExecuted`/`WithdrawExecuted`).

### 4.3 `triloop::vault` glue
- Extend `current_nav_with` to take both `ironbank_value` and `predict_value` (today: `idle + ironbank_value` only). The `sleeve` Balance becomes NAV-included via the floor (today NAV-excluded).
- Add `public(package) take_sleeve` / `return_sleeve` (Balance<Sleeve>; mirror `take_idle`/`return_idle`).
- All callers (`ironbank::deposit/withdraw`, tests, PTBs) update to thread both values.

### 4.4 `triloop::nav`
- Extend `live_nav` to add the predict floor term alongside the iron_bank term.

### 4.5 `move/margin_iface` stub extension
- Add a predict-package interface stub (signatures + types, pinned real addresses, `abort 0` bodies) so `sui move test` stays green without the real package's broken test sources. PUBLISH swaps to the real git dep + `--skip-dependency-verification` (same decision as Plan 2a margin stub).

## 5. Testing
- **Unit (pure, Move-testable):**
  - `nav` floor math (floor term included; round-down conservative).
  - `vault` NAV threading with both ironbank + predict values.
  - **Deposit-direction property/monkey test (Rule 9 keystone):** with a position open at an arbitrary floor, a deposit-then-immediate-withdraw never extracts more than deposited (no drain), and an existing LP's share value never drops on a new deposit (no dilution). This test must FAIL if the floor is replaced by cost-basis or by an un-floored mark.
- **Build + e2e only (not unit-testable, like iron_bank):** `scripts/e2e/predict-roundtrip.sh` — seed sleeve DUSDC → `open_position` (mint range) → assert NAV reflects floor → `settle_position` → assert NAV catches up to realized payoff. Uses real deployed predict package (stub-ABI ↔ deployed-pkg linkage proof, as in 2a).

## 6. Error Codes (centralized in `triloop::errors`, numeric-literal `expected_failure` per 2026-06-18 lesson)
- `ENoPredictPosition`, `EWrongMarket`, `EPredictPositionExists`, `EOracleStale`. Next free codes after the iron_bank leg (16/18/19 used) — assign sequentially at implementation.

## 7. Known Risks / Carry-forwards
- **CF-4 (staleness)** resolved here for the Predict floor read; iron_bank/margin staleness still per their own legs.
- §0b gate may force custody → M1 (keeper-EOA), conflicting with iron_bank's trustless model → user design-branch decision.
- **Floor-formula correctness is the red-team focus:** an incorrect worst-case derivation re-opens the dilution/drain vector the floor exists to close. Final review = `move-code-quality → sui-security-guard → sui-red-team` (Move review override), with explicit attack vectors on the floor math + oracle freshness.
- Production target = re-pin all testnet IDs before wiring; mainnet target coin re-pin deferred.
