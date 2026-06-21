module triloop::nav;

use triloop::errors;

const DEAD_SHARES: u64 = 1_000;
const MARK_CAP_BPS: u64 = 10_500;        // 1.05x of held PLP face
const MAX_MARK_AGE_MS: u64 = 3_600_000;  // 1h

public fun dead_shares(): u64 { DEAD_SHARES }
public fun mark_cap_bps(): u64 { MARK_CAP_BPS }
public fun max_mark_age_ms(): u64 { MAX_MARK_AGE_MS }

/// Conservative live NAV (raw 6-decimal USD). Saturates at 0 if debt exceeds assets.
public fun live_nav(
    idle_dbusdc: u64,
    ironbank_value: u64,
    payoff_floor: u64,
    predict_dusdc: u64,
    margin_debt: u64,
): u128 {
    let assets = (idle_dbusdc as u128) + (ironbank_value as u128)
        + (payoff_floor as u128) + (predict_dusdc as u128);
    let debt = margin_debt as u128;
    if (debt >= assets) { 0 } else { assets - debt }
}

/// Shares to mint for a deposit. First deposit (total_shares 0) locks DEAD_SHARES.
/// Subsequent deposits priced off conservative NAV, rounded down. Aborts EZeroShares on 0.
public fun shares_for_deposit(amount: u64, total_shares: u64, live_nav: u128): u64 {
    let shares = if (total_shares == 0) {
        assert!(amount > DEAD_SHARES, errors::zero_shares());
        amount - DEAD_SHARES
    } else {
        assert!(live_nav > 0, errors::zero_shares());
        (((amount as u128) * (total_shares as u128)) / live_nav) as u64
    };
    assert!(shares > 0, errors::zero_shares());
    shares
}

/// Assets returned for burning `shares`, rounded down.
public fun assets_for_withdraw(shares: u64, total_shares: u64, live_nav: u128): u64 {
    assert!(total_shares > 0, errors::zero_shares());
    (((shares as u128) * live_nav) / (total_shares as u128)) as u64
}

/// Upper bound on a keeper-pushed predict mark: must not exceed held_plp * 1.05.
/// held_plp is on-chain, so this caps keeper NAV inflation (drain defense).
public fun mark_within_bound(value: u64, held_plp: u64): bool {
    (value as u128) <= (held_plp as u128) * (MARK_CAP_BPS as u128) / 10_000
}

/// A mark is fresh iff now is at/after ts and within MAX_MARK_AGE_MS.
public fun mark_fresh(ts_ms: u64, now_ms: u64): bool {
    now_ms >= ts_ms && now_ms - ts_ms <= MAX_MARK_AGE_MS
}
