#[test_only]
module triloop::vault_tests;

use sui::coin;
use sui::transfer;
use sui::test_scenario as ts;
use triloop::share;
use triloop::vault::{Self, Vault, AdminCap, StrategistCap};

// Mock stablecoin types — no external deps; Coin<USDC>/Coin<DUSDC> via mint_for_testing.
public struct USDC has drop {}
public struct DUSDC has drop {}

#[test]
fun create_shares_vault_and_issues_caps() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    let cap = share::new_treasury_for_testing(sc.ctx());
    vault::create<USDC, DUSDC>(cap, 30_000, 8_000, sc.ctx());

    sc.next_tx(admin);
    let v = sc.take_shared<Vault<USDC, DUSDC>>();
    assert!(vault::total_shares(&v) == 0, 0);
    assert!(vault::idle_value(&v) == 0, 1);
    assert!(vault::version(&v) == 1, 2);
    assert!(!vault::is_killed(&v), 3);
    ts::return_shared(v);

    // caps landed with the deployer
    assert!(sc.has_most_recent_for_sender<AdminCap>(), 4);
    assert!(sc.has_most_recent_for_sender<StrategistCap>(), 5);
    sc.end();
}

#[test]
fun first_deposit_locks_dead_shares() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), 30_000, 8_000, sc.ctx());
    sc.next_tx(admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();

    let pay = coin::mint_for_testing<USDC>(10_000, sc.ctx());
    let shares = vault::deposit(&mut v, pay, 0, 0, sc.ctx());
    // LP gets amount - 1000 dead shares; total_shares = amount.
    assert!(coin::value(&shares) == 9_000, 0);
    assert!(vault::total_shares(&v) == 10_000, 1);
    assert!(vault::idle_value(&v) == 10_000, 2);

    coin::burn_for_testing(shares);
    ts::return_shared(v);
    sc.end();
}

#[test]
fun second_deposit_priced_off_nav_round_down() {
    let admin = @0xA; let lp = @0xB;
    let mut sc = ts::begin(admin);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), 30_000, 8_000, sc.ctx());
    sc.next_tx(admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();

    let d1 = vault::deposit(&mut v, coin::mint_for_testing<USDC>(10_000, sc.ctx()), 0, 0, sc.ctx());
    // NAV now = idle 10_000, total_shares 10_000 → 1:1. Deposit 3_333:
    let d2 = vault::deposit(&mut v, coin::mint_for_testing<USDC>(3_333, sc.ctx()), 0, 0, sc.ctx());
    assert!(coin::value(&d2) == 3_333, 0); // 3333 * 10000 / 10000
    assert!(vault::total_shares(&v) == 13_333, 1);

    coin::burn_for_testing(d1); coin::burn_for_testing(d2);
    let _ = lp;
    ts::return_shared(v);
    sc.end();
}

#[test]
fun withdraw_returns_proportional_quote() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), 30_000, 8_000, sc.ctx());
    sc.next_tx(admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();

    let shares = vault::deposit(&mut v, coin::mint_for_testing<USDC>(10_000, sc.ctx()), 0, 0, sc.ctx());
    // burn 9_000 LP shares: payout = 9000 * 10000 / 10000 = 9000.
    let out = vault::withdraw(&mut v, shares, 0, 0, sc.ctx());
    assert!(coin::value(&out) == 9_000, 0);
    assert!(vault::total_shares(&v) == 1_000, 1); // only dead shares remain
    assert!(vault::idle_value(&v) == 1_000, 2);

    coin::burn_for_testing(out);
    ts::return_shared(v);
    sc.end();
}

#[test]
#[expected_failure(abort_code = 5, location = triloop::vault)] // EZeroShares
fun withdraw_zero_shares_aborts() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), 30_000, 8_000, sc.ctx());
    sc.next_tx(admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    let _seed = vault::deposit(&mut v, coin::mint_for_testing<USDC>(10_000, sc.ctx()), 0, 0, sc.ctx());
    let empty = coin::zero<triloop::share::SHARE>(sc.ctx());
    let out = vault::withdraw(&mut v, empty, 0, 0, sc.ctx());
    coin::burn_for_testing(out);
    coin::burn_for_testing(_seed);
    ts::return_shared(v);
    sc.end();
}

