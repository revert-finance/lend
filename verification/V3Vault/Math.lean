/-
  V3Vault/Math.lean
  Exact Lean 4 transcription of Revert Lend's V3Vault.sol and InterestRateModel.sol
  fixed-point arithmetic, interest accrual, liquidation math, and reserve calculations.

  Source references:
    - src/utils/Constants.sol
    - src/InterestRateModel.sol
    - src/V3Vault.sol
-/

namespace V3Vault

/-! ## Fixed-Point Constants (Constants.sol & V3Vault.sol & InterestRateModel.sol) -/

-- Exact GMP Nat literals (2^32, 2^64, 2^96, 2^128) for instant kernel checking.
def Q32 : Nat := 4294967296
def Q64 : Nat := 18446744073709551616
def Q96 : Nat := 79228162514264337593543950336
def Q128 : Nat := 340282366920938463463374607431768211456

-- Kernel-verified identities confirming exact powers of two:
theorem Q32_eq_pow : Q32 = 2 ^ 32 := rfl
theorem Q64_eq_mul : Q64 = Q32 * Q32 := rfl
theorem Q96_eq_mul : Q96 = Q64 * Q32 := rfl
theorem Q128_eq_mul : Q128 = Q64 * Q64 := rfl

-- V3Vault.sol:34-44 (exact Solidity uint32/uint256 constant values)
def MAX_COLLATERAL_FACTOR_X32 : Nat := 3865470566
def MIN_LIQUIDATION_PENALTY_X32 : Nat := 85899345
def MAX_LIQUIDATION_PENALTY_X32 : Nat := 429496729
def MIN_RESERVE_PROTECTION_FACTOR_X32 : Nat := 42949672
def MAX_DAILY_LEND_INCREASE_X32 : Nat := 429496729
def MAX_DAILY_DEBT_INCREASE_X32 : Nat := 429496729
def BORROW_SAFETY_BUFFER_X32 : Nat := 4080218931

theorem MAX_COLLATERAL_FACTOR_X32_eq : MAX_COLLATERAL_FACTOR_X32 = Q32 * 90 / 100 := rfl
theorem MIN_LIQUIDATION_PENALTY_X32_eq : MIN_LIQUIDATION_PENALTY_X32 = Q32 * 2 / 100 := rfl
theorem MAX_LIQUIDATION_PENALTY_X32_eq : MAX_LIQUIDATION_PENALTY_X32 = Q32 * 10 / 100 := rfl
theorem MIN_RESERVE_PROTECTION_FACTOR_X32_eq : MIN_RESERVE_PROTECTION_FACTOR_X32 = Q32 / 100 := rfl
theorem BORROW_SAFETY_BUFFER_X32_eq : BORROW_SAFETY_BUFFER_X32 = Q32 * 95 / 100 := rfl

-- InterestRateModel.sol:14-17
def YEAR_SECS : Nat := 31557600
def MAX_BASE_RATE_X64 : Nat := 1844674407370955161
def MAX_MULTIPLIER_X64 : Nat := 36893488147419103232

theorem MAX_BASE_RATE_X64_eq : MAX_BASE_RATE_X64 = Q64 / 10 := rfl
theorem MAX_MULTIPLIER_X64_eq : MAX_MULTIPLIER_X64 = Q64 * 2 := rfl

/-! ## OpenZeppelin Math.mulDiv (Floor & Ceil) -/

/-- Exact equivalent of OpenZeppelin `Math.mulDiv(x, y, d, Math.Rounding.Down)`. -/
def mulDivDown (x y d : Nat) : Nat :=
  (x * y) / d

/-- Exact equivalent of OpenZeppelin `Math.mulDiv(x, y, d, Math.Rounding.Up)` for `d > 0`. -/
def mulDivUp (x y d : Nat) : Nat :=
  let q := (x * y) / d
  if (x * y) % d == 0 then q else q + 1

/-! ## Share / Asset Conversions (V3Vault.sol:1376-1391) -/

def convertToSharesDown (amount exchangeRateX96 : Nat) : Nat :=
  mulDivDown amount Q96 exchangeRateX96

def convertToSharesUp (amount exchangeRateX96 : Nat) : Nat :=
  mulDivUp amount Q96 exchangeRateX96

def convertToAssetsDown (shares exchangeRateX96 : Nat) : Nat :=
  mulDivDown shares exchangeRateX96 Q96

def convertToAssetsUp (shares exchangeRateX96 : Nat) : Nat :=
  mulDivUp shares exchangeRateX96 Q96

