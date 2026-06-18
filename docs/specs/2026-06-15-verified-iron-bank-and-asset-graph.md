# Verified — `iron_bank` resolution + asset-graph reality (unblocks v0.4)

_Verified 2026-06-15 against `MystenLabs/deepbookv3` `main` (blobless clone `/tmp/dbv3`) **and live Sui mainnet RPC** (`fullnode.mainnet.sui.io`). Supersedes the "iron_bank package unknown" blocker in `tasks/progress.md`._

## TL;DR — the blocker dissolves, but the loop thesis cracks

1. **`iron_bank` is NOT a separate package.** It is the **supply (lender) side of `MarginPool<USDSUI>` inside `deepbook_margin`** — the same package already verified on 2026-06-01. "iron_bank" is a handbook codename for "supply USDSUI → earn base interest". No new package ID to chase.
2. **"Permissioned supply" is loose wording.** `margin_pool::mint_supplier_cap(registry, clock, ctx)` has **no cap/admin gate — anyone can mint a `SupplierCap`** and supply. Not actually permissioned.
3. **🚨 The handbook's literal loop is not on-chain-supported.** Handbook: "以 iron_bank USDsui *份额代币* 为抵押借入 dUSDC" (use the iron_bank USDsui **share token** as collateral). Reality: `supply` returns `supply_shares: u64` **bookkept under the `SupplierCap`** — there is **no transferable share coin/object**. Margin collateral only accepts `Coin<DepositAsset>` where `DepositAsset` ∈ {pool base, pool quote}. **You cannot post a supply position as collateral.**
4. **🚨 No DUSDC margin pool exists.** The 7 live mainnet margin pools lend: SUI, USDC (real Circle USDC `0xdba34672…::usdc::USDC`), DEEP, WAL, suiUSDe, USDSUI, xBTC. **dUSDC is not borrowable.** But Predict mint/settle is hardcoded to `Coin<DUSDC>`. And `DUSDC` self-describes as **"Test USDC token for testnet use only"** (`dusdc.move`).

## Verified mainnet IDs (live RPC, 2026-06-15)

| Thing | ID |
|---|---|
| `deepbook_margin` package | `0x97d9473771b01f77b0940c589484184b49f6444627ec121314fae6a6d36fb86b` |
| `MarginPool<USDSUI>` (= iron_bank) object | `0x78a0ddd02745d9b500fb7e9aae2ff8b665d974f00fd1f6060d59f4a8e891402c` |
| USDSUI coin type | `0x44f838219cf67b058f3b37907b655f226153c18e33dfcd0da559a844fea9b1c1::usdsui::USDSUI` |
| `MarginPool<USDC>` object | `0xba473d9ae278f10af75c50a8fa341e9c6a1c087dc91a3f23e8048baf67d0754f` |
| real USDC coin type | `0xdba34672e30cb065b1f93e3ab55318768fd6fef66c15942c9f7cb846e2f900e7::usdc::USDC` |
| MarginRegistry / Admin caps owner | `0xd0ec0b201de6b4e7f425918bbd7151c37fc1b06c59b3961a2a00db74f6ea865e` |
| `MarginPoolCap` (USDSUI) | `0x44a74705863f509117c5dfa215b0eef2bae9f5273039f206bec4cf2ba005902d` |
| live mainnet margin pools | sui, usdc, deep, wal, suiUsde, **usdSui**, xbtc (caps in `scripts/config/constants.ts:34-67`) |

## Verified supply/withdraw API (`packages/deepbook_margin/sources/margin_pool.move`)

```move
// :296  PERMISSIONLESS — anyone mints
public fun mint_supplier_cap(registry: &MarginRegistry, clock: &Clock, ctx): SupplierCap

// :314  iron_bank "supply" — returns total user supply *shares* (u64), NOT a coin
public fun supply<Asset>(self: &mut MarginPool<Asset>, registry: &MarginRegistry,
    supplier_cap: &SupplierCap, coin: Coin<Asset>, referral: Option<ID>, clock): u64

// :357  withdraw by SupplierCap; amount=None → withdraw all
public fun withdraw<Asset>(self: &mut MarginPool<Asset>, registry: &MarginRegistry,
    supplier_cap: &SupplierCap, amount: Option<u64>, clock, ctx): Coin<Asset>
```

