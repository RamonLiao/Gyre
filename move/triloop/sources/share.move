/// LP share token for the TriLoop vault. One concrete coin type for the MVP
/// (single vault deployment); the Vault holds its `TreasuryCap` and mints/burns
/// shares on deposit/withdraw.
module triloop::share;

use sui::coin;
use std::option;
use sui::transfer;

/// One-time witness + LP share coin type.
public struct SHARE has drop {}

fun init(witness: SHARE, ctx: &mut TxContext) {
    let (treasury, metadata) = coin::create_currency(
        witness,
        6,                       // decimals — match 6-dec USD denomination
        b"vTRILOOP",
        b"TriLoop Vault Share",
        b"LP share of the DeepBook BTC Vault",
        option::none(),
        ctx,
    );
    transfer::public_freeze_object(metadata);
    transfer::public_transfer(treasury, ctx.sender());
}

#[test_only]
public fun new_treasury_for_testing(ctx: &mut TxContext): coin::TreasuryCap<SHARE> {
    coin::create_treasury_cap_for_testing<SHARE>(ctx)
}