#[test]
fun withdraw_allowed_when_killed() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), 30_000, 8_000, sc.ctx());
    sc.next_tx(admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    let shares = vault::deposit(&mut v, coin::mint_for_testing<USDC>(10_000, sc.ctx()), 0, 0, sc.ctx());

    let cap = sc.take_from_sender<vault::AdminCap>();
    vault::kill(&cap, &mut v);
    let out = vault::withdraw(&mut v, shares, 0, 0, sc.ctx()); // must NOT abort
    assert!(coin::value(&out) == 9_000, 0);

    coin::burn_for_testing(out);
    sc.return_to_sender(cap);
    ts::return_shared(v);
    sc.end();
}

#[test]
fun deposit_blocked_when_killed() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), 30_000, 8_000, sc.ctx());
    sc.next_tx(admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    let cap = sc.take_from_sender<vault::AdminCap>();
    vault::kill(&cap, &mut v);
    assert!(vault::is_killed(&v), 0);
    vault::resume(&cap, &mut v);
    assert!(!vault::is_killed(&v), 1);
    sc.return_to_sender(cap);
    ts::return_shared(v);
    sc.end();
}

#[test, expected_failure(abort_code = 8, location = triloop::vault)]
fun deposit_aborts_when_killed() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), 30_000, 8_000, sc.ctx());
    sc.next_tx(admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    let cap = sc.take_from_sender<vault::AdminCap>();
    vault::kill(&cap, &mut v);
    let s = vault::deposit(&mut v, coin::mint_for_testing<USDC>(10_000, sc.ctx()), 0, 0, sc.ctx());
    coin::burn_for_testing(s);
    sc.return_to_sender(cap);
    ts::return_shared(v);
    sc.end();
}

#[test, expected_failure(abort_code = 15, location = triloop::vault)]
fun deposit_aborts_on_version_mismatch() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), 30_000, 8_000, sc.ctx());
    sc.next_tx(admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    vault::set_version_for_testing(&mut v, 999); // simulate post-upgrade stale entry
    let s = vault::deposit(&mut v, coin::mint_for_testing<USDC>(10_000, sc.ctx()), 0, 0, sc.ctx());
    coin::burn_for_testing(s);
    ts::return_shared(v);
    sc.end();
}

#[test]
fun seed_sleeve_credits_reserved_balance() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), 30_000, 8_000, sc.ctx());
    sc.next_tx(admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    let cap = sc.take_from_sender<vault::AdminCap>();
    vault::seed_sleeve(&cap, &mut v, coin::mint_for_testing<DUSDC>(5_000, sc.ctx()));
    assert!(vault::sleeve_value(&v) == 5_000, 0);
    // sleeve is NAV-excluded in 1b: deposit pricing unaffected.
    assert!(vault::current_nav(&v) == 0, 1);
    sc.return_to_sender(cap);
    ts::return_shared(v);
    sc.end();
}

#[test]
#[expected_failure(abort_code = 5, location = triloop::nav)] // EZeroShares
fun first_deposit_below_dead_shares_aborts() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), 30_000, 8_000, sc.ctx());
    sc.next_tx(admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    let bad = coin::mint_for_testing<USDC>(1_000, sc.ctx()); // == DEAD_SHARES, not >
    let s = vault::deposit(&mut v, bad, 0, 0, sc.ctx());
    coin::burn_for_testing(s);
    ts::return_shared(v);
    sc.end();
}

#[test]
fun roundtrip_never_profits_lp() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), 30_000, 8_000, sc.ctx());
    sc.next_tx(admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();

    // First LP seeds; second LP deposits then immediately withdraws.
    let seed = vault::deposit(&mut v, coin::mint_for_testing<USDC>(1_000_000, sc.ctx()), 0, 0, sc.ctx());
    let s2 = vault::deposit(&mut v, coin::mint_for_testing<USDC>(777_777, sc.ctx()), 0, 0, sc.ctx());
    let back = vault::withdraw(&mut v, s2, 0, 0, sc.ctx());
    // Conservative NAV + round-down: round-tripper can never extract more than they put in.
    assert!(coin::value(&back) <= 777_777, 0);

    coin::burn_for_testing(seed); coin::burn_for_testing(back);
    ts::return_shared(v);
    sc.end();
}

