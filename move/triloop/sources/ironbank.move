/// Public iron_bank business layer (Plan 2a). LP deposit/withdraw read the EXACT
/// supply value from the real &MarginPool (0 when no cap installed) and forward it
/// to the dep-free vault pricing. NOT Move-unit-testable — build + TS e2e only.
module triloop::ironbank;

use sui::clock::Clock;
use sui::coin::Coin;
use triloop::ironbank_adapter as adapter;
use triloop::share::SHARE;
use triloop::vault::{Self, Vault, AdminCap};
use deepbook_margin::margin_pool::MarginPool;
use deepbook_margin::margin_registry::MarginRegistry;

/// Admin one-time cap install. Delegates the one-time assert to the adapter
/// (ECapAlreadyInstalled). `Q` must equal the pool coin (DBUSDC) at the call site.
public fun install_supplier_cap<Q, S>(
    _: &AdminCap,
    vault: &mut Vault<Q, S>,
    registry: &MarginRegistry,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    adapter::install_cap(vault::uid_mut(vault), registry, clock, ctx);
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
    vault::deposit(vault, payment, value, ctx)
}

public fun withdraw<Q, S>(
    vault: &mut Vault<Q, S>,
    shares: Coin<SHARE>,
    pool: &MarginPool<Q>,
    clock: &Clock,
    ctx: &mut TxContext,
): Coin<Q> {
    let value = read_value(vault, pool, clock);
    vault::withdraw(vault, shares, value, ctx)
}

/// Exact value via the adapter, or 0 before install (so deposit works pre-iron_bank).
fun read_value<Q, S>(vault: &Vault<Q, S>, pool: &MarginPool<Q>, clock: &Clock): u64 {
    if (adapter::has_cap(vault::uid(vault))) {
        adapter::supply_value(vault::uid(vault), pool, clock)
    } else {
        0
    }
}
