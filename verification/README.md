# Revert Lend V3 Formal Verification & Invariant Suite

Machine-checked **Lean 4** formal specification and proofs (zero `sorry`s, standard Lean 4 axioms only) paired with a **Foundry** differential fuzzing, USDT-quirk integration, and stateful invariant test suite validating unmodified `src/` Solidity contracts (`V3Vault`, `InterestRateModel`, `V3Oracle`, and V3 transformers/periphery).

## Scope & Verified Properties

### Lean 4 Proof Modules (`V3Vault/*.lean`)

| Module | Proved Properties |
| --- | --- |
| `V3Vault/Math.lean` | Exact Q32/Q64/Q96/Q128 constants, OpenZeppelin `mulDiv` (floor/ceil), share/asset conversions, `InterestRateModel`, `_calculateGlobalInterest`, `_calculateLiquidation`, `_handleReserveLiquidation` |
| `V3Vault/State.lean` | Executable `VaultState` transition model (`accrue`, `deposit`/`mint`, `withdraw`/`redeem`, `borrow`, `repay`, `withdrawReserves`, `liquidate`) |
| `V3Vault/RoundingProofs.lean` | ERC-4626 and debt share rounding no-arbitrage (`deposit → redeem`, `mint → withdraw`, `borrow → repayShares` never extract profit) |
| `V3Vault/InterestProofs.lean` | Utilization bounded in `[0, Q64]`, kink monotonicity, and `supplyRate ≤ borrowRate` unconditionally |
| `V3Vault/LiquidationProofs.lean` | `_calculateLiquidation` arithmetic no-revert safety, exact cost conservation (`liquidatorCost + reserveCost == debt`), `liquidationValue ≤ fullValue`, minimum penalty lower bound, and `_handleReserveLiquidation` bounds |
| `V3Vault/SolvencyProofs.lean` | Exact global solvency (`balance + debt ≥ lent`) preservation across `deposit`, `mint`, `withdraw`, `redeem`, `borrow`, `repay`, `withdrawReserves` (respecting `reserveProtectionFactorX32`), and `liquidate` (including bad-debt socialization) |
| `V3Vault/PositionSplitProofs.lean` | `V3Vault._sendPositionValue` no-div-by-zero and `uint128` cast safety across full, partial-fee, and liquidity-reduction branches |
| `V3Vault/CollateralTransformProofs.lean` | Global `debtSharesTotal` and per-token `tokenConfigs[T].totalDebtShares` conservation; enumerable ownership (`ownedTokens`, `ownedTokensIndex`, `tokenOwner`) swap-and-pop bijectivity |
| `V3Vault/BorrowHealthProofs.lean` | Direct `borrow` 95% `BORROW_SAFETY_BUFFER_X32` non-liquidatability & margin, `repay(exactDebt)` guaranteed full loan closure (never trapped by `MinLoanSize`), and `minLoanSize` preservation on partial repayments |
| `V3Vault/ERC4626Proofs.lean` | Same-day `deposit(maxDeposit)` / `mint(maxMint)` / `withdraw(maxWithdraw)` / `redeem(maxRedeem)` soundness and `preview*` exactness |
| `V3Vault/CollateralLimitAndTransformProofs.lean` | Multi-step inductive solvency (`List VaultAction`), multi-step `transform()` callback debt-share conservation (`List TransformOp`), repayment liveness under lowered `CollateralValueLimit`, same-day repay→reborrow daily debt limit safety, and `uint256` non-overflow bounds for `_calculateGlobalInterest` & `withdrawReserves` |
| `V3Vault/CoreCompletionProofs.lean` | Multi-step time-advancing `accrue` solvency (`ValidTimedTrace` with reserve-factor interest dominance), access-control separation (`owner` vs `emergencyAdmin`, `remove`, `decreaseLiquidityAndCollect`, Permit2), and `V3Oracle._getAmounts` 3-branch bounds & monotonicity |
| `V3Vault/OracleProofs.lean` | `V3Oracle._requireMaxDifference` deviation/positivity bounds, exact Euclidean floor division (`Int.ediv`) for negative TWAP ticks, Chainlink scaling positivity (`feedDecimals ≤ 28`), `feeValue ≤ value`, and `BitVec 256` fee-growth wraparound |
| `V3Vault/OracleDeepProofs.lean` | Complete 3-branch `BitVec 256` `_getFeeGrowthInside` & `_getUncollectedFees` wraparound proofs, L2 sequencer uptime & Chainlink staleness rejection, and `_getTWAPPriceX96` inversion safety for `sqrtPriceX96 ≥ 2^48` |
| `V3Vault/PeripheryProofs.lean` | `AutoCompound` / `AutoRange` reward & `maxAddAmount` no-underflow and fee caps, `AutoRange` exact Euclidean `baseTick` floor multiple, `Automator._validateSwap` monotonicity, `V3Utils` / `LeverageTransformer` / `FlashloanLiquidator` conservation, and `ChainlinkFeedCombinator` staleness monotonicity |
| `V3Vault/PeripheryCompletionProofs.lean` | `AutoExit` 3-way trigger-tick partition & reward conservation, `Swapper.uniswapV3SwapCallback` pool authentication & exact payment, `V3Utils.onERC721Received` NFT-return invariant, `WITHDRAW_AND_COLLECT_AND_SWAP` conservation, and `LeverageTransformer.leverageUp` conservation |

