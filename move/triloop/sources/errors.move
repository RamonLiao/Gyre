module triloop::errors;

const EWrongState: u64 = 1;
const ELeverageExceeded: u64 = 2;
const ELtvExceeded: u64 = 3;
const EOracleStale: u64 = 4;
const EZeroShares: u64 = 5;
const EEpochMismatch: u64 = 6;
const ENotAdmin: u64 = 7;
const EKillSwitch: u64 = 8;
const EVaultMismatch: u64 = 9;
const EPredictManagerMismatch: u64 = 10;
const ENotStrategist: u64 = 11;
const EFeeBoundExceeded: u64 = 12;
const ELeverageBoundExceeded: u64 = 13;
const EInsufficientBuffer: u64 = 14;
const EWrongVersion: u64 = 15;
const ECapAlreadyInstalled: u64 = 16;
const EAlreadySettled: u64 = 17;
const ENoSupplierCap: u64 = 18;
const EWrongPool: u64 = 19;
const EWrongPredict: u64 = 20;
const EStaleMark: u64 = 21;
const EMarkTooHigh: u64 = 22;
const ELegConflict: u64 = 23;
const EInvalidLimit: u64 = 24;

public fun wrong_state(): u64 { EWrongState }
public fun leverage_exceeded(): u64 { ELeverageExceeded }
public fun ltv_exceeded(): u64 { ELtvExceeded }
public fun oracle_stale(): u64 { EOracleStale }
public fun zero_shares(): u64 { EZeroShares }
public fun epoch_mismatch(): u64 { EEpochMismatch }
public fun not_admin(): u64 { ENotAdmin }
public fun kill_switch(): u64 { EKillSwitch }
public fun vault_mismatch(): u64 { EVaultMismatch }
public fun predict_manager_mismatch(): u64 { EPredictManagerMismatch }
public fun not_strategist(): u64 { ENotStrategist }
public fun fee_bound_exceeded(): u64 { EFeeBoundExceeded }
public fun leverage_bound_exceeded(): u64 { ELeverageBoundExceeded }
public fun insufficient_buffer(): u64 { EInsufficientBuffer }
public fun wrong_version(): u64 { EWrongVersion }
public fun cap_already_installed(): u64 { ECapAlreadyInstalled }
public fun already_settled(): u64 { EAlreadySettled }
public fun no_supplier_cap(): u64 { ENoSupplierCap }
public fun wrong_pool(): u64 { EWrongPool }
public fun wrong_predict(): u64 { EWrongPredict }
public fun stale_mark(): u64 { EStaleMark }
public fun mark_too_high(): u64 { EMarkTooHigh }
public fun leg_conflict(): u64 { ELegConflict }
public fun invalid_limit(): u64 { EInvalidLimit }
