/// TriLoop Vault shared object (Plan 1b core: deposit/withdraw, dead-share
/// bootstrap, kill switch, version gate). Generic over the Quote (deposit/NAV)
/// and Sleeve (Predict DUSDC, layout-reserved) stablecoins so it stays
/// dependency-free. Protocol caps + position-derived NAV land in Plan 2.
module triloop::vault;

use sui::balance::{Self, Balance};
use sui::coin::{Self, Coin, TreasuryCap};
use triloop::errors;
use triloop::nav;
use triloop::share::SHARE;

const VERSION: u64 = 1;

public enum VaultState has copy, drop, store { Idle, InLoop, Settling, Killed }

public struct AdminCap has key, store { id: UID }
public struct StrategistCap has key, store { id: UID }

public struct Vault<phantom Quote, phantom Sleeve> has key {
    id: UID,
    version: u64,
    idle: Balance<Quote>,            // deposit/withdraw float (+ iron_bank buffer, Plan 2)
    sleeve: Balance<Sleeve>,         // Predict sleeve — layout-reserved, NAV-excluded in 1b
    keeper_reserve: Balance<Quote>,  // mgmt-fee-funded — layout-reserved, excluded from NAV
    insurance_fund: Balance<Quote>,  // perf-fee-funded — layout-reserved, excluded from NAV
    share_treasury: TreasuryCap<SHARE>,
    total_shares: u64,
    nav_checkpoint: u128,
    epoch: u64,
    last_fee_ts_ms: u64,
    state: VaultState,
}

public fun create<Quote, Sleeve>(treasury: TreasuryCap<SHARE>, ctx: &mut TxContext) {
    let vault = Vault<Quote, Sleeve> {
        id: object::new(ctx),
        version: VERSION,
        idle: balance::zero(),
        sleeve: balance::zero(),
        keeper_reserve: balance::zero(),
        insurance_fund: balance::zero(),
        share_treasury: treasury,
        total_shares: 0,
        nav_checkpoint: 0,
        epoch: 0,
        last_fee_ts_ms: 0,
        state: VaultState::Idle,
    };
    transfer::share_object(vault);
    transfer::public_transfer(AdminCap { id: object::new(ctx) }, ctx.sender());
    transfer::public_transfer(StrategistCap { id: object::new(ctx) }, ctx.sender());
}

/// Conservative live NAV. 1b: idle Quote only — protocol legs (iron_bank value,
/// payoff_floor, sleeve, margin debt) are 0 until Plan 2 wires them.
public fun current_nav<Quote, Sleeve>(vault: &Vault<Quote, Sleeve>): u128 {
    nav::live_nav(balance::value(&vault.idle), 0, 0, 0, 0)
}

public fun total_shares<Q, S>(v: &Vault<Q, S>): u64 { v.total_shares }
public fun idle_value<Q, S>(v: &Vault<Q, S>): u64 { balance::value(&v.idle) }
public fun sleeve_value<Q, S>(v: &Vault<Q, S>): u64 { balance::value(&v.sleeve) }
public fun version<Q, S>(v: &Vault<Q, S>): u64 { v.version }
public fun is_killed<Q, S>(v: &Vault<Q, S>): bool { v.state == VaultState::Killed }

#[test_only]
public fun set_version_for_testing<Q, S>(v: &mut Vault<Q, S>, ver: u64) { v.version = ver; }
