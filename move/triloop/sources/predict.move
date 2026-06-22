/// Public Predict LP-supply business layer (Plan 2b / Slice A). LP deposit/withdraw
/// now go through triloop::lp (unified multi-leg entry). This module retains the
/// AdminCap install entry and the StrategistCap rebalance + update_mark entries only.
/// Build + e2e only.
module triloop::predict;

use sui::clock::Clock;
use sui::coin::{Self, Coin};
use sui::event;
use triloop::predict_adapter as adapter;
use triloop::errors;
use triloop::vault::{Self, Vault, AdminCap, StrategistCap};
use predict::predict::Predict;

public struct PredictSupplied has copy, drop { vault_id: ID, amount: u64, held_plp: u64, epoch: u64 }
public struct PredictWithdrawn has copy, drop { vault_id: ID, payout: u64, held_plp: u64, epoch: u64 }
public struct MarkUpdated has copy, drop { vault_id: ID, value: u64, ts_ms: u64, epoch: u64 }

public fun install_predict<Q, S>(_: &AdminCap, vault: &mut Vault<Q, S>, predict: &Predict) {
    adapter::install(vault::uid_mut(vault), predict);
}

public fun supply_to_predict<Q, S>(
    _: &StrategistCap, vault: &mut Vault<Q, S>, predict: &mut Predict,
    amount: u64, clock: &Clock, ctx: &mut TxContext,
) {
    vault::assert_rebalanceable(vault);
    let vault_id = object::id(vault);
    let epoch = vault::epoch(vault);
    let funds = vault::take_sleeve(vault, amount);   // aborts if amount > sleeve
    let c = coin::from_balance(funds, ctx);
    adapter::supply<S>(vault::uid_mut(vault), predict, c, clock, ctx);
    let held = adapter::held_plp(vault::uid(vault));
    event::emit(PredictSupplied { vault_id, amount, held_plp: held, epoch });
}

public fun withdraw_from_predict<Q, S>(
    _: &StrategistCap, vault: &mut Vault<Q, S>, predict: &mut Predict,
    plp_amount: Option<u64>, clock: &Clock, ctx: &mut TxContext,
) {
    vault::assert_rebalanceable(vault);
    let vault_id = object::id(vault);
    let epoch = vault::epoch(vault);
    let c = adapter::withdraw<S>(vault::uid_mut(vault), predict, plp_amount, clock, ctx);
    let payout = coin::value(&c);
    vault::return_sleeve(vault, coin::into_balance(c));
    let held = adapter::held_plp(vault::uid(vault));
    event::emit(PredictWithdrawn { vault_id, payout, held_plp: held, epoch });
}

/// StrategistCap pushes a conservative mark (computed off-chain at the floor ratio).
/// The adapter bounds it by held PLP on-chain (EMarkTooHigh).
public fun update_mark<Q, S>(
    _: &StrategistCap, vault: &mut Vault<Q, S>, value: u64, clock: &Clock,
) {
    vault::assert_version(vault);
    let vault_id = object::id(vault);
    let epoch = vault::epoch(vault);
    let ts = clock.timestamp_ms();
    adapter::set_mark(vault::uid_mut(vault), value, ts);
    event::emit(MarkUpdated { vault_id, value, ts_ms: ts, epoch });
}