#[test, expected_failure(abort_code = 15, location = triloop::vault)] // EWrongVersion
fun assert_version_rejects_stale() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), 30_000, 8_000, sc.ctx());
    sc.next_tx(admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    vault::set_version_for_testing(&mut v, 0); // stale
    vault::assert_version(&v); // must abort EWrongVersion=15
    ts::return_shared(v);
    sc.end();
}

#[random_test]
fun prop_total_shares_tracks_supply(a: u64, b: u64) {
    // Bound inputs: avoid u128 overflow in share math, ensure > DEAD_SHARES.
    let d1 = 1_001 + (a % 1_000_000_000);
    let d2 = 1 + (b % 1_000_000_000);
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), 30_000, 8_000, sc.ctx());
    sc.next_tx(admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();

    let c1 = vault::deposit(&mut v, coin::mint_for_testing<USDC>(d1, sc.ctx()), 0, 0, sc.ctx());
    let c2 = vault::deposit(&mut v, coin::mint_for_testing<USDC>(d2, sc.ctx()), 0, 0, sc.ctx());
    // total_shares == LP coins held + dead shares == coin supply.
    let supply = coin::value(&c1) + coin::value(&c2) + 1_000;
    assert!(vault::total_shares(&v) == supply, 0);

    coin::burn_for_testing(c1); coin::burn_for_testing(c2);
    ts::return_shared(v);
    sc.end();
}

#[test]
fun start_loop_flips_idle_to_in_loop() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), 30_000, 8_000, sc.ctx());
    sc.next_tx(admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    assert!(!vault::is_in_loop(&v), 0);
    assert!(vault::epoch(&v) == 0, 1);
    vault::start_loop(&mut v);
    assert!(vault::is_in_loop(&v), 2);
    vault::end_loop(&mut v);
    assert!(!vault::is_in_loop(&v), 3);
    ts::return_shared(v);
    sc.end();
}

#[test, expected_failure(abort_code = 1, location = triloop::vault)] // EWrongState: double-open
fun start_loop_aborts_when_already_in_loop() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), 30_000, 8_000, sc.ctx());
    sc.next_tx(admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    vault::start_loop(&mut v);
    vault::start_loop(&mut v); // state == InLoop → EWrongState
    ts::return_shared(v);
    sc.end();
}

#[test, expected_failure(abort_code = 8, location = triloop::vault)] // EKillSwitch
fun start_loop_aborts_when_killed() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), 30_000, 8_000, sc.ctx());
    sc.next_tx(admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    let cap = sc.take_from_sender<vault::AdminCap>();
    vault::kill(&cap, &mut v);
    vault::start_loop(&mut v); // killed → EKillSwitch
    sc.return_to_sender(cap);
    ts::return_shared(v);
    sc.end();
}

#[test, expected_failure(abort_code = 1, location = triloop::vault)] // EWrongState: end without open
fun end_loop_aborts_when_idle() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), 30_000, 8_000, sc.ctx());
    sc.next_tx(admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    vault::end_loop(&mut v); // state == Idle → EWrongState
    ts::return_shared(v);
    sc.end();
}

#[test]
fun nav_includes_predict_value() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), 30_000, 8_000, sc.ctx());
    sc.next_tx(admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    let d = vault::deposit(&mut v, coin::mint_for_testing<USDC>(1_000_000, sc.ctx()), 0, 0, sc.ctx());
    // idle 1_000_000 + ironbank 0 + predict 250_000 = 1_250_000
    assert!(vault::current_nav_with(&v, 0, 250_000) == 1_250_000, 0);
    coin::burn_for_testing(d);
    ts::return_shared(v);
    sc.end();
}

