/-
  V3Vault/LiquidationProofs.lean
  Formal proofs for V3Vault._calculateLiquidation and
  V3Vault._handleReserveLiquidation (V3Vault.sol:1176-1239).
-/

import V3Vault.Math
import V3Vault.RoundingProofs

namespace V3Vault

/-! ## Helper Lemmas for `_calculateLiquidation` -/

private theorem min_le_max_penalty : MIN_LIQUIDATION_PENALTY_X32 ≤ MAX_LIQUIDATION_PENALTY_X32 := by
  decide

/-- Generic helper: `a * c / b ≤ c` whenever `a ≤ b` and `0 < b`. -/
private theorem mul_div_le_right_of_le {a b c : Nat} (hb : 0 < b) (hab : a ≤ b) :
    a * c / b ≤ c := by
  rw [Nat.div_le_iff_le_mul_add_pred hb]
  exact Nat.le_trans (Nat.mul_le_mul_right c hab) (Nat.le_add_right _ _)

/-- Generic helper: `c * a / b ≤ c` whenever `a ≤ b` and `0 < b`. -/
private theorem mul_div_le_left_of_le {a b c : Nat} (hb : 0 < b) (hab : a ≤ b) :
    c * a / b ≤ c := by
  rw [Nat.mul_comm c a]
  exact mul_div_le_right_of_le hb hab

/-! ## Branch Evaluation Lemmas (avoiding nested-if projection reduction) -/

theorem calculateLiquidation_of_lt {debt fullValue collateralValue : Nat}
    (hlt : ¬ (fullValue ≥ debt * (Q32 + MAX_LIQUIDATION_PENALTY_X32) / Q32)) :
    calculateLiquidation debt fullValue collateralValue =
      let penalty := debt * MAX_LIQUIDATION_PENALTY_X32 / Q32
      let liquidatorCost := if fullValue > penalty then fullValue - penalty else 0
      { liquidationValue := fullValue, liquidatorCost, reserveCost := debt - liquidatorCost } := by
  rw [calculateLiquidation.eq_def]
  simp only [hlt, ↓reduceIte]

theorem calculateLiquidation_of_ge_zero {debt fullValue : Nat}
    (hge : fullValue ≥ debt * (Q32 + MAX_LIQUIDATION_PENALTY_X32) / Q32) :
    calculateLiquidation debt fullValue 0 =
      { liquidationValue := debt * (Q32 + MAX_LIQUIDATION_PENALTY_X32) / Q32
        liquidatorCost := debt
        reserveCost := 0 } := by
  rw [calculateLiquidation.eq_def]
  simp only [hge, ↓reduceIte, bne_self_eq_false, Bool.false_eq_true]

theorem calculateLiquidation_of_ge_ne {debt fullValue collateralValue : Nat}
    (hge : fullValue ≥ debt * (Q32 + MAX_LIQUIDATION_PENALTY_X32) / Q32)
    (hne : collateralValue ≠ 0) :
    calculateLiquidation debt fullValue collateralValue =
      let maxPenaltyValue := debt * (Q32 + MAX_LIQUIDATION_PENALTY_X32) / Q32
      let startLiquidationValue := debt * fullValue / collateralValue
      let penaltyFractionX96 :=
        Q96 - ((fullValue - maxPenaltyValue) * Q96 / (startLiquidationValue - maxPenaltyValue))
      let penaltyX32 :=
        MIN_LIQUIDATION_PENALTY_X32 +
          (MAX_LIQUIDATION_PENALTY_X32 - MIN_LIQUIDATION_PENALTY_X32) * penaltyFractionX96 / Q96
      { liquidationValue := debt * (Q32 + penaltyX32) / Q32
        liquidatorCost := debt
        reserveCost := 0 } := by
  rw [calculateLiquidation.eq_def]
  have hbne : (collateralValue != 0) = true := by simp [bne_iff_ne, hne]
  simp only [hge, ↓reduceIte, hbne]

/-- For any unhealthy loan (`collateralValue < debt`) with `collateralFactorX32 < Q32`
    and `collateralValue > 0`, `startLiquidationValue = debt * fullValue / collateralValue`
    is STRICTLY greater than `fullValue`. -/
