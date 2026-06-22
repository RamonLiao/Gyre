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
const MAX_LEVERAGE_CEIL: u64 = 100_000;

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
    max_leverage_bps: u64,
    ltv_limit_bps: u64,
}

public fun create<Quote, Sleeve>(
    treasury: TreasuryCap<SHARE>,
    max_leverage_bps: u64,
    ltv_limit_bps: u64,
    ctx: &mut TxContext,
) {
    assert!(ltv_limit_bps <= 10_000 && max_leverage_bps >= 10_000
        && max_leverage_bps <= MAX_LEVERAGE_CEIL, errors::invalid_limit());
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
        max_leverage_bps,
        ltv_limit_bps,
    };
    transfer::share_object(vault);
    transfer::public_transfer(AdminCap { id: object::new(ctx) }, ctx.sender());
    transfer::public_transfer(StrategistCap { id: object::new(ctx) }, ctx.sender());
}

/// Conservative live NAV with an externally-read iron_bank value injected.
/// `public(package)`: only triloop::ironbank (after reading the real &MarginPool)
/// supplies a non-zero value; keeps vault dependency-free.
public(package) fun current_nav_with<Quote, Sleeve>(
    vault: &Vault<Quote, Sleeve>,
    ironbank_value: u64,
    predict_value: u64,
): u128 {
    nav::live_nav(balance::value(&vault.idle), ironbank_value, /* payoff_floor */ 0, predict_value, /* margin_debt */ 0)
}

/// Idle-only NAV (iron_bank value 0, predict value 0). Used pre-install and by pure queries.
public fun current_nav<Quote, Sleeve>(vault: &Vault<Quote, Sleeve>): u128 {
    current_nav_with(vault, 0, 0)
}

public fun total_shares<Q, S>(v: &Vault<Q, S>): u64 { v.total_shares }
public fun idle_value<Q, S>(v: &Vault<Q, S>): u64 { balance::value(&v.idle) }
public fun sleeve_value<Q, S>(v: &Vault<Q, S>): u64 { balance::value(&v.sleeve) }
public fun version<Q, S>(v: &Vault<Q, S>): u64 { v.version }
public fun is_killed<Q, S>(v: &Vault<Q, S>): bool { v.state == VaultState::Killed }
public fun epoch<Q, S>(v: &Vault<Q, S>): u64 { v.epoch }
public fun is_in_loop<Q, S>(v: &Vault<Q, S>): bool { v.state == VaultState::InLoop }
public fun max_leverage_bps<Q, S>(v: &Vault<Q, S>): u64 { v.max_leverage_bps }
public fun ltv_limit_bps<Q, S>(v: &Vault<Q, S>): u64 { v.ltv_limit_bps }

/// Open the loop: assert entry preconditions, flip Idle -> InLoop.
/// `public(package)`: only triloop::positions drives loop state; keeps `state` private.
public(package) fun start_loop<Q, S>(v: &mut Vault<Q, S>) {
    assert!(v.version == VERSION, errors::wrong_version());
    assert!(!is_killed(v), errors::kill_switch());
    assert!(v.state == VaultState::Idle, errors::wrong_state());
    v.state = VaultState::InLoop;
}

/// Close the loop: assert InLoop, flip back to Idle.
public(package) fun end_loop<Q, S>(v: &mut Vault<Q, S>) {
    assert!(v.state == VaultState::InLoop, errors::wrong_state());
    v.state = VaultState::Idle;
}

/// Advance the epoch. `public(package)`: ONLY positions::finalize_loop calls
/// this, strictly after the loop's risk gate consumed the potato. No other
/// caller may bump (an out-of-band bump between open and finalize would brick
/// an in-flight LoopPosition). (F4)
public(package) fun bump_epoch<Q, S>(v: &mut Vault<Q, S>) {
    v.epoch = v.epoch + 1;
}

/// Move `amount` out of idle for a rebalance into a protocol leg. `public(package)`:
/// only triloop::ironbank (via the adapter) moves idle funds. Aborts if amount > idle
/// (balance::split). Does NOT change state — the caller asserts rebalanceable first.
public(package) fun take_idle<Quote, Sleeve>(
    vault: &mut Vault<Quote, Sleeve>,
    amount: u64,
): Balance<Quote> {
    balance::split(&mut vault.idle, amount)
}

/// Return funds withdrawn from a protocol leg back to idle.
public(package) fun return_idle<Quote, Sleeve>(
    vault: &mut Vault<Quote, Sleeve>,
    funds: Balance<Quote>,
) {
    balance::join(&mut vault.idle, funds);
}

/// Version gate for any state-mutating path that doesn't already check the version.
public(package) fun assert_version<Quote, Sleeve>(vault: &Vault<Quote, Sleeve>) {
    assert!(vault.version == VERSION, errors::wrong_version());
}

/// Precondition for an iron_bank rebalance: same checks as start_loop but no state flip.
public(package) fun assert_rebalanceable<Quote, Sleeve>(vault: &Vault<Quote, Sleeve>) {
    assert!(vault.version == VERSION, errors::wrong_version());
    assert!(!is_killed(vault), errors::kill_switch());
    assert!(vault.state == VaultState::Idle, errors::wrong_state());
}

