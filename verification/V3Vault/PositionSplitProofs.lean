/-
  V3Vault/PositionSplitProofs.lean
  Formal verification of liquidation collateral-splitting logic:
    - V3Vault._sendPositionValue (src/V3Vault.sol:1121-1168)

  Proves:
    V3Vault._sendPositionValue NEVER divides by zero and NEVER overflows SafeCast.toUint128
    on any valid liquidation (`0 < liquidationValue ≤ fullValue`, `feeValue ≤ fullValue`).
-/

import V3Vault.Math
import V3Vault.RoundingProofs

namespace V3Vault

/-- Exact `type(uint128).max = 2^128 - 1` as a GMP literal. -/
def UINT128_MAX : Nat := 340282366920938463463374607431768211455

theorem UINT128_MAX_eq : UINT128_MAX = Q128 - 1 := rfl

/-! ## Shared Division Bound Helper -/

private theorem mul_div_le_of_le_denom {a b c : Nat} (hb : 0 < b) (hab : a ≤ b) :
    a * c / b ≤ c := by
  rw [Nat.div_le_iff_le_mul_add_pred hb]
  exact Nat.le_trans (Nat.mul_le_mul_right c hab) (Nat.le_add_right _ _)

/-! ## Part 1: V3Vault._sendPositionValue (V3Vault.sol:1121-1168) -/

structure V3SendParams where
  liquidityOut : Nat
  fees0Out : Nat
  fees1Out : Nat
  deriving Repr, DecidableEq

inductive SendPositionError where
  | divByZeroFeeValue
  | divByZeroFullSubFee
  | overflowUint128
  deriving Repr, DecidableEq

/-- Solidity-exact checked model of `V3Vault._sendPositionValue` parameter computation. -/
def v3SendPositionParamsChecked
    (liquidationValue fullValue feeValue posLiquidity posFees0 posFees1 : Nat)
    : Except SendPositionError V3SendParams :=
  if liquidationValue == fullValue then
    .ok { liquidityOut := posLiquidity, fees0Out := UINT128_MAX, fees1Out := UINT128_MAX }
  else if liquidationValue ≤ feeValue then
    if feeValue == 0 then
      .error .divByZeroFeeValue
    else
      let f0 := liquidationValue * posFees0 / feeValue
      let f1 := liquidationValue * posFees1 / feeValue
      if f0 > UINT128_MAX || f1 > UINT128_MAX then
        .error .overflowUint128
      else
        .ok { liquidityOut := 0, fees0Out := f0, fees1Out := f1 }
  else
    if fullValue ≤ feeValue then
      .error .divByZeroFullSubFee
    else
      let liq := (liquidationValue - feeValue) * posLiquidity / (fullValue - feeValue)
      if liq > UINT128_MAX then
        .error .overflowUint128
      else
        .ok { liquidityOut := liq, fees0Out := UINT128_MAX, fees1Out := UINT128_MAX }

/--
  SAFETY THEOREM (`V3Vault._sendPositionValue`):
  For ANY valid liquidation with `0 < liquidationValue ≤ fullValue`, `feeValue ≤ fullValue`,
  and uint128-bounded position values (`posLiquidity, posFees0, posFees1 ≤ UINT128_MAX`):
    1. `_sendPositionValue` NEVER divides by zero and NEVER overflows `SafeCast.toUint128`.
    2. Output `liquidityOut ≤ posLiquidity`.
    3. In the partial-fee branch (`liquidationValue < fullValue ∧ liquidationValue ≤ feeValue`),
       `fees0Out ≤ posFees0` and `fees1Out ≤ posFees1`.
