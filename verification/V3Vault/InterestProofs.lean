/-
  V3Vault/InterestProofs.lean
  Formal proofs for InterestRateModel.sol and V3Vault._calculateGlobalInterest.
-/

import V3Vault.Math
import V3Vault.RoundingProofs

namespace V3Vault

/-! ## Utilization Rate Properties -/

/-- Utilization rate is always bounded in `[0, Q64]`. -/
theorem utilization_le_Q64 (cash debt : Nat) :
    getUtilizationRateX64 cash debt ≤ Q64 := by
  unfold getUtilizationRateX64
  by_cases hd : debt = 0
  · simp [hd]
  · simp [hd]
    have hpos : 0 < cash + debt := by omega
    rw [Nat.div_le_iff_le_mul_add_pred hpos]
    have h1 : debt * Q64 ≤ (cash + debt) * Q64 := Nat.mul_le_mul_right Q64 (by omega)
    omega

/-- Utilization is zero when debt is zero. -/
theorem utilization_zero_of_debt_zero (cash : Nat) :
    getUtilizationRateX64 cash 0 = 0 := by
  simp [getUtilizationRateX64]

/-- Utilization is 100% (`Q64`) when `cash = 0` and `debt > 0`. -/
theorem utilization_full_of_cash_zero (debt : Nat) (hd : 0 < debt) :
    getUtilizationRateX64 0 debt = Q64 := by
  unfold getUtilizationRateX64
  have hne : debt ≠ 0 := by omega
  simp [hne, Nat.mul_div_cancel_left Q64 hd]

/-- Utilization is non-increasing in `cash` (more liquidity => lower utilization). -/
theorem utilization_antitone_cash {c1 c2 debt : Nat} (hc : c1 ≤ c2) :
    getUtilizationRateX64 c2 debt ≤ getUtilizationRateX64 c1 debt := by
  unfold getUtilizationRateX64
  by_cases hd : debt = 0
  · simp [hd]
  · simp [hd]
    exact Nat.div_le_div_left (by omega) (by omega)

/-- Utilization is non-decreasing in `debt` (more debt => higher utilization). -/
theorem utilization_mono_debt {cash d1 d2 : Nat} (hd : d1 ≤ d2) :
    getUtilizationRateX64 cash d1 ≤ getUtilizationRateX64 cash d2 := by
  unfold getUtilizationRateX64
  by_cases h1 : d1 = 0
  · simp [h1]
  · have h2 : d2 ≠ 0 := by omega
    simp [h1, h2]
    have hp1 : 0 < cash + d1 := by omega
    have hp2 : 0 < cash + d2 := by omega
    rw [Nat.le_div_iff_mul_le hp2]
    have hq : d1 * Q64 / (cash + d1) * (cash + d1) ≤ d1 * Q64 :=
      Nat.div_mul_le_self (d1 * Q64) (cash + d1)
    have hcross : d1 * (cash + d2) ≤ d2 * (cash + d1) := by
      rw [Nat.mul_add, Nat.mul_add, Nat.mul_comm d1 d2]
      exact Nat.add_le_add_right (Nat.mul_le_mul_right cash hd) (d2 * d1)
    have hmul : (d1 * Q64 / (cash + d1) * (cash + d2)) * (cash + d1) ≤
        (d2 * Q64) * (cash + d1) := by
      calc (d1 * Q64 / (cash + d1) * (cash + d2)) * (cash + d1)
          = (d1 * Q64 / (cash + d1) * (cash + d1)) * (cash + d2) := by
              rw [Nat.mul_assoc, Nat.mul_comm (cash + d2) (cash + d1), ← Nat.mul_assoc]
        _ ≤ (d1 * Q64) * (cash + d2) := Nat.mul_le_mul_right (cash + d2) hq
        _ = (d1 * (cash + d2)) * Q64 := by
              rw [Nat.mul_assoc, Nat.mul_comm Q64 (cash + d2), ← Nat.mul_assoc]
        _ ≤ (d2 * (cash + d1)) * Q64 := Nat.mul_le_mul_right Q64 hcross
        _ = (d2 * Q64) * (cash + d1) := by
              rw [Nat.mul_assoc, Nat.mul_comm (cash + d1) Q64, ← Nat.mul_assoc]
    exact Nat.le_of_mul_le_mul_right hmul hp1

/-! ## Interest Rate Ordering & Kink Monotonicity -/

/-- Supply rate never exceeds borrow rate (even before applying `reserveFactorX32`). -/
theorem supplyRate_le_borrowRate (irm : InterestRateParams) (cash debt : Nat) :
    (getRatesPerSecondX64 irm cash debt).2 ≤ (getRatesPerSecondX64 irm cash debt).1 := by
  unfold getRatesPerSecondX64
  dsimp only
  have hu : getUtilizationRateX64 cash debt ≤ Q64 := utilization_le_Q64 cash debt
  generalize
    (if getUtilizationRateX64 cash debt ≤ irm.kinkX64 then
      getUtilizationRateX64 cash debt * irm.multiplierPerSecondX64 / Q64 + irm.baseRatePerSecondX64
    else
      (getUtilizationRateX64 cash debt - irm.kinkX64) * irm.jumpMultiplierPerSecondX64 / Q64 +
        (irm.kinkX64 * irm.multiplierPerSecondX64 / Q64 + irm.baseRatePerSecondX64)) = br
  rw [Nat.div_le_iff_le_mul_add_pred Q64_pos]
  have hmul : getUtilizationRateX64 cash debt * br ≤ Q64 * br := Nat.mul_le_mul_right br hu
  omega

