#!/usr/bin/env bash
# Plan 2a iron_bank leg — testnet e2e round-trip (Task 8).
#
# Validates that the LOCAL INTERFACE STUB (move/margin_iface) links to and drives the
# REAL on-chain deepbook_margin package. RAN GREEN 2026-06-21 (sui 1.73.1, testnet) —
# every margin call fired the real package's events; see move-notes "Plan 2a Task 8".
#
# Coin-agnostic by design: the adapter/vault/stub are generic <T>, so this exercises
# `margin_pool::{mint_supplier_cap,supply,withdraw,user_supply_amount}` with SUI into
# MarginPool<SUI> — identical linking proof to DBUSDC, using funds already in the wallet.
#
# PUBLISH NOTE: the committed Move.toml uses the stub (so `sui move test` stays green).
# To PUBLISH you must temporarily swap deepbook_margin to the REAL git dep so the on-chain
# linkage table is complete, then publish with --skip-dependency-verification:
#   deepbook_margin = { git = "https://github.com/MystenLabs/deepbookv3.git", subdir = "packages/deepbook_margin", rev = "margin-testnet" }
#   sui client publish --skip-dependency-verification --gas-budget 500000000
# then restore the stub line. (The stub can compile+test but cannot supply the publish linkage.)
set -euo pipefail

# ── Pinned testnet IDs (re-verify before re-running — testnet redeploys) ──
REG=0x48d7640dfae2c6e9ceeada197a7a1643984b5a24c55a0c6c023dac77e0339f75   # MarginRegistry
POOL=0xcdbbe6a72e639b647296788e2e4b1cac5cea4246028ba388ba1332ff9a382eea  # MarginPool<SUI>
SUI=0x2::sui::SUI
DUSDC=0xe95040085976bfd54a1a07225cd46c8a2b4e8e2b6732f140a0fc49850ba73e1a::dusdc::DUSDC  # vault Sleeve type
CLOCK=0x6

# ── Filled from your publish + create (see move-notes for the 2026-06-21 run's IDs) ──
PKG=${PKG:?set PKG to the published triloop package id}
VAULT=${VAULT:?set VAULT to the shared Vault<SUI,DUSDC> id}
ADMIN=${ADMIN:?set ADMIN to the AdminCap id}
STRAT=${STRAT:?set STRAT to the StrategistCap id}
ME=$(sui client active-address)

echo "1) install_supplier_cap (real mint_supplier_cap + pin pool)"
sui client call --package $PKG --module ironbank --function install_supplier_cap \
  --type-args $SUI $DUSDC --args $ADMIN $VAULT $POOL $REG $CLOCK --gas-budget 100000000

echo "2) install again -> MUST abort ECapAlreadyInstalled (16)"
sui client call --package $PKG --module ironbank --function install_supplier_cap \
  --type-args $SUI $DUSDC --args $ADMIN $VAULT $POOL $REG $CLOCK --gas-budget 100000000 \
  && { echo "FAIL: second install did not abort"; exit 1; } || echo "  -> aborted as expected"

echo "3) deposit 2 SUI (pre-supply, iron_bank value=0)"
sui client ptb --split-coins gas '[2000000000]' --assign c \
  --move-call $PKG::ironbank::deposit "<$SUI,$DUSDC>" @$VAULT c.0 @$POOL @$CLOCK --assign sh \
  --transfer-objects '[sh]' @$ME --gas-budget 100000000

echo "4) supply_to_pool 1 SUI (real margin supply; emits SupplyExecuted)"
sui client call --package $PKG --module ironbank --function supply_to_pool \
  --type-args $SUI $DUSDC --args $STRAT $VAULT $POOL $REG 1000000000 $CLOCK --gas-budget 100000000

echo "5) deposit 1 SUI again (prices off EXACT NAV via real user_supply_amount; no dilution)"
sui client ptb --split-coins gas '[1000000000]' --assign c \
  --move-call $PKG::ironbank::deposit "<$SUI,$DUSDC>" @$VAULT c.0 @$POOL @$CLOCK --assign sh \
  --transfer-objects '[sh]' @$ME --gas-budget 100000000

echo "6) withdraw_from_pool(None) (real margin withdraw; WithdrawExecuted reports ACTUAL amount incl. earned interest)"
sui client ptb --move-call 0x1::option::none "<u64>" --assign amt \
  --move-call $PKG::ironbank::withdraw_from_pool "<$SUI,$DUSDC>" @$STRAT @$VAULT @$POOL @$REG amt @$CLOCK \
  --gas-budget 100000000

echo "7) LP withdraw all shares -> SUI back (value=0, pool empty). Merge your SHARE coins first, then:"
echo "   sui client ptb --merge-coins @<SHARE_A> '[@<SHARE_B>]' \\"
echo "     --move-call $PKG::ironbank::withdraw \"<$SUI,$DUSDC>\" @$VAULT @<SHARE_A> @$POOL @$CLOCK --assign out \\"
echo "     --transfer-objects '[out]' @$ME --gas-budget 100000000"
echo "DONE — round-trip complete."
