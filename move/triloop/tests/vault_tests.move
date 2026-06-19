#[test_only]
module triloop::vault_tests;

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
    vault::create<USDC, DUSDC>(cap, sc.ctx());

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
