/// Interface stub — predict AMM LP vault (0xf5ea…5138). Types + only the fns the predict
/// adapter calls, signatures matching the deployed package (move-notes "Plan 2b §0b").
/// Bodies `abort 0` never execute — the real package runs at runtime. Build-gated only.
module predict::predict;

use sui::clock::Clock;
use sui::coin::Coin;
use predict::plp::PLP;

/// Real abilities: `key`. Shared AMM vault object. `id` placeholder suffices for linking.
public struct Predict has key { id: UID }

/// Supply `coin` as LP; returns LP tokens. Real return: Coin<PLP>.
public fun supply<T>(
    _self: &mut Predict, _coin: Coin<T>, _clock: &Clock, _ctx: &mut TxContext,
): Coin<PLP> { abort 0 }

/// Redeem `plp` for the underlying. Real return: Coin<T>.
public fun withdraw<T>(
    _self: &mut Predict, _plp: Coin<PLP>, _clock: &Clock, _ctx: &mut TxContext,
): Coin<T> { abort 0 }
