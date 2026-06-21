/// Public iron_bank business layer (Plan 2a). LP deposit/withdraw read the EXACT
/// supply value from the real &MarginPool (0 when no cap installed) and forward it
/// to the dep-free vault pricing. NOT Move-unit-testable — build + TS e2e only.
module triloop::ironbank;

use sui::clock::Clock;
use sui::coin::{Self, Coin};
use sui::event;
use triloop::ironbank_adapter as adapter;
use triloop::predict_adapter;
use triloop::errors;
use triloop::share::SHARE;
use triloop::vault::{Self, Vault, AdminCap, StrategistCap};
use deepbook_margin::margin_pool::MarginPool;
use deepbook_margin::margin_registry::MarginRegistry;

/// Admin one-time cap install. Delegates the one-time assert to the adapter
/// (ECapAlreadyInstalled). `Q` must equal the pool coin (DBUSDC) at the call site.
/// Pins the pool object ID so every subsequent read/supply/withdraw is bound to it.
public fun install_supplier_cap<Q, S>(
    _: &AdminCap,
    vault: &mut Vault<Q, S>,
    pool: &MarginPool<Q>,
    registry: &MarginRegistry,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    assert!(!predict_adapter::is_installed(vault::uid(vault)), errors::leg_conflict());
    adapter::install_cap(vault::uid_mut(vault), pool, registry, clock, ctx);
}

/// Read exact iron_bank value (0 if no cap yet), then price the deposit off it.
public fun deposit<Q, S>(
    vault: &mut Vault<Q, S>,
    payment: Coin<Q>,
    pool: &MarginPool<Q>,
    clock: &Clock,
    ctx: &mut TxContext,
): Coin<SHARE> {
    let value = read_value(vault, pool, clock);
    vault::deposit(vault, payment, value, 0, ctx)
}

public fun withdraw<Q, S>(
    vault: &mut Vault<Q, S>,
    shares: Coin<SHARE>,
    pool: &MarginPool<Q>,
    clock: &Clock,
    ctx: &mut TxContext,
): Coin<Q> {
    let value = read_value(vault, pool, clock);
    vault::withdraw(vault, shares, value, 0, ctx)
}

/// Exact value via the adapter, or 0 before install (so deposit works pre-iron_bank).
fun read_value<Q, S>(vault: &Vault<Q, S>, pool: &MarginPool<Q>, clock: &Clock): u64 {
    if (adapter::has_cap(vault::uid(vault))) {
        adapter::supply_value(vault::uid(vault), pool, clock)
    } else {
        0
    }
}

// ── StrategistCap rebalance ──────────────────────────────────────────────────

public struct SupplyExecuted has copy, drop {
    vault_id: ID,
    amount: u64,
    supply_value_after: u64,
    epoch: u64,
}

public struct WithdrawExecuted has copy, drop {
    vault_id: ID,
    amount: u64,
    supply_value_after: u64,
    epoch: u64,
}

/// StrategistCap-gated. Idle-only rebalance: move `amount` idle DBUSDC into the
/// pool. Does NOT touch LoopPosition/InLoop (that is the 2c margin loop).
public fun supply_to_pool<Q, S>(
    _: &StrategistCap,
    vault: &mut Vault<Q, S>,
    pool: &mut MarginPool<Q>,
    registry: &MarginRegistry,
    amount: u64,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    vault::assert_rebalanceable(vault);
    let vault_id = object::id(vault);
    let epoch = vault::epoch(vault);
    let funds = vault::take_idle(vault, amount);              // aborts if amount > idle
    let c = coin::from_balance(funds, ctx);
    adapter::supply(vault::uid(vault), pool, registry, c, clock);
    let value_after = adapter::supply_value(vault::uid(vault), pool, clock);
    event::emit(SupplyExecuted { vault_id, amount, supply_value_after: value_after, epoch });
}

/// StrategistCap-gated. Pull `amount` (None = all) from the pool back to idle.
public fun withdraw_from_pool<Q, S>(
    _: &StrategistCap,
    vault: &mut Vault<Q, S>,
    pool: &mut MarginPool<Q>,
    registry: &MarginRegistry,
    amount: Option<u64>,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    vault::assert_rebalanceable(vault);
    let vault_id = object::id(vault);
    let epoch = vault::epoch(vault);
    let c = adapter::withdraw(vault::uid(vault), pool, registry, amount, clock, ctx);
    let got = coin::value(&c);
    vault::return_idle(vault, coin::into_balance(c));
    let value_after = adapter::supply_value(vault::uid(vault), pool, clock);
    event::emit(WithdrawExecuted { vault_id, amount: got, supply_value_after: value_after, epoch });
}
