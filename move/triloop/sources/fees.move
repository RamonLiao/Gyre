module triloop::fees;

use triloop::errors;

const BPS_SCALE: u64 = 10_000;
const MS_PER_YEAR: u64 = 31_536_000_000;
const MAX_PERF_FEE_BOUND: u64 = 2_000; // 20%
const MAX_MGMT_FEE_BOUND: u64 = 300;   // 3%/yr

/// Pro-rated management fee on `principal` for `elapsed_ms`.
public fun mgmt_fee(principal: u64, mgmt_fee_bps_per_year: u64, elapsed_ms: u64): u64 {
    let num = (principal as u128) * (mgmt_fee_bps_per_year as u128) * (elapsed_ms as u128);
    let den = (BPS_SCALE as u128) * (MS_PER_YEAR as u128);
    (num / den) as u64
}

/// Split a mgmt fee into (keeper_reserve, treasury) by keeper_share_bps.
public fun split_mgmt(fee: u64, keeper_share_bps: u64): (u64, u64) {
    let k = (((fee as u128) * (keeper_share_bps as u128)) / (BPS_SCALE as u128)) as u64;
    (k, fee - k)
}

/// Performance fee on a non-negative surplus.
public fun perf_fee(surplus: u64, perf_fee_bps: u64): u64 {
    (((surplus as u128) * (perf_fee_bps as u128)) / (BPS_SCALE as u128)) as u64
}

/// Hard in-code bounds the timelock can never exceed.
public fun assert_fee_bounds(perf_fee_bps: u64, mgmt_fee_bps_per_year: u64) {
    assert!(perf_fee_bps <= MAX_PERF_FEE_BOUND, errors::fee_bound_exceeded());
    assert!(mgmt_fee_bps_per_year <= MAX_MGMT_FEE_BOUND, errors::fee_bound_exceeded());
}
