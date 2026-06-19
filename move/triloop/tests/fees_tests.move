#[test_only]
module triloop::fees_tests;

use triloop::fees;

const MS_PER_YEAR: u64 = 31_536_000_000;

#[test]
fun mgmt_fee_one_percent_full_year() {
    // 1_000_000 principal, 100 bps/yr, 1 year => 10_000
    assert!(fees::mgmt_fee(1_000_000, 100, MS_PER_YEAR) == 10_000, 0);
}

#[test]
fun mgmt_fee_zero_elapsed() {
    assert!(fees::mgmt_fee(1_000_000, 100, 0) == 0, 0);
}

#[test]
fun mgmt_split_keeper_half() {
    // fee 10_000, keeper_share 5000 bps => 5000 keeper, 5000 treasury
    let (k, t) = fees::split_mgmt(10_000, 5_000);
    assert!(k == 5_000 && t == 5_000, 0);
}

#[test]
fun perf_fee_fifteen_percent() {
    assert!(fees::perf_fee(100_000, 1_500) == 15_000, 0);
}

#[test]
#[expected_failure(abort_code = 12)] // EFeeBoundExceeded; numeric literal — abort originates in triloop::fees
fun perf_bound_rejected() {
    fees::assert_fee_bounds(2_500, 100); // perf 2500 > MAX_PERF_FEE_BOUND 2000
}