theorem startLiquidationValue_gt_fullValue
    (debt fullValue cfX32 : Nat)
    (hcf : cfX32 < Q32)
    (hcv_pos : 0 < calcCollateralValue fullValue cfX32)
    (hunhealthy : calcCollateralValue fullValue cfX32 < debt) :
    fullValue < debt * fullValue / calcCollateralValue fullValue cfX32 := by
  have hcv_le_fv : calcCollateralValue fullValue cfX32 ≤ fullValue := by
    unfold calcCollateralValue mulDivDown
    exact mul_div_le_left_of_le Q32_pos (Nat.le_of_lt hcf)
  rw [Nat.lt_iff_add_one_le, Nat.le_div_iff_mul_le hcv_pos]
  have hstep1 : (fullValue + 1) * calcCollateralValue fullValue cfX32 ≤
      (calcCollateralValue fullValue cfX32 + 1) * fullValue := by
    rw [Nat.add_mul, Nat.one_mul, Nat.add_mul, Nat.one_mul, Nat.mul_comm fullValue]
    exact Nat.add_le_add_left hcv_le_fv _
  have hstep2 : (calcCollateralValue fullValue cfX32 + 1) * fullValue ≤ debt * fullValue :=
    Nat.mul_le_mul_right fullValue (Nat.succ_le_of_lt hunhealthy)
  exact Nat.le_trans hstep1 hstep2

/-! ## Theorem 1: `_calculateLiquidation` NEVER Reverts on Any Unhealthy Loan -/

/--
  SAFETY THEOREM:
  For ALL `debt`, `fullValue`, and `cfX32 < Q32` (in particular any `cfX32 ≤ MAX_COLLATERAL_FACTOR_X32`),
  whenever a loan is unhealthy (`calcCollateralValue fullValue cfX32 < debt`),
  Solidity's `_calculateLiquidation` NEVER divides by zero (`startLiquidationValue - maxPenaltyValue > 0`)
  and NEVER underflows (`penaltyFractionX96` subtraction never underflows).
-/
theorem calculateLiquidation_never_reverts
    (debt fullValue cfX32 : Nat)
    (hcf : cfX32 < Q32)
    (hunhealthy : calcCollateralValue fullValue cfX32 < debt) :
    calculateLiquidationChecked debt fullValue (calcCollateralValue fullValue cfX32) =
      .ok (calculateLiquidation debt fullValue (calcCollateralValue fullValue cfX32)) := by
  rw [calculateLiquidationChecked.eq_def, calculateLiquidation.eq_def]
  generalize hmp : debt * (Q32 + MAX_LIQUIDATION_PENALTY_X32) / Q32 = maxPen
  by_cases hfv : fullValue ≥ maxPen
  · simp only [hfv, ↓reduceIte]
    by_cases hcv0 : calcCollateralValue fullValue cfX32 = 0
    · simp only [hcv0, bne_self_eq_false, Bool.false_eq_true, ↓reduceIte]
    · have hcv_pos : 0 < calcCollateralValue fullValue cfX32 := Nat.pos_of_ne_zero hcv0
      have hstart_gt : fullValue < debt * fullValue / calcCollateralValue fullValue cfX32 :=
        startLiquidationValue_gt_fullValue debt fullValue cfX32 hcf hcv_pos hunhealthy
      generalize hst : debt * fullValue / calcCollateralValue fullValue cfX32 = startLiq at hstart_gt ⊢
      have hnotle : ¬ (startLiq ≤ maxPen) := by omega
      have hdenom_pos : 0 < startLiq - maxPen := by omega
      have hsub_le : fullValue - maxPen ≤ startLiq - maxPen := by omega
      have hratio_le : (fullValue - maxPen) * Q96 / (startLiq - maxPen) ≤ Q96 :=
        mul_div_le_right_of_le hdenom_pos hsub_le
      have hnotgt : ¬ ((fullValue - maxPen) * Q96 / (startLiq - maxPen) > Q96) :=
        Nat.not_lt.mpr hratio_le
      have hcv_bne : (calcCollateralValue fullValue cfX32 != 0) = true := by
        simp [bne_iff_ne, hcv0]
      simp only [hcv_bne, ↓reduceIte, hnotle, hnotgt]
  · simp only [hfv, ↓reduceIte]

