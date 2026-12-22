/-
  V3Vault/OracleProofs.lean
  Formal verification of Revert Lend's V3Oracle.sol (src/V3Oracle.sol):
    1. `_requireMaxDifference` exact semantics, positivity guarantee (<100% maxDiff => price > 0),
       and exact multiplicative deviation bounds.
    2. `_getReferencePoolPriceX96` negative-tick TWAP rounding equals exact mathematical floor
       division (`Int.ediv`), satisfying `tick * twapSeconds ≤ delta < (tick + 1) * twapSeconds`.
    3. `_getChainlinkPriceX96` strict positivity for all standard feed decimals (≤ 28, covering
       all 8- and 18-decimal Chainlink feeds).
    4. `getValue` guarantees `feeValue ≤ value` (required by `V3Vault._sendPositionValue`),
       exact self-quoted valuation, and `derivedSqrtPriceX96` precision + `uint160` bound.
    5. `_getFeeGrowthInside` modular `BitVec 256` wraparound soundness across `uint256` overflow.
-/

import V3Vault.Math
import V3Vault.RoundingProofs

namespace V3Vault

def UINT16_MAX : Nat := 65535
def UINT160_MAX : Nat := 1461501637330902918203684832716283019655932542975
def UINT256_MOD : Nat := 115792089237316195423570985008687907853269984665640564039457584007913129639936
def Q48 : Nat := 281474976710656
def Q112 : Nat := 5192296858534827628530496329220096
def Q224 : Nat := 26959946667150639794667015087019630673637144422540572481103610249216

theorem Q48_sq_eq_Q96 : Q48 * Q48 = Q96 := rfl
theorem Q112_mul_Q48_eq : Q112 * Q48 = UINT160_MAX + 1 := rfl
theorem Q112_sq_eq_Q224 : Q112 * Q112 = Q224 := rfl
theorem UINT256_MOD_eq : UINT256_MOD = Q128 * Q128 := rfl

/-! ## Part 1: `_requireMaxDifference` (V3Oracle.sol:124-137) -/

inductive OracleError where
  | priceDifferenceExceeded
  deriving Repr, DecidableEq

/-- Exact model of `V3Oracle._requireMaxDifference(priceX96, verifyPriceX96, maxDifferenceX10000)`. -/
def requireMaxDifference (priceX96 verifyPriceX96 maxDiffX10000 : Nat) : Except OracleError Unit :=
  let diffX10000 :=
    if priceX96 ≥ verifyPriceX96 then
      (priceX96 - verifyPriceX96) * 10000
    else
      (verifyPriceX96 - priceX96) * 10000
  if (verifyPriceX96 == 0 || decide (diffX10000 / verifyPriceX96 > maxDiffX10000)) &&
      decide (maxDiffX10000 < UINT16_MAX) then
    .error .priceDifferenceExceeded
  else
    .ok ()

/-- When `maxDiffX10000 == type(uint16).max (65535)`, the deviation check is disabled and never reverts. -/
theorem requireMaxDiff_disabled_at_max (priceX96 verifyPriceX96 : Nat) :
    requireMaxDifference priceX96 verifyPriceX96 UINT16_MAX = .ok () := by
  unfold requireMaxDifference
  have hlt : ¬ (UINT16_MAX < UINT16_MAX) := Nat.lt_irrefl _
  simp [hlt]

/-- When `maxDiffX10000 < 65535`, `verifyPriceX96 == 0` ALWAYS reverts. -/
theorem requireMaxDiff_rejects_zero_verify (priceX96 maxDiffX10000 : Nat)
    (hactive : maxDiffX10000 < UINT16_MAX) :
    requireMaxDifference priceX96 0 maxDiffX10000 = .error .priceDifferenceExceeded := by
  unfold requireMaxDifference
  simp [hactive]

/--
  EXACT DEVIATION BOUND THEOREM:
  Whenever `_requireMaxDifference` succeeds with `maxDiffX10000 < 65535`, we have:
    1. `0 < verifyPriceX96`
    2. `|priceX96 - verifyPriceX96| * 10000 ≤ maxDiffX10000 * verifyPriceX96 + (verifyPriceX96 - 1)`
    3. In particular, if `maxDiffX10000 < 10000` (< 100%), then `0 < priceX96` is GUARANTEED
       (preventing zero-price division-by-zero downstream!).
