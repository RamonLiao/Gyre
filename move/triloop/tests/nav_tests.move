#[test_only]
module triloop::nav_tests;

use triloop::nav;

#[test]
fun nav_sums_sleeves_minus_debt() {
    // idle 100, ib 50, floor 30, predict_dusdc 20, debt 40 => 160
    assert!(nav::live_nav(100, 50, 30, 20, 40) == 160, 0);
}

#[test]
fun nav_saturates_at_zero() {
    assert!(nav::live_nav(10, 0, 0, 0, 999) == 0, 0);
}

#[test]
fun first_deposit_locks_dead_shares() {
    // total_shares 0 => shares = amount - DEAD_SHARES, dead shares retained
    let s = nav::shares_for_deposit(1_000_000, 0, 0);
    assert!(s == 1_000_000 - nav::dead_shares(), 0);
}

#[test]
fun deposit_rounds_down() {
    // amount 100, total_shares 300, nav 301 => floor(100*300/301)=99
    assert!(nav::shares_for_deposit(100, 300, 301) == 99, 0);
}

#[test]
fun withdraw_rounds_down() {
    // shares 100, total_shares 300, nav 299 => floor(100*299/300)=99
    assert!(nav::assets_for_withdraw(100, 300, 299) == 99, 0);
}

#[test]
#[expected_failure(abort_code = 5)] // EZeroShares; numeric literal — abort originates in triloop::nav
fun zero_share_deposit_aborts() {
    nav::shares_for_deposit(0, 300, 300); // 0 shares minted => abort
}

#[random_test]
fun prop_no_drain_single_lp(amount: u64) {
    // bound inputs to realistic range to avoid u128 overflow in test
    let amt = (amount % 1_000_000_000) + nav::dead_shares() + 1;
    let nav_val = amt as u128; // nav == deposit for a single LP, idle only
    let shares = nav::shares_for_deposit(amt, 0, 0);
    let total = shares + nav::dead_shares();
    let out = nav::assets_for_withdraw(shares, total, nav_val);
    assert!(out <= amt, 0); // never get back more than put in
}