/-! ## Theorem 2: Exact Conservation (`liquidatorCost + reserveCost = debt`) -/

/-- Across all branches of `_calculateLiquidation`, `liquidatorCost + reserveCost = debt`. -/
theorem calculateLiquidation_cost_conservation (debt fullValue collateralValue : Nat) :
    let r := calculateLiquidation debt fullValue collateralValue
    r.liquidatorCost + r.reserveCost = debt := by
  dsimp only
  by_cases hfv : fullValue ≥ debt * (Q32 + MAX_LIQUIDATION_PENALTY_X32) / Q32
  · by_cases hcv0 : collateralValue = 0
    · subst hcv0
      rw [calculateLiquidation_of_ge_zero hfv]; rfl
    · rw [calculateLiquidation_of_ge_ne hfv hcv0]; rfl
  · rw [calculateLiquidation_of_lt hfv]
    have hsplit : debt * (Q32 + MAX_LIQUIDATION_PENALTY_X32) / Q32 =
        debt + debt * MAX_LIQUIDATION_PENALTY_X32 / Q32 := by
      rw [Nat.mul_add, Nat.add_comm, Nat.add_mul_div_right _ _ Q32_pos, Nat.add_comm]
    rw [hsplit] at hfv
    generalize debt * MAX_LIQUIDATION_PENALTY_X32 / Q32 = pen at hfv ⊢
    dsimp only
    by_cases hgt : fullValue > pen
    · simp only [hgt, ↓reduceIte]
      omega
    · simp only [hgt, ↓reduceIte, Nat.zero_add, Nat.sub_zero]

/-- Combined specification for `calculateLiquidationChecked` on any unhealthy loan:
    it succeeds with a result satisfying `liquidatorCost + reserveCost = debt`. -/
theorem calculateLiquidationChecked_ok_spec
    (debt fullValue cfX32 : Nat)
    (hcf : cfX32 < Q32)
    (hunhealthy : calcCollateralValue fullValue cfX32 < debt) :
    ∃ liq, calculateLiquidationChecked debt fullValue (calcCollateralValue fullValue cfX32) = .ok liq ∧
      liq.liquidatorCost + liq.reserveCost = debt :=
  ⟨calculateLiquidation debt fullValue (calcCollateralValue fullValue cfX32),
   calculateLiquidation_never_reverts debt fullValue cfX32 hcf hunhealthy,
   calculateLiquidation_cost_conservation debt fullValue (calcCollateralValue fullValue cfX32)⟩

/-! ## Theorem 3: Liquidation Value Never Exceeds Position `fullValue` -/

/-- `_calculateLiquidation` NEVER promises the liquidator more than `fullValue`
    (so `_sendPositionValue` cannot attempt to extract > 100% of the NFT). -/
theorem calculateLiquidation_value_le_fullValue (debt fullValue collateralValue : Nat) :
    (calculateLiquidation debt fullValue collateralValue).liquidationValue ≤ fullValue := by
  by_cases hfv : fullValue ≥ debt * (Q32 + MAX_LIQUIDATION_PENALTY_X32) / Q32
  · by_cases hcv0 : collateralValue = 0
    · subst hcv0
      rw [calculateLiquidation_of_ge_zero hfv]
      exact hfv
    · rw [calculateLiquidation_of_ge_ne hfv hcv0]
      dsimp only
      have hpFrac_le :
          Q96 - (fullValue - debt * (Q32 + MAX_LIQUIDATION_PENALTY_X32) / Q32) * Q96 /
            (debt * fullValue / collateralValue - debt * (Q32 + MAX_LIQUIDATION_PENALTY_X32) / Q32) ≤ Q96 :=
        Nat.sub_le Q96 _
      have hdiv := mul_div_le_left_of_le (c := MAX_LIQUIDATION_PENALTY_X32 - MIN_LIQUIDATION_PENALTY_X32)
        Q96_pos hpFrac_le
      have hpen_le :
          MIN_LIQUIDATION_PENALTY_X32 +
            (MAX_LIQUIDATION_PENALTY_X32 - MIN_LIQUIDATION_PENALTY_X32) *
              (Q96 - (fullValue - debt * (Q32 + MAX_LIQUIDATION_PENALTY_X32) / Q32) * Q96 /
                (debt * fullValue / collateralValue - debt * (Q32 + MAX_LIQUIDATION_PENALTY_X32) / Q32)) / Q96 ≤
          MAX_LIQUIDATION_PENALTY_X32 :=
        Nat.le_trans (Nat.add_le_add_left hdiv _) (Nat.le_of_eq (Nat.add_sub_of_le min_le_max_penalty))
      have hval_le_max :=
        Nat.div_le_div_right (c := Q32) (Nat.mul_le_mul_left debt (Nat.add_le_add_left hpen_le Q32))
      exact Nat.le_trans hval_le_max hfv
  · rw [calculateLiquidation_of_lt hfv]
    exact Nat.le_refl fullValue

