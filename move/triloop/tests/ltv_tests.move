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

#[test]
fun leverage_3x() {
    // collateral 100, borrowed 200 => total 300 => 3.0000x => 30000 bps
    assert!(ltv::leverage_bps(100, 200) == 30_000, 0);
}

#[test]
fun ltv_basic_rounds_up() {
    // borrowed 80, collateral 0, floor 100 => 80/100 = 8000 bps
    assert!(ltv::ltv_bps(80, 0, 100) == 8_000, 0);
}

#[test]
fun ltv_zero_effective_collateral_is_max() {
    // no collateral, no floor => saturate to u64 max sentinel (never passes a bound)
    assert!(ltv::ltv_bps(1, 0, 0) == ltv::ltv_max_sentinel(), 0);
}

#[test]
fun assert_within_bounds_passes_when_ok() {
    ltv::assert_within_bounds(100, 200, 300, 50_000, 9_000); // ltv 200/400=5000<=9000, lev 30000<=50000
}

#[test]
#[expected_failure(abort_code = 3)] // ELtvExceeded; numeric literal — abort originates in triloop::ltv, not triloop::errors
fun assert_within_bounds_aborts_on_ltv() {
    // borrowed 200, collateral 100, floor 0 => ltv 200/100 = 20000 > 9000
    ltv::assert_within_bounds(100, 200, 0, 50_000, 9_000);
}

#[random_test]
fun prop_floor_le_notional(notional: u64, width: u64) {
    let f = ltv::worst_case_payoff_floor(notional, width);
    assert!(f <= notional, 0);
}
