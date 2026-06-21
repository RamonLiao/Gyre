/// SOLE import site for the external margin package (Plan 2a iron_bank leg).
/// Stores the vault's SupplierCap in a dynamic field on the vault UID so the
/// external cap type never appears in vault.move. NOT Move-unit-testable —
/// validated by `sui move build` + the TS e2e script only (CLAUDE Rule 12).
module triloop::ironbank_adapter;

use std::option::Option;
use sui::clock::Clock;
use sui::coin::Coin;
use sui::dynamic_field as df;
use triloop::errors;
use deepbook_margin::margin_pool::{Self as margin_pool, MarginPool, SupplierCap};
use deepbook_margin::margin_registry::MarginRegistry;

/// Dynamic-field key for the vault-custodied SupplierCap.
public struct CapKey has copy, drop, store {}

/// Dynamic-field key for the pinned pool object ID.
public struct PoolKey() has copy, drop, store;

/// One-time: mint a SupplierCap and attach it (and pin the pool id) to the vault UID.
/// Aborts ECapAlreadyInstalled if one is already present.
public(package) fun install_cap<T>(
    vault_uid: &mut UID,
    pool: &MarginPool<T>,
    registry: &MarginRegistry,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    assert!(!df::exists(vault_uid, CapKey {}), errors::cap_already_installed());
    let cap = margin_pool::mint_supplier_cap(registry, clock, ctx);
    df::add(vault_uid, CapKey {}, cap);
    df::add(vault_uid, PoolKey(), object::id(pool));
}

/// Assert the supplied pool matches the one pinned at install time.
fun assert_pool<T>(vault_uid: &UID, pool: &MarginPool<T>) {
    assert!(df::exists(vault_uid, PoolKey()), errors::no_supplier_cap());
    let pinned: ID = *df::borrow(vault_uid, PoolKey());
    assert!(object::id(pool) == pinned, errors::wrong_pool());
}

public(package) fun has_cap(vault_uid: &UID): bool {
    df::exists(vault_uid, CapKey {})
}

fun borrow_cap(vault_uid: &UID): &SupplierCap {
    assert!(df::exists(vault_uid, CapKey {}), errors::no_supplier_cap());
    df::borrow(vault_uid, CapKey {})
}

/// Exact supply value (principal + accrued) for NAV. Reads the real &MarginPool.
/// Aborts EWrongPool if `pool` is not the one pinned at install time.
public(package) fun supply_value<T>(
    vault_uid: &UID,
    pool: &MarginPool<T>,
    clock: &Clock,
): u64 {
    assert_pool(vault_uid, pool);
    let cap = borrow_cap(vault_uid);
    margin_pool::user_supply_amount(pool, object::id(cap), clock)
}

/// Supply `coin` into the pool; returns the new share/principal figure.
/// Aborts EWrongPool if `pool` is not the one pinned at install time.
public(package) fun supply<T>(
    vault_uid: &UID,
    pool: &mut MarginPool<T>,
    registry: &MarginRegistry,
    coin: Coin<T>,
    clock: &Clock,
): u64 {
    assert_pool(vault_uid, pool);
    let cap = borrow_cap(vault_uid);
    margin_pool::supply(pool, registry, cap, coin, option::none(), clock)
}

/// Withdraw `amount` (None = all) from the pool back to a Coin.
/// Aborts EWrongPool if `pool` is not the one pinned at install time.
public(package) fun withdraw<T>(
    vault_uid: &UID,
    pool: &mut MarginPool<T>,
    registry: &MarginRegistry,
    amount: Option<u64>,
    clock: &Clock,
    ctx: &mut TxContext,
): Coin<T> {
    assert_pool(vault_uid, pool);
    let cap = borrow_cap(vault_uid);
    margin_pool::withdraw(pool, registry, cap, amount, clock, ctx)
}