/-! ## InterestRateModel (InterestRateModel.sol:43-97) -/

structure InterestRateParams where
  baseRatePerSecondX64 : Nat
  multiplierPerSecondX64 : Nat
  jumpMultiplierPerSecondX64 : Nat
  kinkX64 : Nat
  deriving Repr, DecidableEq

/-- Mirrors `InterestRateModel.setValues` validation and scaling. -/
def mkInterestRateParams (baseYear multYear jumpYear kink : Nat) : Option InterestRateParams :=
  if baseYear > MAX_BASE_RATE_X64 || multYear > MAX_MULTIPLIER_X64 || jumpYear > MAX_MULTIPLIER_X64
      || kink ≥ Q64 then
    none
  else
    some {
      baseRatePerSecondX64 := baseYear / YEAR_SECS
      multiplierPerSecondX64 := multYear / YEAR_SECS
      jumpMultiplierPerSecondX64 := jumpYear / YEAR_SECS
      kinkX64 := kink
    }

/-- Mirrors `InterestRateModel.getUtilizationRateX64(cash, debt)`. -/
def getUtilizationRateX64 (cash debt : Nat) : Nat :=
  if debt == 0 then 0 else (debt * Q64) / (cash + debt)

/-- Mirrors `InterestRateModel.getRatesPerSecondX64(cash, debt)`. -/
def getRatesPerSecondX64 (irm : InterestRateParams) (cash debt : Nat) : Nat × Nat :=
  let u := getUtilizationRateX64 cash debt
  let borrowRateX64 :=
    if u ≤ irm.kinkX64 then
      (u * irm.multiplierPerSecondX64 / Q64) + irm.baseRatePerSecondX64
    else
      let normalRateX64 := (irm.kinkX64 * irm.multiplierPerSecondX64 / Q64) + irm.baseRatePerSecondX64
      let excessUtilX64 := u - irm.kinkX64
      (excessUtilX64 * irm.jumpMultiplierPerSecondX64 / Q64) + normalRateX64
  let supplyRateX64 := u * borrowRateX64 / Q64
  (borrowRateX64, supplyRateX64)

/-! ## Global Interest & Reserves (V3Vault.sol:1109-1119, 1263-1289) -/

/-- Mirrors `V3Vault._getBalanceAndReserves`. -/
def getReserves (balance debtSharesTotal totalSupply debtRateX96 lendRateX96 : Nat) : Nat :=
  let debt := convertToAssetsUp debtSharesTotal debtRateX96
  let lent := convertToAssetsUp totalSupply lendRateX96
  if balance + debt > lent then balance + debt - lent else 0

/-- Mirrors `V3Vault._calculateGlobalInterest`. -/
def calculateGlobalInterest
    (irm : InterestRateParams)
    (balance debtSharesTotal oldDebtRateX96 oldLendRateX96 reserveFactorX32 lastRateUpdate now : Nat)
    : Nat × Nat :=
  let timeElapsed := now - lastRateUpdate
  if timeElapsed != 0 && lastRateUpdate != 0 then
    let debt := convertToAssetsUp debtSharesTotal oldDebtRateX96
    let (borrowRateX64, supplyRateRaw) := getRatesPerSecondX64 irm balance debt
    let supplyRateX64 := mulDivDown supplyRateRaw (Q32 - reserveFactorX32) Q32
    let newDebtRateX96 := oldDebtRateX96 + oldDebtRateX96 * timeElapsed * borrowRateX64 / Q64
    let newLendRateX96 := oldLendRateX96 + oldLendRateX96 * timeElapsed * supplyRateX64 / Q64
    (newDebtRateX96, newLendRateX96)
  else
    (oldDebtRateX96, oldLendRateX96)

/-! ## Loan Health & Liquidation Math (V3Vault.sol:1176-1239, 1365-1374) -/

/-- Mirrors `V3Vault._checkLoanIsHealthy`. -/
def calcCollateralValue (fullValue collateralFactorX32 : Nat) : Nat :=
  mulDivDown fullValue collateralFactorX32 Q32

def isLoanHealthy (debt fullValue collateralFactorX32 : Nat) (withBuffer : Bool) : Bool :=
  let collateralValue := calcCollateralValue fullValue collateralFactorX32
  let effectiveCollateral :=
    if withBuffer then collateralValue * BORROW_SAFETY_BUFFER_X32 / Q32 else collateralValue
  effectiveCollateral ≥ debt

structure LiquidationResult where
  liquidationValue : Nat
  liquidatorCost : Nat
  reserveCost : Nat
  deriving Repr, DecidableEq

