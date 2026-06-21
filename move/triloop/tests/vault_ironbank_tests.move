#[test_only]
module triloop::vault_ironbank_tests;

use sui::coin;
use sui::test_scenario as ts;
use triloop::vault::{Self, Vault};
use triloop::share::SHARE;

public struct USDC has drop {}
public struct DUSDC has drop {}

#[test_only]
fun new_vault(sc: &mut ts::Scenario): Vault<USDC, DUSDC> {
    let treasury = coin::create_treasury_cap_for_testing<SHARE>(sc.ctx());
    vault::create<USDC, DUSDC>(treasury, sc.ctx());
    sc.next_tx(@0xA);
    ts::take_shared<Vault<USDC, DUSDC>>(sc)
}

#[test]
fun nav_with_includes_ironbank_value() {
    let mut sc = ts::begin(@0xA);
    let mut v = new_vault(&mut sc);
    // idle 0 + injected iron_bank value 5_000 => NAV 5_000
    assert!(vault::current_nav_with(&v, 5_000) == 5_000, 0);
    assert!(vault::current_nav(&v) == 0, 1); // back-compat: value=0
    ts::return_shared(v);
    sc.end();
}

#[test]
fun deposit_prices_off_ironbank_value_no_dilution() {
    let mut sc = ts::begin(@0xA);
    let mut v = new_vault(&mut sc);
    // seed: first deposit 10_000 idle, value 0 -> total_shares 10_000 (incl dead)
    let s1 = vault::deposit(&mut v, coin::mint_for_testing<USDC>(10_000, sc.ctx()), 0, sc.ctx());
    // now iron_bank holds 10_000 of value (idle moved to pool conceptually);
    // a 10_000 deposit at NAV=10_000(value)+0(idle) must mint ~ (10_000*10_000)/10_000 shares.
    let s2 = vault::deposit(&mut v, coin::mint_for_testing<USDC>(10_000, sc.ctx()), 10_000, sc.ctx());
    // second depositor must NOT get more shares than the seeder's economic stake (no dilution).
    assert!(coin::value(&s2) <= coin::value(&s1), 0);
    coin::burn_for_testing(s1);
    coin::burn_for_testing(s2);
    ts::return_shared(v);
    sc.end();
}
