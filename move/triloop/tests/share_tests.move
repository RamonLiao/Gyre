#[test_only]
module triloop::share_tests;

use sui::coin;
use sui::test_scenario as ts;
use triloop::share::{Self, SHARE};

#[test]
fun mint_then_burn_roundtrips_supply() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    let mut cap = share::new_treasury_for_testing(sc.ctx());
    let c = cap.mint(500, sc.ctx());
    assert!(coin::value(&c) == 500, 0);
    assert!(coin::total_supply(&cap) == 500, 1);
    cap.burn(c);
    assert!(coin::total_supply(&cap) == 0, 2);
    sui::test_utils::destroy(cap);
    sc.end();
}