/// Dynamic-field anchor for adapter-managed external caps. `public(package)`:
/// only triloop::ironbank_adapter attaches/reads the SupplierCap df, keeping that
/// external type out of vault.move.
public(package) fun uid<Quote, Sleeve>(vault: &Vault<Quote, Sleeve>): &UID { &vault.id }
public(package) fun uid_mut<Quote, Sleeve>(vault: &mut Vault<Quote, Sleeve>): &mut UID { &mut vault.id }

/// Permissionless LP deposit. Prices off pre-deposit conservative NAV; first
/// deposit locks DEAD_SHARES (anti-inflation bootstrap). Returns LP shares.
public(package) fun deposit<Quote, Sleeve>(
    vault: &mut Vault<Quote, Sleeve>,
    payment: Coin<Quote>,
    ironbank_value: u64,
    predict_value: u64,
    ctx: &mut TxContext,
): Coin<SHARE> {
    assert!(vault.version == VERSION, errors::wrong_version());
    assert!(!is_killed(vault), errors::kill_switch());

    let amount = coin::value(&payment);
    let pre_nav = current_nav_with(vault, ironbank_value, predict_value);

    let lp_shares = if (vault.total_shares == 0) {
        let s = nav::shares_for_deposit(amount, 0, pre_nav); // amount - DEAD_SHARES
        let dead = coin::mint(&mut vault.share_treasury, nav::dead_shares(), ctx);
        transfer::public_transfer(dead, @0x0); // permanently locked
        vault.total_shares = amount;            // s + DEAD_SHARES
        s
    } else {
        let s = nav::shares_for_deposit(amount, vault.total_shares, pre_nav);
        vault.total_shares = vault.total_shares + s;
        s
    };

    balance::join(&mut vault.idle, coin::into_balance(payment));
    vault.nav_checkpoint = current_nav_with(vault, ironbank_value, predict_value);
    coin::mint(&mut vault.share_treasury, lp_shares, ctx)
}

/// Permissionless LP withdraw. Round-down payout from conservative NAV; never
/// paused (allowed even when Killed) so LPs can always exit.
public(package) fun withdraw<Quote, Sleeve>(
    vault: &mut Vault<Quote, Sleeve>,
    shares: Coin<SHARE>,
    ironbank_value: u64,
    predict_value: u64,
    ctx: &mut TxContext,
): Coin<Quote> {
    assert!(vault.version == VERSION, errors::wrong_version());
    let s = coin::value(&shares);
    assert!(s > 0, errors::zero_shares());

    let pre_nav = current_nav_with(vault, ironbank_value, predict_value);
    let payout = nav::assets_for_withdraw(s, vault.total_shares, pre_nav);
    vault.total_shares = vault.total_shares - s;
    coin::burn(&mut vault.share_treasury, shares);

    let out = balance::split(&mut vault.idle, payout);
    vault.nav_checkpoint = current_nav_with(vault, ironbank_value, predict_value);
    coin::from_balance(out, ctx)
}

/// Move `amount` out of sleeve for a rebalance into the Predict leg. `public(package)`:
/// only triloop::predict (adapter) moves sleeve funds.
public(package) fun take_sleeve<Quote, Sleeve>(
    vault: &mut Vault<Quote, Sleeve>,
    amount: u64,
): Balance<Sleeve> {
    balance::split(&mut vault.sleeve, amount)
}

/// Return funds from the Predict leg back to sleeve.
public(package) fun return_sleeve<Quote, Sleeve>(
    vault: &mut Vault<Quote, Sleeve>,
    funds: Balance<Sleeve>,
) {
    balance::join(&mut vault.sleeve, funds);
}

public fun set_risk_limits<Q, S>(
    _: &AdminCap, vault: &mut Vault<Q, S>, max_leverage_bps: u64, ltv_limit_bps: u64,
) {
    assert!(ltv_limit_bps <= 10_000 && max_leverage_bps >= 10_000
        && max_leverage_bps <= MAX_LEVERAGE_CEIL, errors::invalid_limit());
    vault.max_leverage_bps = max_leverage_bps;
    vault.ltv_limit_bps = ltv_limit_bps;
}

public fun kill<Q, S>(_: &AdminCap, vault: &mut Vault<Q, S>) {
    vault.state = VaultState::Killed;
}

public fun resume<Q, S>(_: &AdminCap, vault: &mut Vault<Q, S>) {
    vault.state = VaultState::Idle;
}

/// Bump a stale vault to the current module version after an upgrade.
public fun migrate<Q, S>(_: &AdminCap, vault: &mut Vault<Q, S>) {
    assert!(vault.version < VERSION, errors::wrong_version());
    vault.version = VERSION;
}

/// Admin seeds the Predict sleeve (layout-reserved; Plan 2 deploys it to Predict).
public fun seed_sleeve<Q, S>(_: &AdminCap, vault: &mut Vault<Q, S>, c: Coin<S>) {
    balance::join(&mut vault.sleeve, coin::into_balance(c));
}

#[test_only]
public fun set_version_for_testing<Q, S>(v: &mut Vault<Q, S>, ver: u64) { v.version = ver; }

#[test_only]
public fun bump_epoch_for_testing<Q, S>(v: &mut Vault<Q, S>) { v.epoch = v.epoch + 1; }