- `SupplierCap` (`:52`, `has key, store`) holds the supply position. One cap supplies/withdraws across multiple pools (`:295` comment). Position = entry in `positions`, keyed by `supplier_cap_id`. **Not a coin.**

## Verified margin borrow/collateral model (`margin_manager.move`)

- `MarginManager<BaseAsset, QuoteAsset>` is bound to exactly **one** deepbook `Pool<BaseAsset, QuoteAsset>` (`:363 new`).
- `deposit<Base,Quote,DepositAsset>(...)` (`:456`): collateral only counts toward risk ratio if `DepositAsset == BaseAsset || == QuoteAsset`; other assets (e.g. DEEP) deposit but don't count. ⇒ **USDSUI is only collateral in a pool where USDSUI is base/quote** (e.g. SUI_USDSUI, USDSUI_USDC — both only *commented* in `marginPrep.ts`).
- `borrow_quote` (`:641`) / `borrow_base` (`:597`): borrows from the `MarginPool<Quote>` / `<Base>` of that same pool; borrowed coin auto-deposited back into the manager. `validate_owner(ctx)` → **owner-only** (consistent with option B). Pyth-gated via oracles. `ECannotHaveLoanInMoreThanOneMarginPool` → **one loan pool per manager**.

## What the loop can actually be (3 realistic options — needs user decision)

The strict "supply USDSUI → use shares as collateral → borrow dUSDC" chain is **not buildable as written**. Buildable alternatives:

