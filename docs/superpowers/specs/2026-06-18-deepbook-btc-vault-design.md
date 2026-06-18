# DESIGN — DeepBook BTC Vault (leveraged BTC yield, Predict-bounded risk)

**Date**: 2026-06-18
**Status**: Design approved (brainstorming) → next: `writing-plans`
**Supersedes**: the "TriLoop Vault / three-protocol margin loop" thesis in `docs/specs/2026-05-28-triloop-vault-tech-spec.md` (v0.3). That spec's *mechanisms* (conservative live NAV, payoff_floor keystone, two reserves, version gate, timelock governance, hot-potato/invariant) are **retained**; its *protocol/asset/custody assumptions* are replaced per the verification in `docs/specs/2026-06-15-verified-iron-bank-and-asset-graph.md`.
**Network**: Sui **testnet only** (DeepBook Predict is testnet-only; mainnet path deferred).

---

## 1. Why the original thesis changed (three verified constraints)

Full evidence: `docs/specs/2026-06-15-verified-iron-bank-and-asset-graph.md`. Summary:

1. **Network split.** `iron_bank`/`deepbook_margin` live on **mainnet**; DeepBook **Predict** lives on **testnet** only. The original USDSUI iron_bank asset has **no testnet pool**. ⇒ build on testnet; the third leg's iron_bank uses a testnet asset, not USDSUI.
2. **Asset islands.** Predict settles in `…e95040…::dusdc::DUSDC`; margin lends `…f7152c…::DBUSDC::DBUSDC`. **Different coins, no on-chain swap, no shared DeepBook pool.** ⇒ no literal "borrow → deploy" capital chain into Predict. Both are $1 6-decimal test USD.
3. **Custody wall.** `MarginManager` is `key`-only and gates every op on `ctx.sender() == owner` (EOA) with **no cap delegation** ⇒ a shared Vault **cannot** custody/drive it. `PredictManager` exposes `key,store` caps (`PredictTradeCap/DepositCap/WithdrawCap`) + a proof model ⇒ Predict **can** be vault-custodied. iron_bank `supply`/`withdraw` take a `SupplierCap` ⇒ trustless. ⇒ a fully-trustless 3-protocol vault is impossible; the margin leg requires a trust assumption.

**Decisions taken** (this brainstorming): target = real testnet DeFi product + strong composability narrative; trustless where the contracts allow (Predict, iron_bank), an explicit trust assumption for margin; **BTC** as the underlying (only Predict market on testnet) so the Predict hedge is genuine, not basis.

---

## 2. Product

**DeepBook BTC Vault** — a DBUSDC-denominated vault giving LPs leveraged BTC yield with downside bounded by a DeepBook Predict range. Four DeepBook primitives, one atomic open PTB:

- **iron_bank leg** (trustless): idle DBUSDC → `margin_pool::supply` → lender interest.
- **margin leg** (trust assumption M1): DBUSDC collateral → borrow DBTC on the `DBTC_DBUSDC` pool → leveraged BTC position.
- **Predict leg** (trustless via caps): BTC range/binary minted from a DUSDC sleeve → hedges the BTC downside, defines worst-case LTV.
- **Keystone**: the Predict `payoff_floor` is dual-purpose — the LTV safety lower bound **and** the fair-NAV pricing lower bound. Because the margin position and the Predict hedge share the **same** underlying (BTC), the floor is a real hedge.

**North stars**: real, usable testnet product (genuine lending + trading-fee + hedged-leverage yield) + composability showcase ("4 DeepBook primitives, 1 atomic PTB"). Trustless/clean code is baseline dev hygiene, not the pitch.

---

## 3. Custody & object model

`Vault` is a shared object. Trustless legs are driven by **capabilities the Vault holds**; the margin leg is referenced by ID and owned by a strategist multisig EOA.

```move
public struct Vault has key {
    id: UID,
    version: u64,                              // upgrade gate; assert == CURRENT in every entry
    // Denomination: DBUSDC primary; DUSDC sleeve for Predict (par-aggregated at $1)
    idle_dbusdc: Balance<DBUSDC>,              // deposit/withdraw float + iron_bank buffer
    predict_dusdc: Balance<DUSDC>,             // Predict sleeve (admin-seeded; not LP DBUSDC)
    // Trustless drivers (held by Vault)
    supplier_cap: SupplierCap,                 // iron_bank supply/withdraw
    predict_trade_cap: PredictTradeCap,        // ┐ drive PredictManager via generate_proof_as_trader
    predict_deposit_cap: PredictDepositCap,    // │  → expiry_market::mint / deposit / withdraw
    predict_withdraw_cap: PredictWithdrawCap,  // ┘
    predict_manager_id: ID,                    // shared PredictManager (cap-driven)
    // Trusted leg (referenced, NOT custodied)
    margin_manager_id: ID,                     // MarginManager<DBTC,DBUSDC>, owner = strategist multisig EOA
    // Reserves (excluded from LP NAV)
    keeper_reserve: Balance<DBUSDC>,           // mgmt-fee-funded; pays deleverage bounty
    insurance_fund: Balance<DBUSDC>,           // perf-fee-funded; LP-loss backstop
    // Accounting
    total_shares: u64,
    nav_checkpoint: u128,
    epoch: u64,
    last_fee_ts_ms: u64,
    state: VaultState,                         // Idle | InLoop | Settling | Killed
    // Config via dynamic field (future-proof; see §7):
    //   StrategyParams (single slot MVP), PendingParams (timelock),
    //   underlying/market/pool IDs (BTC today; ETH/SUI later with no layout change),
    //   vTriLoop TreasuryCap.
}

public enum VaultState has copy, drop, store { Idle, InLoop, Settling, Killed }
```