/-- Borrow rate as a function of utilization is monotonically non-decreasing across the kink. -/
def borrowRateOfUtil (irm : InterestRateParams) (u : Nat) : Nat :=
  if u ≤ irm.kinkX64 then
    (u * irm.multiplierPerSecondX64 / Q64) + irm.baseRatePerSecondX64
  else
    let normalRateX64 := (irm.kinkX64 * irm.multiplierPerSecondX64 / Q64) + irm.baseRatePerSecondX64
    let excessUtilX64 := u - irm.kinkX64
    (excessUtilX64 * irm.jumpMultiplierPerSecondX64 / Q64) + normalRateX64

theorem borrowRateOfUtil_mono (irm : InterestRateParams) {u1 u2 : Nat} (h : u1 ≤ u2) :
    borrowRateOfUtil irm u1 ≤ borrowRateOfUtil irm u2 := by
  unfold borrowRateOfUtil
  by_cases h1 : u1 ≤ irm.kinkX64 <;> by_cases h2 : u2 ≤ irm.kinkX64
  · simp [h1, h2]
    exact Nat.div_le_div_right (Nat.mul_le_mul_right _ h)
  · simp [h1, h2]
    have hk : u1 * irm.multiplierPerSecondX64 / Q64 ≤ irm.kinkX64 * irm.multiplierPerSecondX64 / Q64 :=
      Nat.div_le_div_right (Nat.mul_le_mul_right _ h1)
    exact Nat.le_trans (Nat.add_le_add_right hk _) (Nat.le_add_left _ _)
  · omega
  · simp [h1, h2]
    have he : u1 - irm.kinkX64 ≤ u2 - irm.kinkX64 := by omega
    have hdiv : (u1 - irm.kinkX64) * irm.jumpMultiplierPerSecondX64 / Q64 ≤
        (u2 - irm.kinkX64) * irm.jumpMultiplierPerSecondX64 / Q64 :=
      Nat.div_le_div_right (Nat.mul_le_mul_right _ he)
    exact hdiv

/-! ## Global Interest Accrual Properties -/

/-- Exchange rates are always non-decreasing under `_calculateGlobalInterest`. -/
theorem calculateGlobalInterest_nondecreasing
    (irm : InterestRateParams)
    (balance debtSharesTotal oldDebtRate oldLendRate rf lastUpdate now : Nat) :
    let (newDebt, newLend) :=
      calculateGlobalInterest irm balance debtSharesTotal oldDebtRate oldLendRate rf lastUpdate now
    oldDebtRate ≤ newDebt ∧ oldLendRate ≤ newLend := by
  unfold calculateGlobalInterest
  dsimp only
  split <;> simp

/-- When `oldLendRate ≤ oldDebtRate`, interest accrual preserves `newLendRate ≤ newDebtRate`
    (assuming `reserveFactorX32 ≤ Q32`). -/
theorem calculateGlobalInterest_rate_order
    (irm : InterestRateParams)
    (balance debtSharesTotal oldDebtRate oldLendRate rf lastUpdate now : Nat)
    (hord : oldLendRate ≤ oldDebtRate) (hrf : rf ≤ Q32) :
    let (newDebt, newLend) :=
      calculateGlobalInterest irm balance debtSharesTotal oldDebtRate oldLendRate rf lastUpdate now
    newLend ≤ newDebt := by
  unfold calculateGlobalInterest
  dsimp only
  split
  · dsimp only
    let debt := convertToAssetsUp debtSharesTotal oldDebtRate
    let br := (getRatesPerSecondX64 irm balance debt).1
    let srRaw := (getRatesPerSecondX64 irm balance debt).2
    have hsr_le_br : srRaw ≤ br := supplyRate_le_borrowRate irm balance debt
    have hsr_scaled : mulDivDown srRaw (Q32 - rf) Q32 ≤ srRaw := by
      unfold mulDivDown
      rw [Nat.div_le_iff_le_mul_add_pred Q32_pos]
      have h1 : srRaw * (Q32 - rf) ≤ srRaw * Q32 := Nat.mul_le_mul_left srRaw (by omega)
      rw [Nat.mul_comm Q32 srRaw]
      omega
    have hrate_le : mulDivDown srRaw (Q32 - rf) Q32 ≤ br := Nat.le_trans hsr_scaled hsr_le_br
    have hmul : oldLendRate * (now - lastUpdate) * mulDivDown srRaw (Q32 - rf) Q32 ≤
        oldDebtRate * (now - lastUpdate) * br :=
      Nat.mul_le_mul (Nat.mul_le_mul_right (now - lastUpdate) hord) hrate_le
    have hdiv := Nat.div_le_div_right (c := Q64) hmul
    exact Nat.add_le_add hord hdiv
  · exact hord

end V3Vault
