#[test_only]
module triloop::ltv_tests;

use triloop::ltv;

const BPS: u64 = 10_000;

#[test]
fun floor_zero_width_is_full_notional() {
    // width_factor 0 => floor == notional
    assert!(ltv::worst_case_payoff_floor(1_000_000, 0) == 1_000_000, 0);
}

#[test]
fun floor_full_width_is_zero() {
    // width_factor == BPS (stale/degenerate) => floor 0
    assert!(ltv::worst_case_payoff_floor(1_000_000, BPS) == 0, 0);
}

#[test]
fun floor_half_width_is_half() {
    assert!(ltv::worst_case_payoff_floor(1_000_000, BPS / 2) == 500_000, 0);
}

#[test]
fun floor_clamps_over_bps() {
    // width_factor > BPS clamps to 0, never underflows
    assert!(ltv::worst_case_payoff_floor(1_000_000, BPS + 5_000) == 0, 0);
}
