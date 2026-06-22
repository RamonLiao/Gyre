#[test_only]
module triloop::positions_tests;

use sui::test_scenario as ts;
use triloop::share;
use triloop::vault::{Self, Vault, AdminCap, StrategistCap};
use triloop::positions::{Self, LoopPosition};

public struct USDC has drop {}
public struct DUSDC has drop {}

// Helper: build a shared vault and return the StrategistCap to the sender.
fun new_vault(sc: &mut ts::Scenario, admin: address) {
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), 30_000, 8_000, sc.ctx());
    sc.next_tx(admin);
}

#[test]
fun open_loop_begin_binds_provenance_and_flips_state() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    new_vault(&mut sc, admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    let cap = sc.take_from_sender<StrategistCap>();
    let mgr = object::id_from_address(@0xBEEF);

    let pos = positions::open_loop_begin(&cap, &mut v, mgr);
    assert!(vault::is_in_loop(&v), 0);

    // Consume the potato (hot potato has no drop) via finalize — added in Task 4.
    // Until Task 4 exists, this test will not compile; that's expected (see Step 3).
    positions::finalize_loop(&mut v, pos, 10_000, 0, 0, mgr);
    assert!(!vault::is_in_loop(&v), 1);

    sc.return_to_sender(cap);
    ts::return_shared(v);
    sc.end();
}

// ── Task 3: record_and_check invariant tests (need finalize_loop from Task 4) ──

#[test, expected_failure(abort_code = 2, location = triloop::ltv)] // ELeverageExceeded
fun finalize_aborts_on_leverage() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    // Dedicated vault: ltv_limit=10_000 (max valid) so ltv gate passes at boundary,
    // leverage gate fires first. leverage (110_000) > max_leverage 30_000 → abort 2.
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), 30_000, 10_000, sc.ctx());
    sc.next_tx(admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    let cap = sc.take_from_sender<StrategistCap>();
    let mgr = object::id_from_address(@0xBEEF);
    let pos = positions::open_loop_begin(&cap, &mut v, mgr);
    // collateral 10_000, borrowed 100_000 → leverage_bps = (10_000+100_000)/10_000 * 10_000 = 110_000 > max 30_000 → abort 2
    // ltv 100_000/10_000 = 10_000 bps ≤ 10_000 → would pass, but leverage fires first
    positions::finalize_loop(&mut v, pos, 10_000, 100_000, 0, mgr);
    sc.return_to_sender(cap); ts::return_shared(v); sc.end();
}

#[test, expected_failure(abort_code = 3, location = triloop::ltv)] // ELtvExceeded
fun finalize_aborts_on_ltv() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    // Dedicated vault: ltv_limit=1_000 so the tight ltv gate fires.
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), 30_000, 1_000, sc.ctx());
    sc.next_tx(admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    let cap = sc.take_from_sender<StrategistCap>();
    let mgr = object::id_from_address(@0xBEEF);
    let pos = positions::open_loop_begin(&cap, &mut v, mgr);
    // leverage (12_000/10_000)*10_000=12_000 ≤ 30_000 passes; ltv 2_000 > 1_000 → abort 3
    positions::finalize_loop(&mut v, pos, 10_000, 2_000, 0, mgr);
    sc.return_to_sender(cap); ts::return_shared(v); sc.end();
}

#[test, expected_failure(abort_code = 10, location = triloop::positions)] // EPredictManagerMismatch
fun finalize_aborts_on_manager_swap() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    new_vault(&mut sc, admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    let cap = sc.take_from_sender<StrategistCap>();
    let pos = positions::open_loop_begin(&cap, &mut v, object::id_from_address(@0xA1));
    // finalize against a DIFFERENT manager → EPredictManagerMismatch
    positions::finalize_loop(&mut v, pos, 10_000, 0, 0, object::id_from_address(@0xB2));
    sc.return_to_sender(cap); ts::return_shared(v); sc.end();
}

#[test, expected_failure(abort_code = 9, location = triloop::positions)] // EVaultMismatch (cross-vault potato)
fun finalize_aborts_on_cross_vault_potato() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    // vault 1
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), 30_000, 8_000, sc.ctx());
    // vault 2
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), 30_000, 8_000, sc.ctx());
    sc.next_tx(admin);
    let mut v1 = sc.take_shared<Vault<USDC, DUSDC>>();
    let mut v2 = sc.take_shared<Vault<USDC, DUSDC>>();
    let cap = sc.take_from_sender<StrategistCap>();
    let mgr = object::id_from_address(@0xBEEF);
    let pos = positions::open_loop_begin(&cap, &mut v1, mgr); // bound to v1
    // finalize against v2 → pos.vault_id != id(v2) → EVaultMismatch (fires before end_loop)
    positions::finalize_loop(&mut v2, pos, 10_000, 0, 0, mgr);
    sc.return_to_sender(cap); ts::return_shared(v1); ts::return_shared(v2); sc.end();
}

