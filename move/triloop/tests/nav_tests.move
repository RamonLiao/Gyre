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

#[test]
fun mark_bound_allows_up_to_cap() {
    // 1.05x of 1_000_000 = 1_050_000 is the ceiling
    assert!(nav::mark_within_bound(1_000_000, 1_000_000), 0);   // 1.0x ok
    assert!(nav::mark_within_bound(1_050_000, 1_000_000), 1);   // exactly 1.05x ok
    assert!(!nav::mark_within_bound(1_050_001, 1_000_000), 2);  // above cap rejected
    assert!(nav::mark_within_bound(0, 0), 3);                   // nothing held, 0 ok
    assert!(!nav::mark_within_bound(1, 0), 4);                  // nothing held, >0 rejected
}

#[test]
fun mark_freshness_boundary() {
    assert!(nav::mark_fresh(1_000, 1_000), 0);                       // same ts
    assert!(nav::mark_fresh(1_000, 1_000 + nav::max_mark_age_ms()), 1); // exactly max age
    assert!(!nav::mark_fresh(1_000, 1_001 + nav::max_mark_age_ms()), 2); // over max age
    assert!(!nav::mark_fresh(2_000, 1_000), 3);                      // now < ts (skew)
}