### Foundry Verification Suite (`foundry/`)

Self-contained Foundry project (Solc `0.8.24`) importing unmodified `../../src/` contracts:

- `test/V3VaultLeanDiff.t.sol` — Differential fuzz tests against `.lake/build/bin/v3vault-cli` (`_calculateLiquidation`, `InterestRateModel`, share/asset conversions, `_calculateGlobalInterest`), plus live Solidity fuzz/unit verification of exact-debt loan closure, swap-and-pop bijectivity, zero-cap repayment liveness, daily debt limit repay→reborrow, `emergencyAdmin` isolation, and reserve-factor accrual solvency.
- `test/V3OracleLeanDiff.t.sol` — Differential fuzz tests for `_requireMaxDifference`, negative TWAP tick rounding, 3-branch `uint256` fee-growth wraparound, and L2 sequencer down/grace-period enforcement.
- `test/V3PeripheryLeanDiff.t.sol` — Differential fuzz tests for `AutoRange` `baseTick`, `AutoCompound` rewards, `Automator._validateSwap`, `ChainlinkFeedCombinator`, `Swapper` callback authentication, and `V3Utils.onERC721Received`.
- `test/V3VaultInvariant.t.sol`:
  - `V3VaultInvariantTest` — **8 stateful invariants** across **256 runs × 100 depth = 25,600 chained multi-actor EVM calls** (deposits, mints, withdrawals, redeems, creates, borrows, partial & exact repays, removes, partial & bad-debt liquidations, cross-pool `transform` replacements, real `LeverageTransformer.leverageUp` / `leverageDown`, mid-flight admin config updates, high-utilization withdrawals, `decreaseLiquidityAndCollect`, `withdrawReserves`, time warps, and oracle price swings).
  - `V3VaultUSDTQuirkTest` — Integration test using a strict mainnet-USDT mock (void-return `transfer`/`transferFrom`/`approve` and non-zero→non-zero `approve` revert) across repeated `V3Vault`, `LeverageTransformer`, and `AutoCompound` executions.

## Operating-Domain & Trust Assumptions

As with any formal verification suite, the theorems above hold under the following domain and trust boundaries:

1. **Standard ERC-20 tokens & decimal scales** — Lending and collateral assets are non-rebasing and non-fee-on-transfer (non-standard void-return and non-zero `approve` behavior such as mainnet USDT is explicitly tested and supported), and token/feed decimals lie within standard production ranges.
2. **Normal Uniswap V3 & oracle operating ranges** — Pools are spec-compliant Uniswap V3 pools operating within normal tick/price ranges (`sqrtPriceX96 ≥ 2^48`), and configured Chainlink and L2 sequencer uptime feeds are live and properly configured.
3. **Healthy production vault configuration** — The vault operates with normal configured parameters (e.g., positive `reserveFactorX32` and positive `lastLendExchangeRateX96`).
4. **Trusted admin & whitelisted transformers** — Owner/admin roles are trusted, and owner-whitelisted transformers adhere to the vault's NFT custody interface.
5. **Protocol & keeper execution boundaries** — View theorems match `V3Vault`'s on-chain interface semantics (same-day daily-limit views, balance-clamped `withdraw`, unbuffered health check on `transform`), and automated off-chain keepers validate single-pool swap execution bounds before submitting transactions.
6. **Model-to-bytecode & EVM boundary** — Lean 4 proves properties of the mathematical/state-machine specification; Foundry differential fuzzing and stateful invariants empirically validate equivalence against compiled Solidity `0.8.24` bytecode. Standard EVM, compiler, and external economic/MEV assumptions sit outside proof scope.

## Running

```bash
# 1. Verify all Lean 4 proofs (0 sorrys, standard axioms only) and build v3vault-cli
cd verification
lake build

# 2. Run all Foundry differential fuzz tests, USDT-quirk test, and stateful invariants
cd foundry
forge test --fuzz-runs 256 -vv
```