- **A — Parallel three-touch (honest):** vault supplies some USDSUI to iron_bank (`MarginPool<USDSUI>`, yield) **and separately** deposits USDSUI coin as collateral in a USDSUI-quote pool to borrow, **and** runs Predict. Three protocol logos, but capital is *split*, not a recycled chain. Weakest narrative but fully real.
- **B — True chain w/ asset bridge:** collateral USDSUI → borrow **real USDC** (USDC margin pool exists) → (swap/wrap USDC→DUSDC) → Predict mint. Needs: (1) a margin-enabled deepbook pool with USDSUI as collateral asset and USDC borrowable, (2) a USDC↔DUSDC path. DUSDC being "testnet test token" suggests Predict mainnet may actually use real USDC — **must verify Predict's settlement coin on the *deployed* mainnet package, not `main` source.**
- **C — Testnet-only demo:** deploy our own DUSDC margin pool on testnet (we'd hold `MarginPoolCap`) so the exact handbook chain works end-to-end in a controlled env. Cleanest demo, but the "runs against real mainnet protocols" judging point weakens.

## 🚨 Option B feasibility — RPC-verified, currently BLOCKED at two points (2026-06-15)

User picked **B**. Live mainnet RPC says B's "real mainnet chain" does **not exist on mainnet today**:

1. **No USDSUI→borrow route.** `MarginPool<USDSUI>` (iron_bank) `allowed_deepbook_pools = []` → it's **supply-only**, you cannot borrow against USDSUI through it. The `MarginPool<USDC>` (the USDC-lending pool) only allows borrowing USDC against these 5 deepbook pools: **SUI/USDC, DEEP/USDC, WAL/USDC, SUI_USDE/USDC, xBTC/USDC**. **No USDSUI pair.** (USDSUI_USDC margin config is commented-out in `marginPrep.ts` → never enabled; enabling needs `marginAdminCap`, owned by Mysten `0xd0ec…`, not us.) ⇒ **USDSUI-collateral → borrow USDC is not possible on mainnet.**
2. **Predict appears testnet-only.** `packages/predict/Move.toml` pins `pyth_lazer` & `wormhole` at `rev = "sui-testnet"`; `DUSDC` = "Test USDC … testnet only"; predict sims target localnet; no mainnet predict package ID anywhere in repo. ⇒ Predict mint leg is **not on mainnet**.

**Net: the three legs span two networks** — iron_bank + deepbook_margin on **mainnet** (RPC-confirmed), Predict + DUSDC on **testnet**. A single atomic mainnet PTB across all three is **impossible as-is**. Even degrading the iron_bank leg, the borrow→Predict hop crosses networks.

### Re-decision needed (B is wall-blocked):
- **B′ — testnet end-to-end:** do the whole loop on **testnet**, where Predict+DUSDC live; we deploy our own margin/iron_bank pools there and hold the caps to enable a USDSUI→DUSDC route. Full atomic loop works in a controlled env. Loses "runs on real mainnet protocols" — but that judging point may be unattainable anyway since Predict isn't on mainnet.
- **B″ — mainnet chain, swap the collateral:** real margin chain = xBTC or SUI collateral → borrow USDC (enabled ✓); iron_bank USDSUI supply becomes a *parallel* yield leg (= option A for the chain). Still needs a mainnet Predict, which doesn't appear to exist → likely still cross-network.
- **First, settle the prerequisite:** confirm whether a **mainnet Predict deployment exists at all**. If not, single-network mainnet is off the table and B′ (testnet) is the only way to demo the real atomic loop.

## 🚨🚨 TESTNET reality (B′ path) — RPC-verified 2026-06-16

User clarified: **Predict only exists on testnet → everything targets testnet.** Verified all deployed testnet IDs via `@mysten/deepbook-v3` SDK v1.5.0 constants + live testnet RPC. Result: **iron_bank (USDSUI) is NOT on testnet, so the three-protocol loop cannot exist on one network.**

### Testnet deployed IDs (SDK v1.5.0 `testnetPackageIds` + RPC-confirmed)
| Thing | testnet ID |
|---|---|
| DeepBook pkg | `0x22be4cade64bf2d02412c7e8d0e8beea2f78828b948118d46735315409371a3c` |
| DeepBook registry | `0x7c256edbda983a2cd6f946655f4bf3f00a41043993781f8674a7046e8c0e11d1` |
| **Margin pkg** | `0xd6a42f4df4db73d68cbeb52be66698d2fe6a9464f45ad113ca52b0c6ebd918b6` |
| **Margin registry** | `0x48d7640dfae2c6e9ceeada197a7a1643984b5a24c55a0c6c023dac77e0339f75` |
| Liquidation pkg | `0x8d69c3ef3ef580e5bf87b933ce28de19a5d0323588d1a44b9c60b4001741aa24` |
| DBUSDC coin (testnet "USDC") | `0xf7152c05930480cd740d7311b5b8b45c6f488e3a53a11c3f74a6fac36a52e0d7::DBUSDC::DBUSDC` |
| testnet margin pools | **SUI, DBUSDC, DEEP, DBTC only** — no USDSUI |
| DBUSDC margin pool | `0xf08568da93834e1ee04f09902ac7b1e78d3fdf113ab4d2106c7265e95318b14d` |

### The wall (RPC-confirmed on testnet)
- **DBUSDC borrow allowed only vs 2 deepbook pools: `SUI/DBUSDC` (`0x1c1936…`) and `DEEP/DBUSDC` (`0xe86b99…`).** ⇒ on testnet you borrow DBUSDC against **SUI or DEEP collateral**. No USDSUI route.
- **`MarginPool<USDSUI>` (iron_bank) → `notExists` on testnet.** It is mainnet-only. SDK's `USDSUI_USDC` testnet pool also `notExists` (SDK list stale).
- ⇒ **iron_bank = mainnet-only; Predict = testnet-only. They cannot be composed atomically on one network. The literal three-protocol loop is impossible on any single live network.**

### What IS buildable on testnet today (all real Mysten contracts)
A genuine **margin + Predict** loop, atomic in one PTB:
`deposit SUI (or DEEP) collateral → margin borrow DBUSDC → Predict mint(range) → [settle] redeem → repay → withdraw`.
To keep a **third protocol touch** honestly, add an **iron_bank-style supply leg using an existing testnet margin pool** (`margin_pool::supply` of SUI/DEEP/DBUSDC → SupplierCap, earns lender interest). Same iron_bank *mechanic* (margin-pool supply side), just not the USDSUI asset (USDSUI has no testnet pool, and we can't enable one — needs Mysten's testnet `marginAdminCap`).

### Re-decision (the real one):
- **B′-2leg:** honest "margin loop": SUI/DEEP collateral → borrow DBUSDC → Predict. Drop iron_bank. Clean + real, but product name "three-protocol" no longer literal.
- **B′-3touch:** above + a parallel `margin_pool::supply` yield leg = three real protocol mechanics on testnet (iron_bank mechanic, ≠ USDSUI asset). Best "three logos" story that's actually buildable. **(recommended)**
- **B′-fork-margin:** deploy our own deepbook_margin fork on testnet so we hold the admin cap and can list a USDSUI pool → literal USDSUI iron_bank works, but it's our fork, not "the real protocol." Heavy lift.

## ✅ RESOLVED 2026-06-16 — Predict `DUSDC` ≠ margin `DBUSDC` (asset chain CONFIRMED broken)

Found the live testnet Predict deployment via `deepbook-predict-cli` (npm) + its indexer + testnet RPC:
| Thing | testnet ID |
|---|---|
| Predict package (`predict-testnet-4-16`) | `0xf5ea2b3749c65d6e56507cc35388719aadb28f9cab873696a2f8687f5c785138` |
| Predict shared object | `0xc8736204d12f0a7277c86388a68bf8a194b0a14c5538ad13f22cbd8e2a38028a` |
| Predict indexer | `https://predict-server.testnet.mystenlabs.com` (`/oracles` lists markets) |
| **Predict settlement coin (DUSDC)** | `0xe95040085976bfd54a1a07225cd46c8a2b4e8e2b6732f140a0fc49850ba73e1a::dusdc::DUSDC` |
| **Margin borrow coin (DBUSDC)** | `0xf7152c05930480cd740d7311b5b8b45c6f488e3a53a11c3f74a6fac36a52e0d7::DBUSDC::DBUSDC` |

**Confirmed: Predict DUSDC (`0xe95040…::dusdc::DUSDC`) ≠ margin DBUSDC (`0xf7152c…::DBUSDC::DBUSDC`)** — different package, different module. Margin testnet pools lend only **SUI / DBUSDC / DEEP / DBTC — no DUSDC pool**, so you cannot borrow Predict's quote coin. (Note: deployed testnet `predict_manager::deposit` is **generic `Coin<T>`**, unlike `main` source's hardcoded `Coin<DUSDC>`, but the live `Predict` object is pinned to the `0xe95040…` DUSDC — verified in its content.)

