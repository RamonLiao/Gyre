/// SOLE import site for the external predict package (Plan 2b LP-supply leg). Holds the
/// vault's Coin<PLP> + the pinned Predict id + the keeper mark in dynamic fields on the
/// vault UID so external types never reach vault.move. NOT Move-unit-testable — build + e2e.
module triloop::predict_adapter;

use std::option::Option;
use sui::clock::Clock;
use sui::coin::{Self, Coin};
use sui::dynamic_field as df;
use triloop::errors;
use triloop::nav;
use predict::predict::{Self as predict, Predict};
use predict::plp::PLP;

public struct PlpKey() has copy, drop, store;      // holds Coin<PLP>
public struct PredictKey() has copy, drop, store;  // pinned Predict object id
public struct MarkKey() has copy, drop, store;     // holds Mark
public struct Mark has copy, drop, store { value: u64, ts_ms: u64 }

public(package) fun install(vault_uid: &mut UID, predict: &Predict) {
    assert!(!df::exists(vault_uid, PredictKey()), errors::cap_already_installed());
    df::add(vault_uid, PredictKey(), object::id(predict));
}

fun assert_predict(vault_uid: &UID, predict: &Predict) {
    assert!(df::exists(vault_uid, PredictKey()), errors::wrong_predict());
    let pinned: ID = *df::borrow(vault_uid, PredictKey());
    assert!(object::id(predict) == pinned, errors::wrong_predict());
}

public(package) fun is_installed(vault_uid: &UID): bool { df::exists(vault_uid, PredictKey()) }

public(package) fun has_plp(vault_uid: &UID): bool { df::exists(vault_uid, PlpKey()) }

public(package) fun held_plp(vault_uid: &UID): u64 {
    if (df::exists(vault_uid, PlpKey())) {
        coin::value<PLP>(df::borrow(vault_uid, PlpKey()))
    } else { 0 }
}

public(package) fun supply<S>(
    vault_uid: &mut UID, predict_obj: &mut Predict, coin: Coin<S>, clock: &Clock, ctx: &mut TxContext,
) {
    assert_predict(vault_uid, predict_obj);
    let plp = predict::supply<S>(predict_obj, coin, clock, ctx);
    if (df::exists(vault_uid, PlpKey())) {
        let held: &mut Coin<PLP> = df::borrow_mut(vault_uid, PlpKey());
        coin::join(held, plp);
    } else {
        df::add(vault_uid, PlpKey(), plp);
    }
}

public(package) fun withdraw<S>(
    vault_uid: &mut UID, predict_obj: &mut Predict, plp_amount: Option<u64>, clock: &Clock, ctx: &mut TxContext,
): Coin<S> {
    assert_predict(vault_uid, predict_obj);
    let held: &mut Coin<PLP> = df::borrow_mut(vault_uid, PlpKey());
    let to_redeem = if (plp_amount.is_some()) {
        coin::split(held, *plp_amount.borrow(), ctx)
    } else {
        let all = coin::value(held);
        coin::split(held, all, ctx)
    };
    predict::withdraw<S>(predict_obj, to_redeem, clock, ctx)
}

/// Keeper-pushed mark, upper-bounded by the on-chain held PLP amount (drain defense).
public(package) fun set_mark(vault_uid: &mut UID, value: u64, ts_ms: u64) {
    assert!(nav::mark_within_bound(value, held_plp(vault_uid)), errors::mark_too_high());
    if (df::exists(vault_uid, MarkKey())) {
        let m: &mut Mark = df::borrow_mut(vault_uid, MarkKey());
        m.value = value; m.ts_ms = ts_ms;
    } else {
        df::add(vault_uid, MarkKey(), Mark { value, ts_ms });
    }
}

public(package) fun read_mark(vault_uid: &UID): (u64, u64) {
    if (df::exists(vault_uid, MarkKey())) {
        let m: &Mark = df::borrow(vault_uid, MarkKey());
        (m.value, m.ts_ms)
    } else { (0, 0) }
}