**Capabilities (one-time admin setup):**
- Create shared `PredictManager` (owner = deployer multisig); mint the three Predict caps; move them into the Vault. (For trustlessness the owner should be a multisig that does not unilaterally rug; documented.)
- Create `MarginManager<DBTC, DBUSDC>` on the `DBTC_DBUSDC` pool; **owner = strategist multisig EOA** (M1).
- Mint `SupplierCap` (permissionless) for the Vault.
- Seed `predict_dusdc` from an admin DUSDC faucet balance.

**Why this is the only feasible custody split** (see §1.3): managers are `key`-only (can't be wrapped); Predict is cap-delegable (trustless), margin is EOA-only (trusted).

---

## 4. PTB flows & trust boundaries

| Flow | Trigger | Trust | Mechanism |
|---|---|---|---|
| `deposit` / `withdraw` | permissionless LP | trustless | DBUSDC in/out, priced at conservative live NAV (§5); mint/burn `vTriLoop`; dead-shares + round-down |
| iron_bank rebalance | strategist or permissionless | trustless | `margin_pool::supply` / `withdraw` with Vault's `SupplierCap` |
| Predict hedge mint/redeem | strategist-gated | **trustless** | Vault `generate_proof_as_trader(&cap)` → `expiry_market::mint` BTC range / `redeem` (settled branch permissionless) |
| open BTC position (margin) | `StrategistCap` | **trusted (M1)** | strategist PTB deposits DBUSDC collateral into MarginManager → `borrow_base` DBTC |
| settle / deleverage | settle = permissionless; deleverage = strategist | mixed | redeem Predict (settled = permissionless) → strategist repays DBTC loan → funds returned to Vault atomically |

**Atomicity & invariant without custodying margin (the key trick):**
The margin borrow happens in the strategist's PTB (EOA-only). The **same PTB** ends with
`vault::record_and_check(&mut Vault, &MarginManager<DBTC,DBUSDC>, &PredictPosition, &Clock)`
which takes the MarginManager by **read-only reference**, reads `borrowed`/`collateral`, recomputes `payoff_floor` from the actual minted Predict range, and asserts:
```
leverage_bps(collateral, borrowed)              <= max_leverage_bps   // ELeverageExceeded
borrowed / (collateral + payoff_floor)          <= ltv_limit_bps      // ELtvExceeded
predict range manager id == vault.predict_manager_id                  // EPredictManagerMismatch
epoch / vault_id provenance                                            // EEpochMismatch
```
A failed assertion **reverts the whole PTB**, rolling back the margin borrow. So the Vault **enforces the risk bound on a manager it cannot custody**, via read-only ref + a hot-potato `LoopPosition` that must be consumed by `record_and_check` in-PTB.

**Trust gap (honest):** after a position is open, the strategist multisig can, in a *separate* tx, withdraw MarginManager collateral. Mitigations: (a) collateral backing an open DBTC loan is locked by the protocol's own risk-ratio (can't withdraw below threshold); (b) settle returns funds to the Vault atomically; (c) owner is a multisig, not a single keeper. Residual window = post-settle. Documented as M1.

---

## 5. NAV, fair pricing & risk (retained keystone)

**Conservative live NAV (dual-sleeve, par):**
```
live_nav = idle_dbusdc
         + ironbank_supply_value(supplier_cap)          // principal + accrued, read on-chain
         + predict_payoff_floor(BTC range)              // conservative lower bound (DUSDC = $1)
         + predict_dusdc                                // undeployed sleeve
         − margin_debt(DBTC borrowed)                   // read from MarginManager
// keeper_reserve, insurance_fund excluded (not LP equity)
```
DUSDC and DBUSDC are aggregated 1:1 ($1 6-decimal test USD; no swap exists — documented assumption).

**Fairness invariant:** `live_nav ≤ true_nav` (floor ≤ true payoff) + round-down both directions ⇒ depositor can't dilute, withdrawer can't drain, any time / any state. Unrealized upside (floor→mark gap) crystallizes only at settle, pro-rata to current shareholders.

**payoff_floor (BTC):** worst-case redemption value of the Predict BTC range; falls back to 0 if the SVI feeder is stale > 90s (→ LTV tightens, conservative deleverage). Dual-purpose: LTV safety bound (§4) **and** NAV pricing bound (above). This is the architectural keystone, now genuine because Predict and margin share BTC.

**Bootstrap:** locked dead-shares on first deposit; all conversions round down (blocks 4626 inflation/donation).