### Implication for B′-3touch (must tell user)
There is **no real capital chain** between the margin leg and the Predict leg on testnet: borrowed DBUSDC can't enter Predict (needs DUSDC), and there's no DUSDC margin pool to borrow and no known DBUSDC↔DUSDC swap pool. ⇒ Even B′-3touch collapses to **three *parallel* protocol touches glued in one PTB**, not a borrow→deploy flow:
- supply leg (`margin_pool::supply`) — yield, parallel
- margin leg (SUI collateral → borrow DBUSDC) — a standalone leveraged position
- Predict leg (vault-held DUSDC → `expiry_market::mint`) — funded from vault's own DUSDC, NOT from the borrow
The "atomic single PTB across 3 real Mysten protocols" story still holds; the "recycled capital loop" story does **not**. Options to restore a real chain: (a) find/confirm a testnet DBUSDC→DUSDC swap route, or (b) make the margin leg borrow against a position and have Predict settle feed repayment (still cross-coin). Likely accept the parallel-touch framing.

**Swap route CONFIRMED ABSENT (2026-06-16):** every testnet DeepBook pool pairs DBUSDC/SUI/DEEP/WAL/DBTC/DBUSDT — **none references Predict's DUSDC `0xe95040…`** (0 hits in SDK `testnetPools`). Predict's DUSDC is a siloed faucet coin disconnected from DeepBook liquidity. ⇒ no on-chain DBUSDC→DUSDC path exists; the capital chain **cannot** be restored on testnet with existing infra. B′-3touch is locked to the **parallel-touch** framing.