/-- Mirrors `V3Vault._calculateLiquidation` (total Nat version). -/
def calculateLiquidation (debt fullValue collateralValue : Nat) : LiquidationResult :=
  let maxPenaltyValue := debt * (Q32 + MAX_LIQUIDATION_PENALTY_X32) / Q32
  if fullValue ≥ maxPenaltyValue then
    if collateralValue != 0 then
      let startLiquidationValue := debt * fullValue / collateralValue
      let penaltyFractionX96 :=
        Q96 - ((fullValue - maxPenaltyValue) * Q96 / (startLiquidationValue - maxPenaltyValue))
      let penaltyX32 :=
        MIN_LIQUIDATION_PENALTY_X32 +
          (MAX_LIQUIDATION_PENALTY_X32 - MIN_LIQUIDATION_PENALTY_X32) * penaltyFractionX96 / Q96
      let liquidationValue := debt * (Q32 + penaltyX32) / Q32
      { liquidationValue, liquidatorCost := debt, reserveCost := 0 }
    else
      { liquidationValue := maxPenaltyValue, liquidatorCost := debt, reserveCost := 0 }
  else
    let penalty := debt * MAX_LIQUIDATION_PENALTY_X32 / Q32
    let liquidatorCost := if fullValue > penalty then fullValue - penalty else 0
    { liquidationValue := fullValue, liquidatorCost, reserveCost := debt - liquidatorCost }

inductive CheckedLiqError where
  | divByZeroStartSubMax
  | underflowPenaltyFraction
  deriving Repr, DecidableEq

/-- Solidity-exact checked version of `_calculateLiquidation` that explicitly fails on
    any subtraction underflow or division by zero (matching Solidity ^0.8 checked math). -/
def calculateLiquidationChecked (debt fullValue collateralValue : Nat)
    : Except CheckedLiqError LiquidationResult :=
  let maxPenaltyValue := debt * (Q32 + MAX_LIQUIDATION_PENALTY_X32) / Q32
  if fullValue ≥ maxPenaltyValue then
    if collateralValue != 0 then
      let startLiquidationValue := debt * fullValue / collateralValue
      if startLiquidationValue ≤ maxPenaltyValue then
        .error .divByZeroStartSubMax
      else
        let denom := startLiquidationValue - maxPenaltyValue
        let ratio := (fullValue - maxPenaltyValue) * Q96 / denom
        if ratio > Q96 then
          .error .underflowPenaltyFraction
        else
          let penaltyFractionX96 := Q96 - ratio
          let penaltyX32 :=
            MIN_LIQUIDATION_PENALTY_X32 +
              (MAX_LIQUIDATION_PENALTY_X32 - MIN_LIQUIDATION_PENALTY_X32) * penaltyFractionX96 / Q96
          let liquidationValue := debt * (Q32 + penaltyX32) / Q32
          .ok { liquidationValue, liquidatorCost := debt, reserveCost := 0 }
    else
      .ok { liquidationValue := maxPenaltyValue, liquidatorCost := debt, reserveCost := 0 }
  else
    let penalty := debt * MAX_LIQUIDATION_PENALTY_X32 / Q32
    let liquidatorCost := if fullValue > penalty then fullValue - penalty else 0
    .ok { liquidationValue := fullValue, liquidatorCost, reserveCost := debt - liquidatorCost }

structure ReserveLiqResult where
  missing : Nat
  newLendRateX96 : Nat
  deriving Repr, DecidableEq

inductive ReserveLiqError where
  | underflowTotalLentSubMissing
  | divByZeroTotalLent
  deriving Repr, DecidableEq

/-- Solidity-exact checked version of `V3Vault._handleReserveLiquidation`. -/
def handleReserveLiquidationChecked
    (reserveCost balance debtSharesTotal totalSupply debtRateX96 lendRateX96 : Nat)
    : Except ReserveLiqError ReserveLiqResult :=
  let reserves := getReserves balance debtSharesTotal totalSupply debtRateX96 lendRateX96
  if reserveCost > reserves then
    let missing := reserveCost - reserves
    let totalLent := convertToAssetsUp totalSupply lendRateX96
    if totalLent == 0 then
      .error .divByZeroTotalLent
    else if missing > totalLent then
      .error .underflowTotalLentSubMissing
    else
      let newLendRateX96 := (totalLent - missing) * lendRateX96 / totalLent
      .ok { missing, newLendRateX96 }
  else
    .ok { missing := 0, newLendRateX96 := lendRateX96 }

end V3Vault