#[test, expected_failure(abort_code = 1, location = triloop::vault)] // EWrongState: double open
fun open_aborts_when_already_in_loop() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    new_vault(&mut sc, admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    let cap = sc.take_from_sender<StrategistCap>();
    let mgr = object::id_from_address(@0xBEEF);
    let pos1 = positions::open_loop_begin(&cap, &mut v, mgr);
    let pos2 = positions::open_loop_begin(&cap, &mut v, mgr); // aborts: state == InLoop
    // Unreachable at runtime, but compiler needs both potatoes consumed:
    positions::finalize_loop(&mut v, pos1, 10_000, 0, 0, mgr);
    positions::finalize_loop(&mut v, pos2, 10_000, 0, 0, mgr);
    sc.return_to_sender(cap); ts::return_shared(v); sc.end();
}

#[test, expected_failure(abort_code = 8, location = triloop::vault)] // EKillSwitch
fun open_aborts_when_killed() {
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    new_vault(&mut sc, admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    let acap = sc.take_from_sender<vault::AdminCap>();
    vault::kill(&acap, &mut v);
    let scap = sc.take_from_sender<StrategistCap>();
    let mgr = object::id_from_address(@0xBEEF);
    let pos = positions::open_loop_begin(&scap, &mut v, mgr); // aborts: killed
    positions::finalize_loop(&mut v, pos, 10_000, 0, 0, mgr); // unreachable, consumes
    sc.return_to_sender(acap); sc.return_to_sender(scap); ts::return_shared(v); sc.end();
}

// ── Task 5: round-trip property + at-limit monkey tests ──

#[random_test]
fun prop_in_bounds_loop_always_round_trips(c: u64, b: u64) {
    // Deliberately INTERIOR (not near-boundary): the modulus keeps leverage well
    // under the 30_000 cap. The exact-limit edge is covered by monkey_at_limit_passes;
    // the over-limit aborts by finalize_aborts_on_leverage/_on_ltv.
    let collateral = 1_000 + (c % 1_000_000_000);      // > 0
    let borrowed = b % (collateral / 2);                // leverage <= 1.5x, ltv <= ~50%
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    new_vault(&mut sc, admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    let cap = sc.take_from_sender<StrategistCap>();
    let mgr = object::id_from_address(@0xBEEF);

    let pos = positions::open_loop_begin(&cap, &mut v, mgr);
    // floor = 0 (conservative). max_leverage 30_000 bps (3x), ltv_limit 8_000 bps (80%).
    positions::finalize_loop(&mut v, pos, collateral, borrowed, 0, mgr);
    assert!(!vault::is_in_loop(&v), 0); // round-trip back to Idle

    sc.return_to_sender(cap); ts::return_shared(v); sc.end();
}

// At-limit PASS case (the `<=` edge). The over-limit aborts live in
// finalize_aborts_on_leverage / finalize_aborts_on_ltv.
#[test]
fun monkey_at_limit_passes() {
    // Boundary: ltv exactly at limit passes. collateral 10_000, borrowed 8_000
    // → ltv (8_000/10_000)*10_000 = 8_000 bps == ltv_limit (vault default 8_000) → passes.
    // leverage (18_000/10_000)*10_000 = 18_000 bps ≤ 30_000 → passes.
    // Both gates pass at (or under) their limits → round-trip succeeds.
    let admin = @0xA;
    let mut sc = ts::begin(admin);
    new_vault(&mut sc, admin);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    let cap = sc.take_from_sender<StrategistCap>();
    let mgr = object::id_from_address(@0xBEEF);
    let pos = positions::open_loop_begin(&cap, &mut v, mgr);
    positions::finalize_loop(&mut v, pos, 10_000, 8_000, 0, mgr);
    assert!(!vault::is_in_loop(&v), 0);
    sc.return_to_sender(cap); ts::return_shared(v); sc.end();
}

#[test]
fun monkey_at_leverage_limit_passes() {
    // leverage exactly at max_leverage (the `<=` boundary).
    // collateral=10_000, borrowed=20_000, payoff_floor=10_000
    // → leverage_bps = (10_000+20_000)/10_000 * 10_000 = 30_000 == max_leverage 30_000 → passes (<=).
    // → ltv_bps = 20_000/(10_000+10_000) * 10_000 = 10_000 == ltv_limit 10_000 → passes (<=).
    // vault: max_leverage=30_000, ltv_limit=10_000. Both gates pass exactly at their limits.
    let mut sc = ts::begin(@0xA);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), 30_000, 10_000, sc.ctx());
    sc.next_tx(@0xA);
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    let cap = sc.take_from_sender<StrategistCap>();
    let mgr = object::id_from_address(@0xBEEF);
    let pos = positions::open_loop_begin(&cap, &mut v, mgr);
    positions::finalize_loop(&mut v, pos, 10_000, 20_000, 10_000, mgr);
    assert!(!vault::is_in_loop(&v), 0);
    sc.return_to_sender(cap); ts::return_shared(v); sc.end();
}