/-! ## Theorem 4: Liquidation Value Lower Bound in Standard Liquidation Branch -/

/-- When `fullValue ≥ maxPenaltyValue`, the liquidator receives at least `debt * (1 + MIN_PENALTY)`. -/
theorem calculateLiquidation_value_ge_minPenalty
    (debt fullValue collateralValue : Nat)
    (hfv : fullValue ≥ debt * (Q32 + MAX_LIQUIDATION_PENALTY_X32) / Q32) :
    debt * (Q32 + MIN_LIQUIDATION_PENALTY_X32) / Q32 ≤
      (calculateLiquidation debt fullValue collateralValue).liquidationValue := by
  by_cases hcv0 : collateralValue = 0
  · subst hcv0
    rw [calculateLiquidation_of_ge_zero hfv]
    exact Nat.div_le_div_right (Nat.mul_le_mul_left debt (Nat.add_le_add_left min_le_max_penalty Q32))
  · rw [calculateLiquidation_of_ge_ne hfv hcv0]
    exact Nat.div_le_div_right (Nat.mul_le_mul_left debt (Nat.add_le_add_left (Nat.le_add_right _ _) Q32))

/-! ## Theorem 5: `_handleReserveLiquidation` Safety -/

/--
  SAFETY THEOREM:
  Whenever the vault is solvent (`balance + totalDebt ≥ totalLent`) and `reserveCost ≤ totalDebt`,
  `_handleReserveLiquidation` NEVER divides by zero and NEVER underflows `totalLent - missing`!
-/
theorem handleReserveLiquidation_never_reverts
    (reserveCost balance debtSharesTotal totalSupply debtRateX96 lendRateX96 : Nat)
    (hsolvent : balance + convertToAssetsUp debtSharesTotal debtRateX96 ≥
                convertToAssetsUp totalSupply lendRateX96)
    (hrc : reserveCost ≤ convertToAssetsUp debtSharesTotal debtRateX96) :
    ∃ r, handleReserveLiquidationChecked reserveCost balance debtSharesTotal totalSupply
           debtRateX96 lendRateX96 = .ok r := by
  rw [handleReserveLiquidationChecked.eq_def, getReserves.eq_def]
  generalize hdebt : convertToAssetsUp debtSharesTotal debtRateX96 = debt at hsolvent hrc ⊢
  generalize hlent : convertToAssetsUp totalSupply lendRateX96 = lent at hsolvent ⊢
  have hres : (if balance + debt > lent then balance + debt - lent else 0) =
      balance + debt - lent := by split <;> omega
  by_cases hgt : reserveCost > (if balance + debt > lent then balance + debt - lent else 0)
  · simp only [hgt, ↓reduceIte]
    have hmissing_le : reserveCost - (if balance + debt > lent then balance + debt - lent else 0) ≤ lent := by
      omega
    have hlent_ne : lent ≠ 0 := by omega
    have hnotgt : ¬ (reserveCost - (if balance + debt > lent then balance + debt - lent else 0) > lent) := by
      omega
    simp only [beq_iff_eq, hlent_ne, ↓reduceIte, hnotgt]
    exact ⟨_, rfl⟩
  · simp only [hgt, ↓reduceIte]
    exact ⟨_, rfl⟩

