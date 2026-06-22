#[test_only]
module triloop::vault_ironbank_tests;

use sui::balance;
use sui::coin;
use sui::test_scenario as ts;
use triloop::vault::{Self, Vault};
use triloop::share::SHARE;

public struct USDC has drop {}
public struct DUSDC has drop {}

#[test_only]
fun new_vault(sc: &mut ts::Scenario): Vault<USDC, DUSDC> {
    let treasury = coin::create_treasury_cap_for_testing<SHARE>(sc.ctx());
    vault::create<USDC, DUSDC>(treasury, 30_000, 8_000, sc.ctx());
    sc.next_tx(@0xA);
    ts::take_shared<Vault<USDC, DUSDC>>(sc)
}

#[test]
fun nav_with_includes_ironbank_value() {
    let mut sc = ts::begin(@0xA);
    let mut v = new_vault(&mut sc);
    // idle 0 + injected iron_bank value 5_000 => NAV 5_000
    assert!(vault::current_nav_with(&v, 5_000, 0) == 5_000, 0);
    assert!(vault::current_nav(&v) == 0, 1); // back-compat: value=0
    ts::return_shared(v);
    sc.end();
}

#[test]
fun deposit_prices_off_ironbank_value_no_dilution() {
    let mut sc = ts::begin(@0xA);
    let mut v = new_vault(&mut sc);
    // seed: first deposit 10_000 idle, value 0 -> total_shares 10_000 (incl dead)
    let s1 = vault::deposit(&mut v, coin::mint_for_testing<USDC>(10_000, sc.ctx()), 0, 0, sc.ctx());
    // now iron_bank holds 10_000 of value (idle moved to pool conceptually);
    // a 10_000 deposit at NAV=10_000(value)+0(idle) must mint ~ (10_000*10_000)/10_000 shares.
    let s2 = vault::deposit(&mut v, coin::mint_for_testing<USDC>(10_000, sc.ctx()), 10_000, 0, sc.ctx());
    // second depositor must NOT get more shares than the seeder's economic stake (no dilution).
    assert!(coin::value(&s2) <= coin::value(&s1), 0);
    coin::burn_for_testing(s1);
    coin::burn_for_testing(s2);
    ts::return_shared(v);
    sc.end();
}

#[test]
fun idle_move_conserves_balance() {
    let mut sc = ts::begin(@0xA);
    let mut v = new_vault(&mut sc);
    let s = vault::deposit(&mut v, coin::mint_for_testing<USDC>(10_000, sc.ctx()), 0, 0, sc.ctx());
    coin::burn_for_testing(s);
    assert!(vault::idle_value(&v) == 10_000, 0);
    let out = vault::take_idle(&mut v, 4_000);
    assert!(sui::balance::value(&out) == 4_000, 1);
    assert!(vault::idle_value(&v) == 6_000, 2);
    vault::return_idle(&mut v, out);
    assert!(vault::idle_value(&v) == 10_000, 3); // conserved
    ts::return_shared(v);
    sc.end();
}

#[test]
#[expected_failure(abort_code = 1)] // EWrongState — assert_rebalanceable rejects non-Idle
fun rebalance_blocked_when_in_loop() {
    let mut sc = ts::begin(@0xA);
    let mut v = new_vault(&mut sc);
    vault::start_loop(&mut v); // Idle -> InLoop (public(package), same package)
    vault::assert_rebalanceable(&v); // must abort
    abort 99
}

#[test]
#[expected_failure(abort_code = 8)] // EKillSwitch — assert_rebalanceable rejects Killed
fun rebalance_blocked_when_killed() {
    let mut sc = ts::begin(@0xA);
    let mut v = new_vault(&mut sc);
    // need an AdminCap to kill; mint via create flow:
    sc.next_tx(@0xA);
    let admin = ts::take_from_address<vault::AdminCap>(&sc, @0xA);
    vault::kill(&admin, &mut v);
    vault::assert_rebalanceable(&v); // must abort
    ts::return_to_address(@0xA, admin);
    abort 99
}

#[test]
#[expected_failure] // balance::split aborts: take_idle more than idle
fun monkey_take_more_than_idle() {
    let mut sc = ts::begin(@0xA);
    let mut v = new_vault(&mut sc);
    let s = vault::deposit(&mut v, coin::mint_for_testing<USDC>(1_000, sc.ctx()), 0, 0, sc.ctx());
    coin::burn_for_testing(s);
    let out = vault::take_idle(&mut v, 5_000); // > idle -> abort
    balance::destroy_for_testing(out);
    ts::return_shared(v);
    sc.end();
}

#[test]
fun monkey_nav_with_u64_max_value_no_overflow() {
    let mut sc = ts::begin(@0xA);
    let v = new_vault(&mut sc);
    // u128 accumulation in nav::live_nav must not overflow at u64 max injected value.
    let n = vault::current_nav_with(&v, 18_446_744_073_709_551_615, 0);
    assert!(n == 18_446_744_073_709_551_615, 0);
    ts::return_shared(v);
    sc.end();
}

#[test]
#[expected_failure(abort_code = 5)] // EZeroShares: withdraw payout 0 path / zero shares guard
fun monkey_withdraw_zero_shares() {
    let mut sc = ts::begin(@0xA);
    let mut v = new_vault(&mut sc);
    let empty = coin::zero<SHARE>(sc.ctx());
    let out = vault::withdraw(&mut v, empty, 0, 0, sc.ctx());
    coin::burn_for_testing(out);
    ts::return_shared(v);
    sc.end();
}
