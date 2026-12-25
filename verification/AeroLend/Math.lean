/-
  AeroLend/Math.lean
  Exact fixed-point constants and arithmetic models for Revert Lend's Base Aero
  deployment (`revert-finance/lend` branch `aero` @ `2ab73c8`):
    - Swapper._calculateAmountOutMin (2-branch full-precision spot quote)
    - V3Oracle._sumMulDiv (exact two-term mulDiv with mulmod remainder carry)
    - CompoundOutcome.check (0.5% or 1-unit leftover utilization guard)
    - VaultLib.handleReserveLiquidation (with mid-day daily debt cap rescaling)
    - Core mulDivDown / mulDivUp and Q-constants
-/

namespace AeroLend

/-! ## Exact Fixed-Point Constants (GMP Literals Verified by `rfl`) -/

def Q32 : Nat := 4294967296
def Q64 : Nat := 18446744073709551616
def Q96 : Nat := 79228162514264337593543950336
def Q128 : Nat := 340282366920938463463374607431768211456
def Q192 : Nat := 6277101735386680763835789423207666416102355444464034512896
def UINT64_MAX : Nat := 18446744073709551615
def UINT128_MAX : Nat := 340282366920938463463374607431768211455
def UINT160_MAX : Nat := 1461501637330902918203684832716283019655932542975
def UINT256_MOD : Nat := 115792089237316195423570985008687907853269984665640564039457584007913129639936
def POW2_255 : Nat := 57896044618658097711785492504343953926634992332820282019728792003956564819968
def MIN_SQRT_RATIO : Nat := 4295128739
def MAX_SQRT_RATIO : Nat := 1461446703485210103287273052203988822378723970342

def MAX_REWARD_X64 : Nat := 1844674407370955161          -- floor(Q64 / 10)
def DEFAULT_REWARD_X64 : Nat := 922337203685477580       -- floor(Q64 / 20)
def REWARD_MAX_PRICE_DIFF_X64 : Nat := 368934881474191032 -- floor(Q64 / 50)
def BORROW_SAFETY_BUFFER_X32 : Nat := 4080218931         -- floor(Q32 * 95 / 100)
def MAX_DAILY_DEBT_INCREASE_X32 : Nat := 429496729       -- floor(Q32 / 10)

theorem Q32_pos : 0 < Q32 := by decide
theorem Q64_pos : 0 < Q64 := by decide
theorem Q96_pos : 0 < Q96 := by decide
theorem Q128_pos : 0 < Q128 := by decide
theorem Q192_pos : 0 < Q192 := by decide
theorem Q192_eq_Q96_sq : Q192 = Q96 * Q96 := rfl
theorem Q192_eq_Q64_Q128 : Q192 = Q64 * Q128 := rfl
theorem UINT128_MAX_eq : UINT128_MAX = Q128 - 1 := rfl
theorem UINT64_MAX_eq : UINT64_MAX = Q64 - 1 := rfl
theorem UINT256_MOD_eq_2_POW255 : UINT256_MOD = 2 * POW2_255 := rfl
theorem MAX_REWARD_X64_eq : MAX_REWARD_X64 = Q64 / 10 := rfl
theorem DEFAULT_REWARD_X64_eq : DEFAULT_REWARD_X64 = Q64 / 20 := rfl
theorem REWARD_MAX_PRICE_DIFF_X64_eq : REWARD_MAX_PRICE_DIFF_X64 = Q64 / 50 := rfl

/-! ## OpenZeppelin `Math.mulDiv` (Floor & Ceil) -/

def mulDivDown (x y d : Nat) : Nat := (x * y) / d

def mulDivUp (x y d : Nat) : Nat :=
  let q := (x * y) / d
  if (x * y) % d == 0 then q else q + 1

def convertToAssetsDown (shares rateX96 : Nat) : Nat := mulDivDown shares rateX96 Q96
def convertToAssetsUp (shares rateX96 : Nat) : Nat := mulDivUp shares rateX96 Q96
def convertToSharesDown (assets rateX96 : Nat) : Nat := mulDivDown assets Q96 rateX96
def convertToSharesUp (assets rateX96 : Nat) : Nat := mulDivUp assets Q96 rateX96

theorem mulDivDown_le_mulDivUp (x y d : Nat) : mulDivDown x y d ≤ mulDivUp x y d := by
  unfold mulDivDown mulDivUp
  dsimp only
  split <;> omega

theorem mulDivDown_mul_le (x y d : Nat) : mulDivDown x y d * d ≤ x * y := by
  unfold mulDivDown
  rw [Nat.mul_comm]
  exact Nat.mul_div_le (x * y) d

theorem mulDivDown_mono_left {x1 x2 y d : Nat} (h : x1 ≤ x2) :
    mulDivDown x1 y d ≤ mulDivDown x2 y d :=
  Nat.div_le_div_right (Nat.mul_le_mul_right y h)

theorem mulDivDown_mono_mid {x y1 y2 d : Nat} (h : y1 ≤ y2) :
    mulDivDown x y1 d ≤ mulDivDown x y2 d :=
  Nat.div_le_div_right (Nat.mul_le_mul_left x h)

/-! ## `CompoundOutcome.check` (`src/utils/CompoundOutcome.sol`) -/

/-- Exact model of `CompoundOutcome.check(available, used)`. -/
def compoundOutcomeCheck (available used : Nat) : Except String Unit :=
  if used > available then
    .error "underflow"
  else
    let leftover := available - used
    if leftover > 1 && leftover > available / 200 then
      .error "ExcessiveCompoundLeftover"
    else
      .ok ()