#[test, expected_failure(abort_code = 2, location = triloop::ltv)] // ELeverageExceeded
// Limits in force are snapshotted at open: loosening the vault AFTER open
// does not relax the gate for the open loop.
fun limits_snapshotted_at_open() {
    let mut sc = ts::begin(@0xA);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), 30_000, 8_000, sc.ctx());
    sc.next_tx(@0xA);
    let scap = sc.take_from_sender<StrategistCap>();
    let acap = sc.take_from_sender<AdminCap>();
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    let mgr = object::id_from_address(@0xA1);
    let pos = positions::open_loop_begin(&scap, &mut v, mgr); // snapshots 30_000 / 8_000
    vault::set_risk_limits(&acap, &mut v, 100_000, 10_000);   // loosen AFTER open
    // leverage_bps(10_000, 60_000) = 70_000 > snapshotted 30_000 -> still aborts
    positions::finalize_loop(&mut v, pos, 10_000, 60_000, 0, mgr);
    sc.return_to_sender(scap); sc.return_to_sender(acap); ts::return_shared(v); sc.end();
}

// ── Task 3: epoch-bump tests (CF-1, F4) ──────────────────────────────────────

#[test]
// After finalize bumps epoch N->N+1, a fresh open is epoch N+1; a stale
// potato cannot be replayed (no-abilities hot potato is non-duplicable, and
// epoch provenance would now mismatch). Asserts the bump happened.
fun finalize_bumps_epoch() {
    let mut sc = ts::begin(@0xA);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), 30_000, 8_000, sc.ctx());
    sc.next_tx(@0xA);
    let scap = sc.take_from_sender<StrategistCap>();
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    let mgr = object::id_from_address(@0xA1);
    assert!(vault::epoch(&v) == 0, 0);
    let pos = positions::open_loop_begin(&scap, &mut v, mgr);
    positions::finalize_loop(&mut v, pos, 10_000, 0, 0, mgr);
    assert!(vault::epoch(&v) == 1, 1); // bumped
    ts::return_shared(v);
    sc.return_to_sender(scap);
    sc.end();
}

#[test, expected_failure(abort_code = 6, location = triloop::positions)] // EEpochMismatch
// A potato opened at epoch 0, if checked against a vault already at epoch 1,
// aborts on epoch provenance. Simulated by bumping via a completed loop, then
// checking a second potato that was opened BEFORE the bump is impossible
// (state==InLoop blocks a 2nd open) — so we assert via record_and_check on a
// manually-staged epoch skew using set_version-style helper is N/A; instead:
// open at epoch0, finalize (epoch->1), then a NEW open is epoch1; reusing the
// destructured potato is impossible. This test instead drives epoch skew by
// asserting record_and_check rejects a pos whose epoch != vault.epoch.
fun stale_epoch_potato_rejected() {
    let mut sc = ts::begin(@0xA);
    vault::create<USDC, DUSDC>(share::new_treasury_for_testing(sc.ctx()), 30_000, 8_000, sc.ctx());
    sc.next_tx(@0xA);
    let scap = sc.take_from_sender<StrategistCap>();
    let mut v = sc.take_shared<Vault<USDC, DUSDC>>();
    let mgr = object::id_from_address(@0xA1);
    let pos = positions::open_loop_begin(&scap, &mut v, mgr); // epoch 0, state InLoop
    vault::bump_epoch_for_testing(&mut v); // force vault to epoch 1 under the open loop
    positions::finalize_loop(&mut v, pos, 10_000, 0, 0, mgr); // record_and_check: pos.epoch 0 != 1 -> abort 6
    abort 0
}