---

## 6. MVP scope

**Must-have (testnet end-to-end):**
1. Vault core: deposit/withdraw DBUSDC at conservative live NAV; vTriLoop mint/burn; dead-shares.
2. iron_bank leg (trustless): supply/withdraw idle DBUSDC.
3. Predict leg (trustless caps): mint/redeem BTC range; floor computation.
4. margin leg (M1): strategist open/close leveraged DBTC position + `record_and_check` invariant.
5. One atomic open PTB (iron_bank + margin + Predict) + settle PTB; payoff_floor LTV post-condition.
6. Minimal admin: kill switch; single `StrategyParams` slot (timelock simplified for MVP).
7. Keeper TS script (subscribe SVI/Pyth → LTV check → trigger settle/deleverage) + minimal frontend (deposit + full-stack status).

**Build phases:** P1 = Vault + iron_bank + Predict (both trustless — fastest green). P2 = margin leg + invariant. P3 = keeper + frontend + integrated demo.

**Out of scope (layout-reserved, future):** multi-underlying ETH/SUI (await Predict mainnet); withdraw queue (MVP pro-rata from idle); full timelock governance; insurance-cap tuning; mainnet; cross-epoch netting; PLP variant.

---

## 7. Future-proofing

Underlying (BTC), DBTC/pool IDs, and the Predict market ID live in a **config dynamic field**, not in the `Vault` layout. The Vault references the typed `MarginManager<DBTC,DBUSDC>` by **ID** (so the Vault struct itself is not generic). Adding ETH/SUI later = create a new MarginManager on the new pool + use the new Predict market + point config at the new IDs — **no `Vault` layout migration, no code change to NAV/invariant logic** (they read by ID/ref). Matches v0.3's "StrategyParams as dynamic field" philosophy. Mainnet migration = re-point IDs once Predict ships on mainnet (and USDSUI iron_bank + same-network composition become available).

---

## 8. Risks & honest disclosures

- **M1 — margin not trustless:** strategist multisig owns the MarginManager and can rug post-settle. Mitigated by risk-ratio lock + atomic settle return + multisig; disclosed to LPs.
- **Par assumption:** DUSDC and DBUSDC both treated as $1; no on-chain swap; sleeves funded independently. Holds for testnet test tokens; revisit on mainnet.
- **Testnet-only:** Predict is testnet-only; whole product is a testnet demo until Predict mainnet.
- **Oracle:** SVI stale > 90s → floor = 0 → entry paused (fail loud) + conservative deleverage.

---

## 9. Verified on-chain references (testnet, 2026-06-16/17)

| Thing | ID |
|---|---|
| DeepBook pkg | `0x22be4cade64bf2d02412c7e8d0e8beea2f78828b948118d46735315409371a3c` |
| Margin pkg | `0xd6a42f4df4db73d68cbeb52be66698d2fe6a9464f45ad113ca52b0c6ebd918b6` |
| Margin registry | `0x48d7640dfae2c6e9ceeada197a7a1643984b5a24c55a0c6c023dac77e0339f75` |
| Predict pkg | `0xf5ea2b3749c65d6e56507cc35388719aadb28f9cab873696a2f8687f5c785138` |
| Predict shared obj | `0xc8736204d12f0a7277c86388a68bf8a194b0a14c5538ad13f22cbd8e2a38028a` |
| Predict indexer | `https://predict-server.testnet.mystenlabs.com` |
| DUSDC (Predict) | `0xe95040085976bfd54a1a07225cd46c8a2b4e8e2b6732f140a0fc49850ba73e1a::dusdc::DUSDC` |
| DBUSDC (margin/spot) | `0xf7152c05930480cd740d7311b5b8b45c6f488e3a53a11c3f74a6fac36a52e0d7::DBUSDC::DBUSDC` |
| DBTC | `0x6502dae813dbe5e42643c119a6450a518481f03063febc7e20238e43b6ea9e86::dbtc::DBTC` |
| DBTC_DBUSDC pool (margin-enabled) | `0x0dce0aa771074eb83d1f4a29d48be8248d4d2190976a5241f66b43ec18fa34de` |
| DBTC margin pool | `0xf3440b4aafcc8b12fc4b242e9590c52873b8238a0d0e52fbf9dae61d2970796a` |
| DBUSDC margin pool | `0xf08568da93834e1ee04f09902ac7b1e78d3fdf113ab4d2106c7265e95318b14d` |

⚠️ Re-pin all IDs (and Predict's `predict-testnet-*` branch) before coding; testnet redeploys.

---

## 10. References
- `docs/specs/2026-06-15-verified-iron-bank-and-asset-graph.md` — full verification + custody analysis.
- `docs/specs/2026-05-28-triloop-vault-tech-spec.md` — v0.3 (retained mechanisms; superseded assumptions).
- `docs/security/threat-model.md` — to be re-synced to this design.
- `BUSINESS_SPEC.md`, `IDEA_REPORT.md` — product/judging.
- HANDBOOK — Sui Overflow 2026 DeepBook & Prediction Markets track.