## ~~⚠️ CRITICAL open arrow — Predict `DUSDC` vs margin `DBUSDC` may be different coins~~ (resolved above)
Predict source hardcodes the settlement coin as **`dusdc::dusdc::DUSDC`** (`expiry_market.move:30`, `predict_manager.move` deposit/withdraw all `Coin<DUSDC>`). But the testnet margin **DBUSDC** pool lends type **`0xf7152c05930480cd740d7311b5b8b45c6f488e3a53a11c3f74a6fac36a52e0d7::DBUSDC::DBUSDC`** — **different module name (`DBUSDC::DBUSDC` vs `dusdc::DUSDC`) ⇒ almost certainly a different coin type.**
- If they differ: borrowed DBUSDC (leg 2) **cannot feed Predict mint** (leg 3) directly → need a DBUSDC↔DUSDC swap (is there a testnet deepbook pool for it? unverified) → breaks the clean atomic chain again.
- **Cannot resolve without the deployed testnet Predict package ID** (its `dusdc` dep's on-chain type). predict is NOT in the `@mysten/deepbook-v3` SDK; `deepbook-predict-cli` (npm v0.2.0) reads IDs from `process.env` (no hardcoded testnet IDs). **→ get the testnet Predict package ID from the track/handbook resources, then RPC-inspect an `ExpiryMarket` type param.** This is the #1 thing to nail before v0.4 leg2→leg3 design.

## 🚨🚨🚨 CUSTODY MODEL — verified 2026-06-16, breaks prior "option B locked"

Verified manager abilities + auth in source. The prior decision "option B = Vault wraps the managers" is **structurally impossible**, and there's a **fatal asymmetry** between Predict and margin custody.

### Manager abilities (source-verified)
- `PredictManager` — **`has key` only (NO `store`)**. `MarginManager<B,Q>` — **`has key` only (NO `store`)**. ⇒ **neither manager can be stored as a Vault field or in a dynamic object field.** A shared Vault cannot *wrap* either manager. (`margin_manager.move:76`, `predict_manager.move:68`)

### Predict = cap-delegated → CAN be vault-custodied ✅
- `PredictTradeCap` / `PredictDepositCap` / `PredictWithdrawCap` are all **`has key, store`** (`sources/capabilities/predict_*_cap.move`). They CAN be wrapped in the Vault.
- Cap-proof model: `generate_proof_as_trader(&cap)` → `PredictTradeProof`; `deposit`/`withdraw`/trade accept `&PredictTradeProof` — **a non-owner cap holder drives the manager** (`predict_manager.move:252,413,427`; `allow_listed: VecSet<ID>`). Owner mints caps via `mint_*_cap`.
- ⇒ Vault references a shared PredictManager by ID + **holds the caps** → drives Predict mint/redeem/withdraw **without being the EOA owner**. Trustless Predict custody works. (Corrects the 2026-06-01 note "no cap delegation" — that was wrong for Predict.)

### Margin = strictly EOA-owner → CANNOT be vault-custodied ❌
- `MarginManager` has **no cap/proof delegation**. Every active op (`deposit`/`borrow_*`/`withdraw`/`repay_*`) calls `validate_owner` = `assert!(ctx.sender() == self.owner)` (`margin_manager.move:1472`). `new` sets `owner = ctx.sender()` (`:1433`); no self-owned / delegated variant. The `trade_cap` it holds is the *inner BalanceManager's* deepbook cap, not a delegation cap for its own owner-gated ops.
- ⇒ Only an **EOA** can drive the MarginManager. A shared Vault can't. Whoever owns it (keeper EOA) has unilateral `withdraw` → **can rug any standing margin position**. Margin custody **cannot be made trustless** with these contracts.

### Consequence for v0.4 (needs user decision)
A fully-trustless three-protocol vault is **not buildable**. Corrected custody architecture:
- **Predict leg:** trustless — Vault holds caps, drives via proof. ✅
- **iron_bank supply leg:** `SupplierCap` is `key, store` (verify) → likely vault-holdable too; supply/withdraw take `&SupplierCap`, not owner-gated. Likely trustless. ✅
- **Margin leg:** keeper-EOA-custodied. Options: (M1) **accept keeper-custody as an explicit trust assumption** (vault trusts strategist EOA / use a multisig EOA owner) — only viable path to keep the margin leg; (M2) open/close margin atomically per-PTB so it holds no *standing idle* LP funds (but an open position still custodies collateral with the keeper for its life → rug window = position lifetime); (M3) drop the margin leg from the trustless core (→ not "three protocol"). 
- **This invalidates "option B locked".** Real model = "Vault custodies Predict (+iron_bank) via caps; margin leg is keeper-custodied under a stated trust assumption." Must confirm before v0.4.

## Open items before v0.4 spec rewrite
- [ ] **Confirm Predict's deployed mainnet settlement coin** (DUSDC vs real USDC) — `main` source says DUSDC but DUSDC = testnet test token. RPC-inspect the deployed Predict package's `ExpiryMarket` type params.
- [ ] **Find/confirm a margin-enabled deepbook pool** where USDSUI is collateral and the borrow asset is usable for Predict. SUI_USDSUI / USDSUI_USDC configs are commented-out in `marginPrep.ts` → verify on-chain whether actually registered+enabled.
- [ ] Decide loop option A / B / C → drives the whole v0.4 thesis.
- [ ] Testnet caveat: `constants.ts` testnet margin-pool caps are mostly empty `""` → margin pools likely **not deployed on testnet**; demo env (currently testnet) may force option C or a mainnet demo.