-/
theorem v3_sendPositionValue_never_reverts
    (liquidationValue fullValue feeValue posLiquidity posFees0 posFees1 : Nat)
    (hlv_pos : 0 < liquidationValue)
    (hlv_le : liquidationValue ≤ fullValue)
    (hliq_u128 : posLiquidity ≤ UINT128_MAX)
    (hf0_u128 : posFees0 ≤ UINT128_MAX)
    (hf1_u128 : posFees1 ≤ UINT128_MAX) :
    ∃ out,
      v3SendPositionParamsChecked liquidationValue fullValue feeValue posLiquidity posFees0 posFees1 = .ok out ∧
      out.liquidityOut ≤ posLiquidity ∧
      (liquidationValue < fullValue → liquidationValue ≤ feeValue →
        out.fees0Out ≤ posFees0 ∧ out.fees1Out ≤ posFees1) := by
  rw [v3SendPositionParamsChecked.eq_def]
  by_cases heq : liquidationValue = fullValue
  · have hbeq : (liquidationValue == fullValue) = true := beq_iff_eq.mpr heq
    rw [hbeq, ite_eq_left_iff.mpr (by intro h; exact absurd rfl h)]
    refine ⟨_, rfl, Nat.le_refl _, ?_⟩
    intro hlt; omega
  · have hbeq : (liquidationValue == fullValue) = false := beq_false_of_ne heq
    rw [hbeq, ite_eq_right_iff.mpr (by intro h; exact absurd h Bool.false_ne_true)]
    by_cases hfee : liquidationValue ≤ feeValue
    · rw [ite_eq_left_iff.mpr (by intro h; exact absurd hfee h)]
      have hfee_pos : 0 < feeValue := by omega
      have hfee_ne : feeValue ≠ 0 := by omega
      have hfee_beq : (feeValue == 0) = false := beq_false_of_ne hfee_ne
      rw [hfee_beq, ite_eq_right_iff.mpr (by intro h; exact absurd h Bool.false_ne_true)]
      have hf0_le : liquidationValue * posFees0 / feeValue ≤ posFees0 :=
        mul_div_le_of_le_denom hfee_pos hfee
      have hf1_le : liquidationValue * posFees1 / feeValue ≤ posFees1 :=
        mul_div_le_of_le_denom hfee_pos hfee
      have hf0_ok : ¬ (liquidationValue * posFees0 / feeValue > UINT128_MAX) :=
        Nat.not_lt.mpr (Nat.le_trans hf0_le hf0_u128)
      have hf1_ok : ¬ (liquidationValue * posFees1 / feeValue > UINT128_MAX) :=
        Nat.not_lt.mpr (Nat.le_trans hf1_le hf1_u128)
      have hor_f : (decide (liquidationValue * posFees0 / feeValue > UINT128_MAX) ||
          decide (liquidationValue * posFees1 / feeValue > UINT128_MAX)) = false := by
        simp [hf0_ok, hf1_ok]
      dsimp only
      rw [hor_f, ite_eq_right_iff.mpr (by intro h; exact absurd h Bool.false_ne_true)]
      exact ⟨_, rfl, Nat.zero_le _, fun _ _ => ⟨hf0_le, hf1_le⟩⟩
    · rw [ite_eq_right_iff.mpr (by intro h; exact absurd h hfee)]
      have hsub_pos : 0 < fullValue - feeValue := by omega
      have hnotle : ¬ (fullValue ≤ feeValue) := by omega
      rw [ite_eq_right_iff.mpr (by intro h; exact absurd h hnotle)]
      have hnum_le : liquidationValue - feeValue ≤ fullValue - feeValue := by omega
      have hliq_le : (liquidationValue - feeValue) * posLiquidity / (fullValue - feeValue) ≤ posLiquidity :=
        mul_div_le_of_le_denom hsub_pos hnum_le
      have hliq_ok : ¬ ((liquidationValue - feeValue) * posLiquidity / (fullValue - feeValue) > UINT128_MAX) :=
        Nat.not_lt.mpr (Nat.le_trans hliq_le hliq_u128)
      dsimp only
      rw [ite_eq_right_iff.mpr (by intro h; exact absurd h hliq_ok)]
      refine ⟨_, rfl, hliq_le, ?_⟩
      intro _ hle; exact absurd hle hfee

end V3Vault