/--
  SOLVENCY SPECIFICATION FOR `_handleReserveLiquidation`:
  Whenever the vault is solvent and `reserveCost ≤ totalDebt`, `_handleReserveLiquidation`
  succeeds with a `newLendRateX96` such that the resulting total lent obligation
  `convertToAssetsUp totalSupply newLendRateX96` is at most `balance + totalDebt - reserveCost`.
-/
theorem handleReserveLiquidationChecked_solvency_spec
    (reserveCost balance debtSharesTotal totalSupply debtRateX96 lendRateX96 : Nat)
    (hsolvent : balance + convertToAssetsUp debtSharesTotal debtRateX96 ≥
                convertToAssetsUp totalSupply lendRateX96)
    (hrc : reserveCost ≤ convertToAssetsUp debtSharesTotal debtRateX96) :
    ∃ r, handleReserveLiquidationChecked reserveCost balance debtSharesTotal totalSupply
           debtRateX96 lendRateX96 = .ok r ∧
      convertToAssetsUp totalSupply r.newLendRateX96 ≤
        balance + convertToAssetsUp debtSharesTotal debtRateX96 - reserveCost := by
  rw [handleReserveLiquidationChecked.eq_def, getReserves.eq_def]
  generalize hdebt : convertToAssetsUp debtSharesTotal debtRateX96 = debt at hsolvent hrc ⊢
  generalize hlent : convertToAssetsUp totalSupply lendRateX96 = lent at hsolvent ⊢
  have hres : (if balance + debt > lent then balance + debt - lent else 0) =
      balance + debt - lent := by split <;> omega
  by_cases hgt : reserveCost > (if balance + debt > lent then balance + debt - lent else 0)
  · simp only [hgt, ↓reduceIte]
    have hmissing_le : reserveCost - (if balance + debt > lent then balance + debt - lent else 0) ≤ lent := by
      omega
    have hlent_ne : lent ≠ 0 := by omega
    have hlent_pos : 0 < lent := Nat.pos_of_ne_zero hlent_ne
    have hnotgt : ¬ (reserveCost - (if balance + debt > lent then balance + debt - lent else 0) > lent) := by
      omega
    simp only [beq_iff_eq, hlent_ne, ↓reduceIte, hnotgt]
    refine ⟨_, rfl, ?_⟩
    dsimp only
    have hrem : lent - (reserveCost - (if balance + debt > lent then balance + debt - lent else 0)) =
        balance + debt - reserveCost := by omega
    rw [hrem]
    -- Show convertToAssetsUp totalSupply ((balance + debt - reserveCost) * lendRateX96 / lent) ≤ balance + debt - reserveCost
    unfold convertToAssetsUp
    rw [mulDivUp_le_iff Q96_pos]
    let rem := balance + debt - reserveCost
    have hstep1 : (totalSupply * (rem * lendRateX96 / lent)) * lent ≤ totalSupply * (rem * lendRateX96) := by
      rw [Nat.mul_assoc]
      exact Nat.mul_le_mul_left totalSupply (Nat.div_mul_le_self (rem * lendRateX96) lent)
    have hstep2 : totalSupply * (rem * lendRateX96) ≤ (rem * Q96) * lent := by
      have hts : totalSupply * lendRateX96 ≤ lent * Q96 := by
        rw [← hlent]
        exact le_mulDivUp_mul totalSupply lendRateX96 Q96 Q96_pos
      calc totalSupply * (rem * lendRateX96)
          = rem * (totalSupply * lendRateX96) := by
              rw [← Nat.mul_assoc, Nat.mul_comm totalSupply rem, Nat.mul_assoc]
        _ ≤ rem * (lent * Q96) := Nat.mul_le_mul_left rem hts
        _ = (rem * Q96) * lent := by
              rw [Nat.mul_comm lent Q96, ← Nat.mul_assoc]
    exact Nat.le_of_mul_le_mul_right (Nat.le_trans hstep1 hstep2) hlent_pos
  · simp only [hgt, ↓reduceIte]
    refine ⟨_, rfl, ?_⟩
    dsimp only
    rw [hlent]
    omega

end V3Vault
