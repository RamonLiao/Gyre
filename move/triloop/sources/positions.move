/// Plan 1c: hot-potato loop lifecycle + risk invariant. Lets a shared Vault
/// enforce leverage/LTV/provenance on a MarginManager it cannot custody.
/// Dependency-injected: record_and_check takes primitives (Plan 2 adapter reads
/// the real &MarginManager/&PredictPosition and feeds them in).
module triloop::positions;

use triloop::errors;
use triloop::ltv;
use triloop::vault::{Self, Vault, StrategistCap};

/// Hot potato — NO abilities → must be consumed in-PTB by `finalize_loop`.
/// Binds the loop to (vault, epoch, manager) at OPEN time → provenance anchor.
/// Risk limits are snapshotted at open so post-open vault changes don't affect
/// the in-flight loop (CF-5 / F5).
public struct LoopPosition {
    vault_id: ID,
    epoch: u64,
    expected_manager_id: ID,
    max_leverage_bps: u64,
    ltv_limit_bps: u64,
}

/// StrategistCap-gated. Flips vault Idle -> InLoop and mints the potato.
/// `public` (not entry): client PTB composes producer/consumer by value (Protocol 124).
public fun open_loop_begin<Quote, Sleeve>(
    _: &StrategistCap,
    vault: &mut Vault<Quote, Sleeve>,
    expected_manager_id: ID,
): LoopPosition {
    let vault_id = object::id(vault);
    let epoch = vault::epoch(vault);
    let max_leverage_bps = vault::max_leverage_bps(vault);
    let ltv_limit_bps = vault::ltv_limit_bps(vault);
    vault::start_loop(vault); // asserts version/!killed/Idle
    LoopPosition { vault_id, epoch, expected_manager_id, max_leverage_bps, ltv_limit_bps }
}

/// The read-only-ref invariant. `public` so Plan 2's adapter calls it after
/// reading the real &MarginManager/&PredictPosition. Read-only on the potato
/// (it survives to finalize). Asserts (in order): vault provenance, epoch
/// provenance, manager provenance, then leverage + LTV bounds.
public fun record_and_check<Quote, Sleeve>(
    pos: &LoopPosition,
    vault: &Vault<Quote, Sleeve>,
    collateral: u64,
    borrowed: u64,
    payoff_floor: u64,
    actual_manager_id: ID,
) {
    assert!(pos.vault_id == object::id(vault), errors::vault_mismatch());   // EVaultMismatch
    assert!(pos.epoch == vault::epoch(vault), errors::epoch_mismatch());    // EEpochMismatch (inert until Plan 2 epoch bump)
    assert!(actual_manager_id == pos.expected_manager_id, errors::predict_manager_mismatch());
    ltv::assert_within_bounds(collateral, borrowed, payoff_floor,
        pos.max_leverage_bps, pos.ltv_limit_bps);
}

/// SOLE consumer of the potato → the risk gate is UNSKIPPABLE (calls
/// record_and_check before consuming). Flips InLoop -> Idle.
/// `public` (not entry): consumes a hot-potato arg (Protocol 124).
/// NOTE arg order: (vault, pos, ...) here vs record_and_check's (pos, vault, ...)
/// — `vault` leads here to match the `&mut`-receiver PTB convention.
public fun finalize_loop<Quote, Sleeve>(
    vault: &mut Vault<Quote, Sleeve>,
    pos: LoopPosition,
    collateral: u64,
    borrowed: u64,
    payoff_floor: u64,
    actual_manager_id: ID,
) {
    record_and_check(&pos, vault, collateral, borrowed, payoff_floor, actual_manager_id);
    let LoopPosition { vault_id: _, epoch: _, expected_manager_id: _,
        max_leverage_bps: _, ltv_limit_bps: _ } = pos; // destructure-consume
    vault::end_loop(vault);
    vault::bump_epoch(vault);
}