#[test]
fun deposit_direction_no_drain_no_dilution() {
    // Rule-9 keystone: with predict_value marked, an existing LP's share value never drops
    // on a new deposit (no dilution), and deposit-then-withdraw never extracts more than
    // deposited (no drain). Must FAIL if predict_value is fed unbounded into pricing.
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), 30_000, 8_000, sc.ctx());
    sc.next_tx(admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    let pv = 4_000_000u64;
    let lp0 = vault::deposit(&mut v, coin::mint_for_testing<USDC>(10_000_000, sc.ctx()), 0, pv, sc.ctx());
    let nav_before = vault::current_nav_with(&v, 0, pv);
    let shares_before = vault::total_shares(&v);
    let lp1 = vault::deposit(&mut v, coin::mint_for_testing<USDC>(5_000_000, sc.ctx()), 0, pv, sc.ctx());
    let nav_after = vault::current_nav_with(&v, 0, pv);
    let shares_after = vault::total_shares(&v);
    // share price non-decreasing: nav_after/shares_after >= nav_before/shares_before
    assert!(nav_after * (shares_before as u128) >= nav_before * (shares_after as u128), 1);
    let back = vault::withdraw(&mut v, lp1, 0, pv, sc.ctx());
    assert!(coin::value(&back) <= 5_000_000, 2); // no drain
    coin::burn_for_testing(back);
    coin::burn_for_testing(lp0);
    ts::return_shared(v);
    sc.end();
}

#[test]
fun create_sets_risk_limits() {
    let mut sc = ts::begin(@0xA);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), 30_000, 8_000, sc.ctx());
    sc.next_tx(@0xA);
    let v = sc.take_shared<Vault<USDC, DUSDC>>();
    assert!(vault::max_leverage_bps(&v) == 30_000, 0);
    assert!(vault::ltv_limit_bps(&v) == 8_000, 1);
    ts::return_shared(v);
    sc.end();
}

#[test]
fun set_risk_limits_updates() {
    let mut sc = ts::begin(@0xA);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), 30_000, 8_000, sc.ctx());
    sc.next_tx(@0xA);
    let cap = sc.take_from_sender<AdminCap>();
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    vault::set_risk_limits(&cap, &mut v, 20_000, 5_000);
    assert!(vault::max_leverage_bps(&v) == 20_000, 0);
    assert!(vault::ltv_limit_bps(&v) == 5_000, 1);
    ts::return_shared(v);
    sc.return_to_sender(cap);
    sc.end();
}

#[test, expected_failure(abort_code = 24, location = triloop::vault)] // EInvalidLimit
fun set_risk_limits_rejects_bad_ltv() {
    let mut sc = ts::begin(@0xA);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), 30_000, 8_000, sc.ctx());
    sc.next_tx(@0xA);
    let cap = sc.take_from_sender<AdminCap>();
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    vault::set_risk_limits(&cap, &mut v, 30_000, 10_001); // ltv > 10_000
    abort 0
}

#[test]
fun risk_limit_boundary_accept() {
    // Validates extreme-but-valid corners: min leverage with ltv=0, and max leverage with ltv=10_000.
    let mut sc = ts::begin(@0xA);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), 10_000, 0, sc.ctx());
    sc.next_tx(@0xA);
    let cap = sc.take_from_sender<AdminCap>();
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    assert!(vault::max_leverage_bps(&v) == 10_000, 0);
    assert!(vault::ltv_limit_bps(&v) == 0, 1);
    vault::set_risk_limits(&cap, &mut v, 100_000, 10_000);
    assert!(vault::max_leverage_bps(&v) == 100_000, 2);
    assert!(vault::ltv_limit_bps(&v) == 10_000, 3);
    ts::return_shared(v);
    sc.return_to_sender(cap);
    sc.end();
}

#[test]
fun current_nav_sums_all_installed_legs() {
    let mut sc = ts::begin(@0xA);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), 30_000, 8_000, sc.ctx());
    sc.next_tx(@0xA);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    // seed idle via a deposit priced at idle-only NAV (both legs 0)
    let pay = coin::mint_for_testing<USDC>(1_000_000, sc.ctx());
    let sh = vault::deposit(&mut v, pay, 0, 0, sc.ctx());
    // both legs nonzero: NAV must be idle + ib + pv (no leg zeroed)
    let nav_both = vault::current_nav_with(&v, 400_000, 250_000);
    assert!(nav_both == (1_000_000u128 + 400_000 + 250_000), 0);
    // single leg: other contributes exactly 0
    assert!(vault::current_nav_with(&v, 400_000, 0) == (1_000_000u128 + 400_000), 1);
    assert!(vault::current_nav_with(&v, 0, 250_000) == (1_000_000u128 + 250_000), 2);
    transfer::public_transfer(sh, @0xA);
    ts::return_shared(v);
    sc.end();
}
