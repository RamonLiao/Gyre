/// Sole LP-facing deposit/withdraw entry (Slice A). Reads EVERY installed leg
/// — iron_bank exact value from the shared &MarginPool, predict df-mark — and
/// forwards both to the dep-free vault pricing. Orchestration only, ZERO
/// arithmetic (all NAV/share/freshness logic lives in nav/vault). Imports both
/// adapters -> build + e2e only, NOT unit-testable.
module triloop::lp;

use sui::clock::Clock;
use sui::coin::Coin;
use triloop::errors;
use triloop::nav;
use triloop::ironbank_adapter;
use triloop::predict_adapter;
use triloop::share::SHARE;
use triloop::vault::{Self, Vault};
use deepbook_margin::margin_pool::MarginPool;

/// iron_bank exact value (0 if no cap installed). &MarginPool is immutable (F3).
fun ironbank_value<Q, S>(vault: &Vault<Q, S>, pool: &MarginPool<Q>, clock: &Clock): u64 {
    if (ironbank_adapter::has_cap(vault::uid(vault))) {
        ironbank_adapter::supply_value(vault::uid(vault), pool, clock)
    } else { 0 }
}

/// predict df-mark; on deposit assert fresh when a PLP position is held (a
/// stale/high mark must not let a depositor dilute LPs). `assert_fresh`
/// toggles the freshness gate (deposit=true, withdraw-floor=false).
fun predict_value<Q, S>(vault: &Vault<Q, S>, clock: &Clock, assert_fresh: bool): u64 {
    let (value, ts) = predict_adapter::read_mark(vault::uid(vault));
    if (assert_fresh && predict_adapter::has_plp(vault::uid(vault))) {
        assert!(nav::mark_fresh(ts, clock.timestamp_ms()), errors::stale_mark());
    };
    value
}

public fun deposit<Q, S>(
    vault: &mut Vault<Q, S>, payment: Coin<Q>,
    pool: &MarginPool<Q>, clock: &Clock, ctx: &mut TxContext,
): Coin<SHARE> {
    let ib = ironbank_value(vault, pool, clock);
    let pv = predict_value(vault, clock, true);
    vault::deposit(vault, payment, ib, pv, ctx)
}

public fun withdraw<Q, S>(
    vault: &mut Vault<Q, S>, shares: Coin<SHARE>,
    pool: &MarginPool<Q>, clock: &Clock, ctx: &mut TxContext,
): Coin<Q> {
    let ib = ironbank_value(vault, pool, clock);
    let pv = predict_value(vault, clock, false); // floor, no freshness assert
    vault::withdraw(vault, shares, ib, pv, ctx)
}
