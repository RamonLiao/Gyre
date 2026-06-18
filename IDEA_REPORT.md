# Three-Protocol Margin Loop Vault

**One-line pitch**: Atomic-PTB vault that borrows dUSDC on `deepbook_margin` against `iron_bank` USDsui collateral, deploys into Predict ranges, and repays from settlement — the flagship Sui composability demo.

## Problem it solves
Sui composability is asserted but rarely shown end-to-end. No vault today actually stacks three live mainnet protocols (DeepBook spot/margin, Iron Bank, Predict) in one atomic transaction.

## Core mechanism
1. User deposits USDsui (Slush LST).
2. Single PTB: supply USDsui → `iron_bank`, borrow dUSDC on `deepbook_margin`, `predict::mint` ATM range, store position.
3. On expiry: `redeem_permissionless`, repay margin, return surplus to LP.
4. Liquidation path with LTV bounded by worst-case Predict payout.

## Why this track
HANDBOOK calls this the **"flagship Sui composability demo."** Real-World 50% lands hard because it uses every mainnet-live primitive the track lists.

## Win probability: 78/100
Judge-listed flagship + Tech 20% maxed. Risk: hard to make safe in 6 weeks; one bug = unwinnable demo. Single-PTB atomicity is genuinely difficult.

## Risks / weaknesses
- Liquidation edge cases vs Predict range payouts → math-heavy.
- Worst-case slippage on margin unwind.
- Demo requires real testnet liquidity across three protocols.
- One protocol downtime kills demo.

## Required Sui primitives
- `deepbook_margin`, `iron_bank` (USDsui via Slush), DeepBook spot for FX legs.
- DeepBook Predict: `predict::mint/redeem`, `PredictManager`.
- Single PTB orchestration.

## MVP scope
- Vault Move module + share token.
- Single-PTB open/close.
- LTV monitor + auto-deleverage keeper.
- Frontend: deposit/withdraw, live position, projected APY by strike width.
- Demo script: open 10k position, fast-forward to settlement, show repaid + LP yield.
