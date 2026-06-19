module triloop::ltv;

use triloop::errors;

const BPS_SCALE: u64 = 10_000;
const LTV_MAX_SENTINEL: u64 = 18_446_744_073_709_551_615; // u64::MAX

public fun ltv_max_sentinel(): u64 { LTV_MAX_SENTINEL }

/// (collateral + borrowed)/collateral in bps, rounded up. collateral 0 => sentinel.
public fun leverage_bps(collateral: u64, borrowed: u64): u64 {
    if (collateral == 0) return LTV_MAX_SENTINEL;
    let num = ((collateral as u128) + (borrowed as u128)) * (BPS_SCALE as u128);
    div_round_up(num, collateral as u128)
}

/// borrowed / (collateral + payoff_floor) in bps, rounded up. effective 0 => sentinel.
public fun ltv_bps(borrowed: u64, collateral: u64, payoff_floor: u64): u64 {
    let eff = (collateral as u128) + (payoff_floor as u128);
    if (eff == 0) return LTV_MAX_SENTINEL;
    div_round_up((borrowed as u128) * (BPS_SCALE as u128), eff)
}

public fun assert_within_bounds(
    collateral: u64,
    borrowed: u64,
    payoff_floor: u64,
    max_leverage_bps: u64,
    ltv_limit_bps: u64,
) {
    assert!(leverage_bps(collateral, borrowed) <= max_leverage_bps, errors::leverage_exceeded());
    assert!(ltv_bps(borrowed, collateral, payoff_floor) <= ltv_limit_bps, errors::ltv_exceeded());
}

fun div_round_up(num: u128, den: u128): u64 {
    (((num + den - 1) / den)) as u64
}

/// Conservative lower bound on a Predict range's redemption value.
/// `width_factor_bps` (range_width / 2σ, computed off-chain) clamped to [0, BPS_SCALE].
/// Stale oracle => caller passes BPS_SCALE => floor 0.
public fun worst_case_payoff_floor(notional: u64, width_factor_bps: u64): u64 {
    let w = if (width_factor_bps > BPS_SCALE) { BPS_SCALE } else { width_factor_bps };
    let keep = BPS_SCALE - w; // in [0, BPS_SCALE]
    (((notional as u128) * (keep as u128)) / (BPS_SCALE as u128)) as u64
}
