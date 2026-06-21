/// Interface stub — see Move.toml. Declares ONLY the deepbook_margin::margin_pool types
/// and the four functions the iron_bank adapter calls, with signatures matching the real
/// package verbatim (deepbookv3 @ SHA 012346589506b773343c9b1a09664ca23464e607).
/// Bodies `abort 0` never execute on-chain — the real upgraded package runs at runtime.
module deepbook_margin::margin_pool;

use sui::clock::Clock;
use sui::coin::Coin;
use deepbook_margin::margin_registry::MarginRegistry;

/// Real abilities: `key, store`; `phantom Asset`. Field layout is irrelevant to linking
/// (external structs are referenced by handle), so a single `id` placeholder suffices.
public struct MarginPool<phantom Asset> has key, store {
    id: UID,
}

/// Real abilities: `key, store`.
public struct SupplierCap has key, store {
    id: UID,
}

/// Permissionless: mints a supply capability. Real return: SupplierCap.
public fun mint_supplier_cap(
    _registry: &MarginRegistry,
    _clock: &Clock,
    _ctx: &mut TxContext,
): SupplierCap {
    abort 0
}

/// Supply `coin` to the pool. Real return: new supply shares (u64).
public fun supply<Asset>(
    _self: &mut MarginPool<Asset>,
    _registry: &MarginRegistry,
    _supplier_cap: &SupplierCap,
    _coin: Coin<Asset>,
    _referral: Option<ID>,
    _clock: &Clock,
): u64 {
    abort 0
}

/// Withdraw `amount` (None = all) from the pool. Real return: Coin<Asset>.
public fun withdraw<Asset>(
    _self: &mut MarginPool<Asset>,
    _registry: &MarginRegistry,
    _supplier_cap: &SupplierCap,
    _amount: Option<u64>,
    _clock: &Clock,
    _ctx: &mut TxContext,
): Coin<Asset> {
    abort 0
}

/// Read principal + accrued for a cap id. Real return: u64.
public fun user_supply_amount<Asset>(
    _self: &MarginPool<Asset>,
    _supplier_cap_id: ID,
    _clock: &Clock,
): u64 {
    abort 0
}
