module triloop::ltv;

const BPS_SCALE: u64 = 10_000;

/// Conservative lower bound on a Predict range's redemption value.
/// `width_factor_bps` (range_width / 2σ, computed off-chain) clamped to [0, BPS_SCALE].
/// Stale oracle => caller passes BPS_SCALE => floor 0.
public fun worst_case_payoff_floor(notional: u64, width_factor_bps: u64): u64 {
    let w = if (width_factor_bps > BPS_SCALE) { BPS_SCALE } else { width_factor_bps };
    let keep = BPS_SCALE - w; // in [0, BPS_SCALE]
    (((notional as u128) * (keep as u128)) / (BPS_SCALE as u128)) as u64
}
