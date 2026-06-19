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
public struct LoopPosition {
    vault_id: ID,
    epoch: u64,
    expected_manager_id: ID,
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
    vault::start_loop(vault); // asserts version/!killed/Idle
    LoopPosition { vault_id, epoch, expected_manager_id }
}
