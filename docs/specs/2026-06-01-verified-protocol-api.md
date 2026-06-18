# Verified Protocol API — Predict + Margin (unblocks spec §5/§15B)

_Verified 2026-06-01 against canonical source: `MystenLabs/deepbookv3` **`main`** branch, sparse-cloned to `/tmp/dbv3_predict`._
_Caveat: `main` may be slightly ahead of the testnet-deployed package. Re-pin `rev` before coding; signatures below are authoritative for `main`._

## TL;DR — what changed vs spec assumptions

| Spec assumption | Reality | Impact |
|---|---|---|
| `mint_range(...)` | Real name is **`expiry_market::mint`** | rename in §5 |
| `redeem_permissionless(...)` | Real name **`expiry_market::redeem`**, and it is **OWNER-ONLY**, not permissionless | **ADR / keeper-split impact** — see below |
| Predict manager per-market/epoch (feared flip) | **Per-account / per-owner global**, one PredictManager spans all `ExpiryMarket`s via `Table<ID, ExpiryTradingSummary>` | decision #3 (per-vault manager) **does NOT flip** for this reason ✓ |
| settle = permissionless (decision #2) | **HOLDS** — `redeem`'s SETTLED branch is permissionless (= handbook's `redeem_permissionless`); only LIVE early-close is owner-only. Plus `claim_trading_loss_rebate` permissionless. | decision#2 settle ✓; deleverage (live early-close) still owner-only ✗ |
| generic settlement coin | Predict settles in **`DUSDC`** (hardcoded `Coin<DUSDC>`) | loop quote asset constrained |

## THE CRUX — owner-gating, no cap delegation (NEW finding, decision-grade)

Both protocols gate active operations on **`ctx.sender() == owner` (an EOA)**, with NO capability-delegation path for trading:

- Predict: `predict_manager::assert_owner` → `ctx.sender() == balance_manager.owner()` (predict_manager.move:312). `mint`/`redeem` both call it. owner = `ctx.sender()` at `new` (`PredictManagerKey(ctx.sender(),0)`, :180). Manager wraps `BalanceManager` + `DepositCap` only — **no TradeCap exposed** for external delegation.
- Margin: `margin_manager::validate_owner` → `ctx.sender() == self.owner` (margin_manager.move:1476). owner = `ctx.sender()` at creation (:1433). `TradeCap` is held internally (:84) only to generate trade proofs / set referral — not delegatable out.

**Consequence:** a shared `Vault` object can NEVER be `ctx.sender()`, so it cannot itself be the owner that drives `mint`/`borrow`. Only an EOA can. This is the architectural fork (see `progress.md` Blockers → resolved + open decision).

---

## Predict — `predict` package

### Objects
```move
// predict_manager.move:34 — SHARED, has key. Per-account (derived by owner address).
public struct PredictManager has key {
    id: UID,
    balance_manager: BalanceManager,   // WRAPS a BalanceManager (owner = creator EOA)
    deposit_cap: DepositCap,           // only DepositCap; NO TradeCap
    builder_code_id: Option<ID>,
    positions: Table<PositionKey, bool>,
    expiry_summaries: Table<ID, ExpiryTradingSummary>,  // spans all ExpiryMarkets
    active_stake: u64, inactive_stake: u64, stake_epoch: u64,
}
// expiry_market.move:42 — SHARED, has key. One per expiry timestamp.
public struct ExpiryMarket has key { id, market_oracle_id, pyth_lazer_feed_id, expiry,
    trading_loss_rebate_rate, allocated_capital, lp_cash_balance: Balance<DUSDC>,
    fee_balance: Balance<DUSDC>, ..., strike_exposure, allowed_versions, mint_paused }
```
`new` is `public(package)` — PredictManager is minted through the registry, not freely. `share()` shares it.

### Key entry signatures
```move
// OPEN a position — OWNER-ONLY (mint_internal → assert_owner). Returns order_id (u256).
public fun mint(
    market: &mut ExpiryMarket, manager: &mut PredictManager, config: &ProtocolConfig,
    market_oracle: &MarketOracle, pyth: &PythSource,
    lower_strike: u64, higher_strike: u64, quantity: u64, leverage: u64,
    clock: &Clock, ctx: &mut TxContext,
): u256                                  // expiry_market.move:211
// no Coin arg — pulls from manager's internal DUSDC balance. leverage 1e9-scaled.

// CLOSE/redeem — DISPATCHER with TWO paths (expiry_market.move:246). Auth depends on market state:
//   • market_oracle.is_settled() == true  → redeem_settled_internal (:767) — NO owner check = PERMISSIONLESS.
//        Requires full close (close_quantity == order.quantity, else EFullCloseRequired). payout → manager via deposit_cap.
//        ⇒ THIS is the handbook's "predict::redeem_permissionless". Enables permissionless settle keepers. ✓ decision#2
//   • not settled (live early-close) → redeem_live_internal (:708) — assert_owner ⇒ OWNER-ONLY.
//        ⇒ permissionless DELEVERAGE via Predict early-redeem is NOT possible (only protocol's own `liquidate`, which pays user nothing).
//   • liquidated order → redeem_liquidated_order (no payout).
public fun redeem(
    market: &mut ExpiryMarket, manager: &mut PredictManager, config: &ProtocolConfig,
    market_oracle: &MarketOracle, pyth: &PythSource,
    order_id: u256, close_quantity: u64, clock: &Clock, ctx: &mut TxContext,
): (u256, Option<u256>)                  // expiry_market.move:246

// PERMISSIONLESS settle of trading-loss rebate (credited via deposit_cap; any caller).
public fun claim_trading_loss_rebate(
    market: &mut ExpiryMarket, manager: &mut PredictManager, config: &ProtocolConfig,
    market_oracle: &MarketOracle, ctx: &mut TxContext,
)                                        // expiry_market.move:329

// PERMISSIONLESS liquidation pass over leveraged orders.
public fun liquidate(market: &mut ExpiryMarket, ...)   // expiry_market.move (one bounded pass)
```
Manager funds: `deposit(Coin<DUSDC>)` / `withdraw(...)` both owner-only; `deposit_permissionless(Coin<DUSDC>)` is `public(package)` (for protocol payouts).

---

## Margin — `deepbook_margin` package (the "iron bank" = `MarginPool`)

### Objects
```move
// margin_manager.move:76 — SHARED, has key. Wraps BalanceManager. owner: address.
public struct MarginManager<phantom BaseAsset, phantom QuoteAsset> has key {
    id, owner: address, deepbook_pool: ID, margin_pool_id: Option<ID>,
    balance_manager: BalanceManager, deposit_cap: DepositCap,
    withdraw_cap: WithdrawCap, trade_cap: TradeCap,    // caps held internally, not delegatable
    borrowed_base_shares: u64, borrowed_quote_shares: u64,
    take_profit_stop_loss: TakeProfitStopLoss, extra_fields,
}
```

### Lending pool (supply/withdraw) — needs `SupplierCap`
```move
public fun supply<Asset>(self: &mut MarginPool<Asset>, registry: &MarginRegistry,
    supplier_cap: &SupplierCap, coin: Coin<Asset>, referral: Option<ID>, clock: &Clock): u64   // :314 (returns shares)
public fun withdraw<Asset>(self: &mut MarginPool<Asset>, registry: &MarginRegistry,
    supplier_cap: &SupplierCap, amount: Option<u64>, clock: &Clock, ctx: &mut TxContext): Coin<Asset>  // :357
```

### Borrow / repay — OWNER-ONLY, Pyth-gated
```move
public fun borrow_base<B,Q>(self: &mut MarginManager<B,Q>, registry: &MarginRegistry,
    base_margin_pool: &mut MarginPool<B>, base_oracle: &PriceInfoObject, quote_oracle: &PriceInfoObject,
    pool: &Pool<B,Q>, loan_amount: u64, clock: &Clock, ctx: &mut TxContext)   // :597 (void; credits manager)
public fun borrow_quote<B,Q>(...) // :641  (symmetric, MarginPool<Q>)
public fun repay_base<B,Q>(self, registry, margin_pool: &mut MarginPool<B>,
    amount: Option<u64>, clock, ctx): u64   // :686 (returns amount repaid)
public fun repay_quote<B,Q>(...) // :708
```
Both borrows need BOTH oracles + the `&Pool` + `&mut MarginPool` in the same PTB (Pyth freshness).

### Health / liquidation
```move
public fun risk_ratio<B,Q>(self, registry, base_oracle, quote_oracle, pool,
    base_margin_pool, quote_margin_pool, clock): u64   // :916  (health factor; <threshold ⇒ liquidatable)
public fun liquidate<B,Q,DebtAsset>(self: &mut MarginManager<B,Q>, registry,
    base_oracle, quote_oracle, margin_pool: &mut MarginPool<DebtAsset>, pool: &mut Pool<B,Q>,
    repay_coin: Coin<DebtAsset>, clock, ctx): (Coin<B>, Coin<Q>, Coin<DebtAsset>)  // :729 PERMISSIONLESS
```
Creation: `new<B,Q>(pool, deepbook_registry, margin_registry, clock, ctx): ID` (:363) — shares manager, owner = sender.

---

## iron_bank — the 3rd leg (REAL, but API still UNVERIFIED)

Per Sui Overflow HANDBOOK track 4: `iron_bank` = **"permissioned USDsui supply with the Slush user vault on top"**, a separate Mysten protocol **already live on Sui mainnet** — NOT part of `MystenLabs/deepbookv3` (grep of the repo = absent; that's expected, wrong repo). The intended loop:
> "Borrow dUSDC on `deepbook_margin` against an `iron_bank` USDsui share token, deploy the borrow into Predict ranges, repay from settlement payouts."

**Still `[VERIFY]` — not yet located/read:**
- `iron_bank` Move source / package ID (separate repo or decompile mainnet package). `supply(USDsui) → share token` + `withdraw` signatures.
- The **share-token type** and whether `deepbook_margin`'s `MarginManager.deposit` / margin registry actually accepts it as collateral (handbook asserts the composition works; the typing path is unconfirmed). MarginManager is `<Base,Quote>` per a specific DeepBook pool — needs a pool/registry entry where the iron_bank share is a recognized collateral asset.
- "**permissioned**" supply → may require an allowlist/cap to call `supply`. Affects whether a vault/keeper can freely open the leg.
- **DUSDC vs USDsui**: iron_bank deals in USDsui; Predict settles in DUSDC; margin borrows dUSDC. Confirm the asset graph (USDsui collateral → dUSDC debt → dUSDC into Predict) and any swap leg.

**Action:** locate iron_bank source (gh search failed unauthenticated; try Mysten mainnet package decompile via `sui-decompile`, or ask user for repo/package ID).

## Open decision forced by this verification (see progress.md)
Owner-gating + no-cap-delegation forces a fork between **decision #1 (no-adapter / pure client PTB)** and **fund custody**. Resolved direction TBD with user.