/-- `CompoundOutcome.check` ALWAYS succeeds when `leftover ≤ 1` (single-unit rounding dust)
    or when `leftover ≤ available / 200` (≤ 0.5% leftover). -/
theorem compoundOutcomeCheck_ok_iff (available used : Nat) (hle : used ≤ available) :
    compoundOutcomeCheck available used = .ok () ↔
      (available - used ≤ 1 ∨ available - used ≤ available / 200) := by
  unfold compoundOutcomeCheck
  have hng : ¬ (used > available) := by omega
  simp only [hng, ↓reduceIte]
  by_cases h1 : available - used > 1
  · by_cases h2 : available - used > available / 200
    · simp [h1, h2]; omega
    · simp [h1, h2]; omega
  · simp [h1]; omega

/-! ## `Swapper._calculateAmountOutMin` (`src/utils/Swapper.sol:202-222`) -/

/-- Exact Solidity model of Aero's 2-branch `Swapper._calculateAmountOutMin`
    (with checked `uint256` return bounds matching `FullMath.mulDiv`). -/
def aeroCalculateAmountOutMin
    (swap0For1 : Bool) (amountIn sqrtPriceX96 maxPriceDiffX64 : Nat) : Except String Nat :=
  if maxPriceDiffX64 > Q64 then
    .error "underflow_maxDiff"
  else if sqrtPriceX96 == 0 then
    .error "div_by_zero"
  else
    let spotOut :=
      if sqrtPriceX96 ≤ UINT128_MAX then
        let ratioX192 := sqrtPriceX96 * sqrtPriceX96
        if swap0For1 then
          mulDivDown amountIn ratioX192 Q192
        else
          mulDivDown amountIn Q192 ratioX192
      else
        let ratioX128 := mulDivDown sqrtPriceX96 sqrtPriceX96 Q64
        if swap0For1 then
          mulDivDown amountIn ratioX128 Q128
        else
          mulDivDown amountIn Q128 ratioX128
    if spotOut ≥ UINT256_MOD then
      .error "mulDiv_overflow"
    else
      .ok (mulDivDown spotOut (Q64 - maxPriceDiffX64) Q64)

/-! ## `V3Oracle._sumMulDiv` (`src/V3Oracle.sol:535-545`) -/

/-- Exact Solidity-checked model of `V3Oracle._sumMulDiv(a, b, c, d, denom)`. -/
def sumMulDivChecked (a b c d denom : Nat) : Except String Nat :=
  if denom == 0 then
    .error "div_by_zero"
  else
    let q1 := mulDivDown a b denom
    let q2 := mulDivDown c d denom
    if q1 ≥ UINT256_MOD || q2 ≥ UINT256_MOD then
      .error "mulDiv_overflow"
    else
      let r1 := (a * b) % denom
      let r2 := (c * d) % denom
      if r1 + r2 ≥ UINT256_MOD then
        .error "rem_add_overflow"
      else
        let res := q1 + q2 + (r1 + r2) / denom
        if res ≥ UINT256_MOD then .error "sum_overflow" else .ok res

/-! ## `VaultLib.handleReserveLiquidation` (`src/utils/VaultLib.sol:117-166`) -/

def dailyIncreaseLimit (effectiveTotalSupply lendRateX96 minLimit limitFactorX32 : Nat) : Nat :=
  let limit := convertToAssetsUp effectiveTotalSupply lendRateX96 * limitFactorX32 / Q32
  if minLimit > limit then minLimit else limit

structure ReserveLiqInput where
  reserveCost : Nat
  reserves : Nat
  totalSupply : Nat
  effectiveTotalSupply : Nat
  lendExchangeRateX96 : Nat
  dailyDebtIncreaseLimitMin : Nat
  maxDailyDebtIncreaseX32 : Nat
  dailyDebtIncreaseLimitLeft : Nat
  resetToday : Bool
  deriving Repr, DecidableEq

structure ReserveLiqOutput where
  missing : Nat
  newLendExchangeRateX96 : Nat
  newDailyDebtIncreaseLimitLeft : Nat
  deriving Repr, DecidableEq

/-- Exact model of `VaultLib.handleReserveLiquidation`. -/
def handleReserveLiquidationAero (inp : ReserveLiqInput) : ReserveLiqOutput :=
  if inp.reserveCost > inp.reserves then
    let missing := inp.reserveCost - inp.reserves
    let totalLent := convertToAssetsUp inp.totalSupply inp.lendExchangeRateX96
    let preCap := dailyIncreaseLimit inp.effectiveTotalSupply inp.lendExchangeRateX96
      inp.dailyDebtIncreaseLimitMin inp.maxDailyDebtIncreaseX32
    let newRate := (totalLent - missing) * inp.lendExchangeRateX96 / totalLent
    let postCap := dailyIncreaseLimit inp.effectiveTotalSupply newRate
      inp.dailyDebtIncreaseLimitMin inp.maxDailyDebtIncreaseX32
    let newLeft :=
      if inp.resetToday && postCap < preCap then
        let capReduction := preCap - postCap
        if capReduction ≥ inp.dailyDebtIncreaseLimitLeft then 0
        else inp.dailyDebtIncreaseLimitLeft - capReduction
      else
        inp.dailyDebtIncreaseLimitLeft
    { missing := missing, newLendExchangeRateX96 := newRate, newDailyDebtIncreaseLimitLeft := newLeft }
  else
    { missing := 0, newLendExchangeRateX96 := inp.lendExchangeRateX96,
      newDailyDebtIncreaseLimitLeft := inp.dailyDebtIncreaseLimitLeft }

end AeroLend
