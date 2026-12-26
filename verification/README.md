# Lean 4 Formal Verification & Stateful Foundry Invariant Suite (`aero`)

Machine-checked Lean 4 proofs (`0 sorry`s, standard axioms only), Lean↔Solidity FFI differential fuzzing, and stateful multi-actor EVM invariant testing for the Base Aerodrome deployment of Revert Lend (`src/`).

## Layout

### Lean 4 Proofs (`AeroLend/`)
- [AeroLend/Math.lean](AeroLend/Math.lean) — Q-constants, `mulDivDown`/`mulDivUp` bounds, `compoundOutcomeCheck`, `aeroCalculateAmountOutMin`, `sumMulDivChecked`, and `handleReserveLiquidationAero`.
- [AeroLend/GaugeManagerProofs.lean](AeroLend/GaugeManagerProofs.lean) — Multi-step inductive AERO backing invariant (`aeroBalance + rootPending ≥ reservedRewards`) across all 5 `GaugeManager` reward operations, surplus-sweep protection (`withdrawBalances`), add-liquidity & compound token conservation without underflow, positive quote floors, and strict `onERC721Received` custody auth.
- [AeroLend/VaultAeroProofs.lean](AeroLend/VaultAeroProofs.lean) — Multi-step `TX_SUPPLY_INFLATION_SHARES_SLOT` flash-deposit monotonicity, `VaultLib.handleReserveLiquidation` mid-day daily-cap rescaling, epoch-scoped `transformApprovals` invalidation on `remove`, delegate isolation & custody transition guards, and transient `expectReplacement` authentication.
- [AeroLend/AutoRangeAndPoolsideProofs.lean](AeroLend/AutoRangeAndPoolsideProofs.lean) — `AutoRangeAndCompound` monotonic reward fee cap (`≤ 10%`), auto-compound conservation, staking consent revocation on owner change / vault exit, `PoolsidePosition` single-NFT lifecycle, terminal `Closed` state, and independent settlement slippage/conservation bounds.
- [AeroLend/OracleAndSwapperAeroProofs.lean](AeroLend/OracleAndSwapperAeroProofs.lean) — `Swapper._calculateAmountOutMin` division-by-zero freedom over full `uint160`, `V3Oracle._sumMulDiv` exactness for `0 < denominator ≤ 2^255`, strict non-zero sequencer rejection, `StockTwapFeed` Euclidean floor division & round guards, `FlashloanLiquidator` callback auth, and `AeroGaugeRegistrationCondition` first-time registration.
- [AeroLend/PoolsideDeepProofs.lean](AeroLend/PoolsideDeepProofs.lean) — Deep verification of `PoolsideFactory` & `PoolsidePosition`: native ETH + ERC-20 funding conservation & fee-on-transfer rejection, full 5-state multi-step inductive trace proving zero transient-state persistence & permanent zero-debt, unconditional manual escape-hatch liveness under pause + penalty window, and `_settleBalances` 4-slot overlap idempotence & `try/catch` fallback conservation.
- [AeroLend/V3UtilsAeroProofs.lean](AeroLend/V3UtilsAeroProofs.lean) — Aero-branch `V3Utils.sol`, `Transformer.sol`, and `Swapper.sol` verification: `_validateCaller` transient-owner reentrancy hardening, `_prepareAdd` native ETH + ERC-20 conservation & exact composition with `PoolsideFactory.create`, all-4-branch `_swapAndPrepareAmounts` + `_returnLeftoverTokens` conservation, `WITHDRAW_AND_COLLECT_AND_SWAP` & `V3Utils.swap` conservation (including `targetToken == 0`), vault `expectReplacement` ordering & `onERC721Received` NFT return guarantee, Cantina LEND-105 `receive()` / `withdrawETH()` ETH isolation, and `Swapper._mintPosition` fallback + `_routerSwap` spend/slippage/allowance bounds.
- [Main.lean](Main.lean) — Native CLI (`aero-lend-cli`) invoked via Foundry FFI for differential fuzzing.

### Foundry Differential & Stateful Invariant Tests (`diff-test/`)
- [diff-test/test/AeroLeanDiff.t.sol](diff-test/test/AeroLeanDiff.t.sol) — 5 Lean↔Solidity FFI differential fuzz tests (256 runs each) + live `V3Vault` & `V3Oracle` invariant tests against unmodified `src/`.
- [diff-test/test/PoolsideDeepDiff.t.sol](diff-test/test/PoolsideDeepDiff.t.sol) — 7 targeted `PoolsideFactory`, `PoolsidePosition`, `V3Utils`, and `Transformer` proofs-to-bytecode tests (ETH-rejecting contract beneficiary WETH refund, fee-on-transfer rejection, unconditional manual escape under pause & penalty window, `_settleBalances` overlap + failed-quote fallback, Cantina LEND-105 `receive()`/`withdrawETH()` ETH isolation, `_validateCaller` transient-owner hijack block, and `V3Utils.swap` / zero-target withdrawal conservation).
- [diff-test/test/AeroGaugeInvariant.t.sol](diff-test/test/AeroGaugeInvariant.t.sol) — 6 stateful multi-actor EVM invariants (256 runs × 100 depth = 25,600 calls) against unmodified `GaugeManager`, `V3Vault`, `VaultLib`, and `InterestRateModel`.
- [diff-test/test/PoolsideInvariant.t.sol](diff-test/test/PoolsideInvariant.t.sol) — 6 stateful multi-actor EVM invariants (256 runs × 100 depth = 25,600 calls) against unmodified `PoolsideFactory`, `PoolsidePosition`, `V3Utils`, `AutoExit`, `AutoRangeAndCompound`, `V3Vault`, and `GaugeManager`.
- [diff-test/test/AutoRangeAndCompoundInvariant.t.sol](diff-test/test/AutoRangeAndCompoundInvariant.t.sol) — 6 stateful multi-actor EVM invariants (256 runs × 100 depth = 25,600 calls) against unmodified `AutoRangeAndCompound`, `V3Vault`, and `GaugeManager`.

## Running Locally

### 1. Build Lean 4 Proofs & Native Differential Oracle
Requires [Lean 4.37.1](https://lean-lang.org/) (`elan`).
```bash
cd verification
lake build
```

### 2. Run Foundry Differential & Stateful Invariant Suites
Requires [Foundry](https://book.getfoundry.sh/) (`forge` with `solc 0.8.24`).
```bash
cd verification/diff-test
forge test --fuzz-runs 256 -vv
```