-/
theorem requireMaxDiff_sound
    (priceX96 verifyPriceX96 maxDiffX10000 : Nat)
    (hactive : maxDiffX10000 < UINT16_MAX)
    (hok : requireMaxDifference priceX96 verifyPriceX96 maxDiffX10000 = .ok ()) :
    0 < verifyPriceX96 ∧
    (priceX96 ≥ verifyPriceX96 →
      (priceX96 - verifyPriceX96) * 10000 ≤ maxDiffX10000 * verifyPriceX96 + (verifyPriceX96 - 1)) ∧
    (priceX96 < verifyPriceX96 →
      (verifyPriceX96 - priceX96) * 10000 ≤ maxDiffX10000 * verifyPriceX96 + (verifyPriceX96 - 1)) ∧
    (maxDiffX10000 < 10000 → 0 < priceX96) := by
  unfold requireMaxDifference at hok
  dsimp only at hok
  have hact_t : decide (maxDiffX10000 < UINT16_MAX) = true := decide_eq_true hactive
  simp only [hact_t, Bool.and_true] at hok
  by_cases hv0 : verifyPriceX96 = 0
  · simp [hv0] at hok
  · have hv_pos : 0 < verifyPriceX96 := Nat.pos_of_ne_zero hv0
    have hv_beq : (verifyPriceX96 == 0) = false := beq_false_of_ne hv0
    simp only [hv_beq, Bool.false_or] at hok
    have hdiv_le :
        (if priceX96 ≥ verifyPriceX96 then (priceX96 - verifyPriceX96) * 10000
         else (verifyPriceX96 - priceX96) * 10000) / verifyPriceX96 ≤ maxDiffX10000 := by
      by_cases hgt : (if priceX96 ≥ verifyPriceX96 then (priceX96 - verifyPriceX96) * 10000
          else (verifyPriceX96 - priceX96) * 10000) / verifyPriceX96 > maxDiffX10000
      · have hgt' : decide ((if priceX96 ≥ verifyPriceX96 then (priceX96 - verifyPriceX96) * 10000
            else (verifyPriceX96 - priceX96) * 10000) / verifyPriceX96 > maxDiffX10000) = true :=
          decide_eq_true hgt
        simp [hgt'] at hok
      · omega
    rw [Nat.div_le_iff_le_mul_add_pred hv_pos, Nat.mul_comm verifyPriceX96 maxDiffX10000] at hdiv_le
    refine ⟨hv_pos, ?_, ?_, ?_⟩
    · intro hge
      simp only [hge, ↓reduceIte] at hdiv_le
      exact hdiv_le
    · intro hlt
      have hnge : ¬ (priceX96 ≥ verifyPriceX96) := by omega
      simp only [hnge, ↓reduceIte] at hdiv_le
      exact hdiv_le
    · intro hlt10k
      by_cases hp0 : priceX96 = 0
      · subst hp0
        exfalso
        have hnge : ¬ (0 ≥ verifyPriceX96) := by omega
        simp only [hnge, ↓reduceIte, Nat.sub_zero] at hdiv_le
        have h1 : (maxDiffX10000 + 1) * verifyPriceX96 ≤ 10000 * verifyPriceX96 :=
          Nat.mul_le_mul_right verifyPriceX96 (by omega)
        rw [Nat.add_mul, Nat.one_mul, Nat.mul_comm 10000 verifyPriceX96] at h1
        omega
      · omega

/-! ## Part 2: TWAP Negative-Tick Rounding (`V3Oracle.sol:384-390`) -/

/-- Exact model of Solidity's TWAP tick calculation in `V3Oracle._getReferencePoolPriceX96`:
      `int24 tick = int24(delta / twapSeconds);`
      `if (delta < 0 && delta % twapSeconds != 0) tick--;`
    (Solidity `/` and `%` on signed ints are truncation-toward-zero `Int.tdiv` and `Int.tmod`.) -/
def solidityTwapTick (delta : Int) (twapSeconds : Nat) : Int :=
  let d : Int := (twapSeconds : Int)
  let q := Int.tdiv delta d
  if delta < 0 && Int.tmod delta d != 0 then q - 1 else q

/--
  EXACT FLOOR-DIVISION THEOREM (`V3Oracle._getReferencePoolPriceX96`):
  For ALL `delta : Int` (positive, zero, or negative) and ALL `twapSeconds > 0`,
  Solidity's negative-remainder decrement produces the EXACT mathematical floor division
  `Int.ediv delta twapSeconds`, satisfying:
      `tick * twapSeconds ≤ delta < (tick + 1) * twapSeconds`.
-/
theorem solidityTwapTick_eq_ediv (delta : Int) (twapSeconds : Nat) (ht : 0 < twapSeconds) :
    solidityTwapTick delta twapSeconds = delta / (twapSeconds : Int) := by
  unfold solidityTwapTick
  dsimp only
  have hpos : (0 : Int) < (twapSeconds : Int) := by omega
  have hsign : ((twapSeconds : Int)).sign = 1 := by
    cases twapSeconds with
    | zero => omega
    | succ k => rfl
  have hdvd_iff : (twapSeconds : Int) ∣ delta ↔ Int.tmod delta (twapSeconds : Int) = 0 := by
    constructor
    · rintro ⟨k, hk⟩
      have h1 := Int.mul_tdiv_add_tmod delta (twapSeconds : Int)
      have h2 : Int.tdiv ((twapSeconds : Int) * k) (twapSeconds : Int) = k :=
        Int.mul_tdiv_cancel_left k (by omega)
      rw [hk] at h1 ⊢
      rw [h2] at h1
      omega
    · intro h0
      have h1 := Int.mul_tdiv_add_tmod delta (twapSeconds : Int)
      rw [h0, Int.add_zero] at h1
      exact ⟨Int.tdiv delta (twapSeconds : Int), h1.symm⟩
  rw [Int.tdiv_eq_ediv, hsign]
  by_cases hneg : delta < 0
  · have hnotge : ¬ (0 ≤ delta) := by omega
    by_cases hrem0 : Int.tmod delta (twapSeconds : Int) = 0
    · have hdvd : (twapSeconds : Int) ∣ delta := hdvd_iff.mpr hrem0
      simp [hneg, hrem0, hdvd]
    · have hndvd : ¬ ((twapSeconds : Int) ∣ delta) := fun h => hrem0 (hdvd_iff.mp h)
      have hbne : (Int.tmod delta (twapSeconds : Int) != 0) = true := bne_iff_ne.mpr hrem0
      have hlt_t : decide (delta < 0) = true := decide_eq_true hneg
      simp only [hlt_t, hbne, Bool.and_self, ↓reduceIte, hnotge, hndvd, or_self]
      omega
  · have hge : 0 ≤ delta := by omega
    have hlt_f : decide (delta < 0) = false := decide_eq_false hneg
    simp [hlt_f, hge]

theorem solidityTwapTick_bounds (delta : Int) (twapSeconds : Nat) (ht : 0 < twapSeconds) :
    solidityTwapTick delta twapSeconds * (twapSeconds : Int) ≤ delta ∧
    delta < (solidityTwapTick delta twapSeconds + 1) * (twapSeconds : Int) := by
  rw [solidityTwapTick_eq_ediv delta twapSeconds ht]
  have hpos : (0 : Int) < (twapSeconds : Int) := by omega
  have hne : (twapSeconds : Int) ≠ 0 := by omega
  have hediv := Int.mul_ediv_add_emod delta (twapSeconds : Int)
  have hlo : 0 ≤ delta % (twapSeconds : Int) := Int.emod_nonneg delta hne
  have hhi : delta % (twapSeconds : Int) < (twapSeconds : Int) := Int.emod_lt_of_pos delta hpos
  rw [Int.add_mul, Int.one_mul, Int.mul_comm _ (twapSeconds : Int)]
  omega

/-! ## Part 3: Chainlink Scaling Positivity (`V3Oracle.sol:299-369`) -/

/-- Mirrors `V3Oracle._getChainlinkPriceX96` formula: `answer * Q96 / 10^feedDecimals`. -/
def chainlinkPriceX96 (answer feedDecimals : Nat) : Nat :=
  answer * Q96 / (10 ^ feedDecimals)

/-- For ANY positive Chainlink answer (`answer ≥ 1`) and ANY `feedDecimals ≤ 28`
    (covering all 8-decimal and 18-decimal Chainlink feeds!), `chainlinkPriceX96 > 0`. -/
theorem chainlinkPriceX96_pos_of_std_decimals
    (answer feedDecimals : Nat) (ha : 0 < answer) (hdec : feedDecimals ≤ 28) :
    0 < chainlinkPriceX96 answer feedDecimals := by
  unfold chainlinkPriceX96
  have hpow : 10 ^ feedDecimals ≤ 10 ^ 28 := Nat.pow_le_pow_right (by omega) hdec
  have h28_le_Q96 : 10 ^ 28 ≤ Q96 := by decide
  have hden_le : 10 ^ feedDecimals ≤ Q96 := Nat.le_trans hpow h28_le_Q96
  have hden_pos : 0 < 10 ^ feedDecimals := Nat.pow_pos (by omega)
  have hle_num : 10 ^ feedDecimals ≤ answer * Q96 := by
    calc 10 ^ feedDecimals ≤ Q96 := hden_le
      _ = 1 * Q96 := (Nat.one_mul Q96).symm
      _ ≤ answer * Q96 := Nat.mul_le_mul_right Q96 ha
  exact Nat.div_pos hle_num hden_pos

/-! ## Part 4: `V3Oracle.getValue` & `derivedSqrtPriceX96` Properties (`V3Oracle.sol:117-120, 447-454`) -/

structure OracleValueResult where
  value : Nat
  feeValue : Nat
  price0OutX96 : Nat
  price1OutX96 : Nat
  deriving Repr, DecidableEq

/-- Mirrors `V3Oracle.getValue` final output equations (V3Oracle.sol:117-120). -/
def computeOracleValue
    (price0X96 price1X96 priceTokenX96 amount0 amount1 fees0 fees1 : Nat) : OracleValueResult :=
  { value := (price0X96 * (amount0 + fees0) + price1X96 * (amount1 + fees1)) / priceTokenX96
    feeValue := (price0X96 * fees0 + price1X96 * fees1) / priceTokenX96
    price0OutX96 := price0X96 * Q96 / priceTokenX96
    price1OutX96 := price1X96 * Q96 / priceTokenX96 }

/--
  FUNDAMENTAL ORACLE INVARIANT:
  `feeValue ≤ value` ALWAYS holds for all prices, amounts, and fees!
  (This is the exact precondition `V3Vault._sendPositionValue` requires so `fullValue - feeValue`
  never underflows when computing the liquidity fraction to remove.)
-/
theorem oracle_feeValue_le_value
    (price0X96 price1X96 priceTokenX96 amount0 amount1 fees0 fees1 : Nat) :
    (computeOracleValue price0X96 price1X96 priceTokenX96 amount0 amount1 fees0 fees1).feeValue ≤
    (computeOracleValue price0X96 price1X96 priceTokenX96 amount0 amount1 fees0 fees1).value := by
  unfold computeOracleValue
  apply Nat.div_le_div_right
  have h0 : price0X96 * fees0 ≤ price0X96 * (amount0 + fees0) :=
    Nat.mul_le_mul_left price0X96 (Nat.le_add_left fees0 amount0)
  have h1 : price1X96 * fees1 ≤ price1X96 * (amount1 + fees1) :=
    Nat.mul_le_mul_left price1X96 (Nat.le_add_left fees1 amount1)
  exact Nat.add_le_add h0 h1

/-- Self-quoted single-token valuation is exact: quoting `(amount0, 0)` with `(fees0, 0)` in `token0`
    (`priceTokenX96 = price0X96 > 0`) yields `value = amount0 + fees0`, `feeValue = fees0`, `price0Out = Q96`. -/
theorem oracle_self_quoted_exact
    (price0X96 price1X96 amount0 fees0 : Nat) (hp0 : 0 < price0X96) :
    let r := computeOracleValue price0X96 price1X96 price0X96 amount0 0 fees0 0
    r.value = amount0 + fees0 ∧ r.feeValue = fees0 ∧ r.price0OutX96 = Q96 := by
  unfold computeOracleValue
  dsimp only
  simp only [Nat.add_zero, Nat.mul_zero, Nat.mul_div_cancel_left _ hp0]
  exact ⟨trivial, trivial, trivial⟩

/-- Mirrors `V3Oracle._populatePrices` line 454: `derivedSqrtPriceX96 = Math.sqrt(derivedPoolPriceX96) * 2^48`. -/
def derivedSqrtPriceX96 (derivedPoolPriceX96 : Nat) : Nat :=
  Nat.sqrt derivedPoolPriceX96 * Q48

/-- Squaring `derivedSqrtPriceX96` and dividing by `Q96` never exceeds `derivedPoolPriceX96`,
    and `derivedSqrtPriceX96 ≤ UINT160_MAX` whenever `derivedPoolPriceX96 < Q224`. -/
theorem derivedSqrtPriceX96_props (p : Nat) :
    derivedSqrtPriceX96 p * derivedSqrtPriceX96 p / Q96 ≤ p ∧
    (p < Q224 → derivedSqrtPriceX96 p ≤ UINT160_MAX) := by
  unfold derivedSqrtPriceX96
  constructor
  · have hrearr : (Nat.sqrt p * Q48) * (Nat.sqrt p * Q48) = (Nat.sqrt p * Nat.sqrt p) * Q96 := by
      calc (Nat.sqrt p * Q48) * (Nat.sqrt p * Q48)
          = (Nat.sqrt p * Nat.sqrt p) * (Q48 * Q48) := by
              rw [Nat.mul_assoc, Nat.mul_left_comm Q48 (Nat.sqrt p) Q48, ← Nat.mul_assoc]
        _ = (Nat.sqrt p * Nat.sqrt p) * Q96 := by rw [Q48_sq_eq_Q96]
    rw [hrearr, Nat.mul_div_cancel _ Q96_pos]
    exact Nat.sqrt_le p
  · intro hlt
    have hsqrt_lt : Nat.sqrt p < Q112 := by
      by_cases hge : Q112 ≤ Nat.sqrt p
      · exfalso
        have hsq : Q224 ≤ Nat.sqrt p * Nat.sqrt p := by
          rw [← Q112_sq_eq_Q224]
          exact Nat.mul_le_mul hge hge
        have hle : Nat.sqrt p * Nat.sqrt p ≤ p := Nat.sqrt_le p
        omega
      · omega
    have hmul : Nat.sqrt p * Q48 < Q112 * Q48 :=
      Nat.mul_lt_mul_of_pos_right hsqrt_lt (by decide : 0 < Q48)
    rw [Q112_mul_Q48_eq] at hmul
    omega

/-! ## Part 5: Uniswap V3 `unchecked` `uint256` Fee-Growth Wraparound (`V3Oracle.sol:489-519`) -/

/-- Exact 256-bit modular model of `V3Oracle._getFeeGrowthInside` (in-range branch). -/
def feeGrowthInsideInRange (global lowerOut upperOut : BitVec 256) : BitVec 256 :=
  global - lowerOut - upperOut

/--
  WRAPAROUND SOUNDNESS THEOREM (`V3Oracle._getFeeGrowthInside` + `_getUncollectedFees`):
  Even when `feeGrowthGlobal` wraps past `2^256 - 1` (using Solidity `unchecked` subtraction),
  while the position remains in-range (`tickLower ≤ tick < tickUpper`), advancing `feeGrowthGlobal`
  by `delta : BitVec 256` changes `feeGrowthInside` by EXACTLY `delta` modulo `2^256`!
  (Proved purely algebraically via `grind` with standard Lean axioms only — no `ofReduceBool`!)
-/
theorem feeGrowthInside_inRange_wraparound_exact
    (global lowerOut upperOut delta : BitVec 256) :
    feeGrowthInsideInRange (global + delta) lowerOut upperOut -
      feeGrowthInsideInRange global lowerOut upperOut = delta := by
  unfold feeGrowthInsideInRange
  grind

end V3Vault
