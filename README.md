# 🌀 Gyre Vault

> **The Flagship Sui Composability Demo:** A tokenised yield vault orchestrating **Iron Bank**, **DeepBook Margin**, and **DeepBook Predict** in a single atomic transaction to deliver 3–5× capital efficiency.

---

## 🛑 The Pain Point

Sui's core marketing pitch is **atomic composability** via Programmable Transaction Blocks (PTBs). However:
*   **Siloed TVL:** Existing DeFi strategies are isolated. No live mainnet product actually stacks three distinct protocols within a single transaction.
*   **Sub-optimal Yields:** LPs must choose between low LST yields (~4%) or highly volatile/manual prediction market strategies.
*   **Flash-Loan Complexity:** EVM equivalents require complex custom callback adapter contracts, adding massive audit overhead and attack surfaces.

---

## 🌀 The Solution: Gyre

**Gyre** (meaning *a circular ocean current*) is a structured yield vault that simplifies, leverages, and secures composed DeFi on Sui. 

LPs deposit a single asset (**USDsui**) and receive **`vGyre` shares**, while the vault automatically executes a leveraged yield loop across three protocols in **one atomic PTB**:

```
                  ┌────────────────────────┐
                  │   LP deposits USDsui   │
                  └───────────┬────────────┘
                              ▼
        ┌───────────────────────────────────────────┐
        │        Single Atomic PTB Execution        │
        └─────────────────────┬─────────────────────┘
                              │
            ┌─────────────────┼─────────────────┐
            ▼                 ▼                 ▼
     [ 1. Iron Bank ]  [ 2. DeepBook Margin ]  [ 3. DeepBook Predict ]
      Supply USDsui  ──►  Borrow dUSDC debt  ──►   Mint ATM Range
```

---

## ⚙️ The Core Loop

Every epoch, Gyre orchestrates the following flow client-side using a single PTB:
1.  **Lend:** Supplies deposited `USDsui` (Slush LST) to **Iron Bank** to earn base staking yields.
2.  **Leverage:** Borrows `dUSDC` from **DeepBook Margin** using the lending receipt as collateral.
3.  **Yield:** Deploys the borrowed `dUSDC` into **DeepBook Predict** to mint At-The-Money (ATM) range options, capturing high range premia.
4.  **Auto-Roll:** Upon expiry, an off-chain keeper triggers permissionless redemption, repays the margin debt, and reinvests the surplus into the next loop.

---

## 🛡️ Bounded Risk (Why It Is Safe)

Unlike typical spot leverage loops that are vulnerable to sudden liquidation cascades, Gyre introduces **Option-Bounded LTV**:
*   **Known Worst-Case Payoff:** A Predict range position has a mathematically defined payoff floor at the moment of minting.
*   **Deterministic Safety:** The vault recomputes and stress-tests LTV limits against this worst-case payout floor rather than spot oracle marks, making the leverage objectively safer.
*   **Auto-Deleveraging:** If the oracle price nears the range edge, the off-chain keeper executes a partial unwind PTB to protect capital.

---

## 🛠️ Architecture & Integration

*   **DeepBook V3 Spot:** Used for executing slippage-optimised FX legs on unwind.
*   **DeepBook Margin:** Enables low-latency borrowing directly within the shared `BalanceManager` state.
*   **DeepBook Predict:** Leverages `predict::mint` and `predict::redeem` for automated option-writing strategies.
*   **Iron Bank:** Provides institutional-grade collateralised lending for LST assets.
*   **Single-Signature PTB:** Client-side TypeScript SDK composes all protocol calls, eliminating the need for flash-loan smart contracts.

---

## 🏆 Hackathon Track Alignment

*   **Real-World Impact (50%):** Delivers a direct, monetisable yield product for LST holders and solves the exact composability challenge outlined in the track handbook.
*   **Technical Excellence (20%):** Orchestrates three mainnet protocols within a single transaction using Sui's unique object ownership model.
*   **UX (10%):** Abstracting complex, multi-hop leverage loops into a simple one-click deposit interface.
