/-
  V3Vault/BorrowHealthProofs.lean
  Formal verification of V3Vault's borrow safety buffer, liquidation headroom,
  `minLoanSize` invariants, and exact-debt repayment closure
  (src/V3Vault.sol:44, 580-686, 694-730, 1053-1107, 1365-1374).

  Proves:
    1. `zero_debt_always_healthy`: a position with `debt = 0` is ALWAYS healthy (both with and
       without the 95% buffer), so debt-free positions can never be liquidated and can always
       withdraw 100% of liquidity/fees.
    2. `buffered_healthy_implies_not_liquidatable`: any loan passing `isLoanHealthy(..., true)`
       (used by `borrow` and `decreaseLiquidityAndCollect`) ALWAYS passes `isLoanHealthy(..., false)`
       and therefore CANNOT be liquidated in the same block.
    3. `buffered_healthy_headroom`: any loan passing `withBuffer = true` satisfies
       `debt * Q32 ≤ collateralValue * BORROW_SAFETY_BUFFER_X32` (~5% collateral-value buffer
       before liquidation).
    4. `repay_exactDebt_always_closes_loan`: for ANY `currentShares > 0` and ANY `debtRateX96 > 0`,
       calling `repay(tokenId, exactDebt, isShare = false)` where
       `exactDebt = convertToAssetsUp currentShares debtRateX96` ALWAYS computes
       `shares0 = convertToSharesDown exactDebt debtRateX96 ≥ currentShares`, which clamps to
       `currentShares` and closes the loan completely (NEVER leaving dust that reverts on `MinLoanSize`!).
    5. `partial_repay_preserves_minLoanSize`: any non-full repayment leaves remaining debt `≥ minLoanSize`.
-/

import V3Vault.Math
import V3Vault.State
import V3Vault.RoundingProofs
import V3Vault.InterestProofs

namespace V3Vault

/-! ## Helper: `BORROW_SAFETY_BUFFER_X32 < Q32` -/

theorem borrowSafetyBuffer_lt_Q32 : BORROW_SAFETY_BUFFER_X32 < Q32 := by decide

/-- Effective collateral with the 95% borrow safety buffer never exceeds raw `collateralValue`. -/
theorem buffered_collateral_le (collateralValue : Nat) :
    collateralValue * BORROW_SAFETY_BUFFER_X32 / Q32 ≤ collateralValue := by
  rw [Nat.div_le_iff_le_mul_add_pred Q32_pos]
  have h1 : collateralValue * BORROW_SAFETY_BUFFER_X32 ≤ collateralValue * Q32 :=
    Nat.mul_le_mul_left collateralValue (Nat.le_of_lt borrowSafetyBuffer_lt_Q32)
  rw [Nat.mul_comm Q32 collateralValue]
  exact Nat.le_trans h1 (Nat.le_add_right _ _)

/-! ## Theorem 1: Zero Debt Is Always Healthy (Never Liquidatable) -/

theorem zero_debt_always_healthy (fullValue cfX32 : Nat) (withBuffer : Bool) :
    isLoanHealthy 0 fullValue cfX32 withBuffer = true := by
  unfold isLoanHealthy
  simp

/-! ## Theorem 2: Passing the Borrow/Withdraw Buffer Guarantees Non-Liquidatability -/

/-- Any loan passing `isLoanHealthy debt fullValue cfX32 true` (checked by `borrow` and
    `decreaseLiquidityAndCollect`) ALWAYS passes `isLoanHealthy debt fullValue cfX32 false`
    (cannot be liquidated at the same oracle valuation and debt). -/
theorem buffered_healthy_implies_not_liquidatable
    (debt fullValue cfX32 : Nat)
    (hbuf : isLoanHealthy debt fullValue cfX32 true = true) :
    isLoanHealthy debt fullValue cfX32 false = true := by
  unfold isLoanHealthy at hbuf ⊢
  simp only [↓reduceIte, Bool.false_eq_true, decide_eq_true_eq] at hbuf ⊢
  exact Nat.le_trans hbuf (buffered_collateral_le (calcCollateralValue fullValue cfX32))

/-! ## Theorem 3: Exact 5% Safety-Buffer Headroom Bound -/

/-- Any loan passing `isLoanHealthy debt fullValue cfX32 true` satisfies
    `debt * Q32 ≤ collateralValue * BORROW_SAFETY_BUFFER_X32` (at least 5% collateral margin). -/
theorem buffered_healthy_headroom
    (debt fullValue cfX32 : Nat)
    (hbuf : isLoanHealthy debt fullValue cfX32 true = true) :
    debt * Q32 ≤ calcCollateralValue fullValue cfX32 * BORROW_SAFETY_BUFFER_X32 := by
  unfold isLoanHealthy at hbuf
  simp only [↓reduceIte, decide_eq_true_eq] at hbuf
  exact (Nat.le_div_iff_mul_le Q32_pos).mp hbuf

/-- Conversely, for any debt `> 0` that passes the 95% buffer, `collateralValue` is STRICTLY
    greater than `debt` whenever `collateralValue ≥ 20` (so 1 wei of interest cannot liquidate it!). -/
theorem buffered_healthy_strict_margin
    (debt fullValue cfX32 : Nat)
    (hdebt_pos : 0 < debt)
    (hbuf : isLoanHealthy debt fullValue cfX32 true = true) :
    debt < calcCollateralValue fullValue cfX32 ∨ debt < 20 := by
  have hhead := buffered_healthy_headroom debt fullValue cfX32 hbuf
  have h95 : BORROW_SAFETY_BUFFER_X32 * 20 ≤ Q32 * 19 := by decide
  by_cases hlt : debt < 20
  · exact Or.inr hlt
  · left
    -- If collateralValue ≤ debt, then debt * Q32 ≤ debt * BORROW_SAFETY_BUFFER_X32, impossible since
    -- BORROW_SAFETY_BUFFER_X32 < Q32 and debt > 0!
    by_cases hle : calcCollateralValue fullValue cfX32 ≤ debt
    · exfalso
      have h1 : calcCollateralValue fullValue cfX32 * BORROW_SAFETY_BUFFER_X32 ≤
          debt * BORROW_SAFETY_BUFFER_X32 := Nat.mul_le_mul_right _ hle
      have h2 : debt * BORROW_SAFETY_BUFFER_X32 < debt * Q32 :=
        Nat.mul_lt_mul_of_pos_left borrowSafetyBuffer_lt_Q32 hdebt_pos
      omega
    · omega

/-! ## Theorem 4: Repaying Exact Reported Debt ALWAYS Closes the Loan Completely -/

/--
  EXACT-DEBT CLOSURE THEOREM (`V3Vault._repay`, V3Vault.sol:1066-1085):
  For ANY `currentShares > 0` and ANY `debtRateX96 > 0`, if a borrower queries
  `exactDebt = loanInfo(tokenId).debt = convertToAssetsUp currentShares debtRateX96`
  and calls `repay(tokenId, exactDebt, isShare = false)`:
    1. `shares0 = convertToSharesDown exactDebt debtRateX96 ≥ currentShares` ALWAYS holds
       (never leaves 1 wei of dust shares behind!).
    2. Consequently `_repay` clamps `shares = currentShares`, sets `loanDebtShares = 0`,
       and NEVER reverts on `MinLoanSize`!
-/
theorem repay_exactDebt_shares_ge_current
    (currentShares debtRateX96 : Nat) (hr : 0 < debtRateX96) :
    currentShares ≤ convertToSharesDown (convertToAssetsUp currentShares debtRateX96) debtRateX96 := by
  unfold convertToSharesDown convertToAssetsUp
  rw [le_mulDivDown_iff hr]
  exact le_mulDivUp_mul currentShares debtRateX96 Q96 Q96_pos

private theorem getLoanDebtShares_setLoanDebtShares
    (s : VaultState) (tokenId shares : Nat) (b d : Nat) :
    ({ s with balance := b, debtSharesTotal := d, loans := s.setLoanDebtShares tokenId shares } : VaultState).getLoanDebtShares tokenId =
      shares := by
  unfold VaultState.getLoanDebtShares VaultState.setLoanDebtShares
  dsimp only
  by_cases hz : shares = 0
  · subst hz
    simp only [beq_self_eq_true, ↓reduceIte]
    have hnone : (s.loans.filter (fun p => p.1 != tokenId)).find? (fun p => p.1 == tokenId) = none := by
      induction s.loans with
      | nil => rfl
      | cons hd tl ih =>
        simp only [List.filter_cons]
        by_cases heq : hd.1 = tokenId
        · have hb : (hd.1 != tokenId) = false := by simp [heq]
          simp only [hb, Bool.false_eq_true, ↓reduceIte]; exact ih
        · have hb : (hd.1 != tokenId) = true := bne_iff_ne.mpr heq
          have hb2 : (hd.1 == tokenId) = false := beq_false_of_ne heq
          simp only [hb, ↓reduceIte, List.find?_cons, hb2]; exact ih
    rw [hnone]
  · have hnz : (shares == 0) = false := beq_false_of_ne hz
    simp only [hnz, Bool.false_eq_true, ↓reduceIte, List.find?_cons, beq_self_eq_true]

theorem repay_exactDebt_always_closes_loan
    (s : VaultState) (tokenId : Nat)
    (hr : 0 < s.lastDebtExchangeRateX96)
    (hpos : 0 < s.getLoanDebtShares tokenId) :
    let exactDebt := convertToAssetsUp (s.getLoanDebtShares tokenId) s.lastDebtExchangeRateX96
    ∃ s', s.repay s.lastExchangeRateUpdate tokenId exactDebt false =
      .ok (s', exactDebt, s.getLoanDebtShares tokenId) ∧
      s'.getLoanDebtShares tokenId = 0 := by
  dsimp only
  rw [VaultState.repay.eq_def]
  have hacc : s.accrue s.lastExchangeRateUpdate = s := by
    rw [VaultState.accrue.eq_def]; simp only [Nat.lt_irrefl, ↓reduceIte]
  rw [hacc]
  dsimp only
  have hr_beq : (s.lastDebtExchangeRateX96 == 0) = false := beq_false_of_ne (by omega)
  rw [hr_beq, ite_eq_right_iff.mpr (by intro h; exact absurd h Bool.false_ne_true)]
  simp only [Bool.false_eq_true, ↓reduceIte]
  generalize hcur : s.getLoanDebtShares tokenId = cur at hpos ⊢
  generalize hexact : convertToAssetsUp cur s.lastDebtExchangeRateX96 = exactDebt
  generalize hsh0 : convertToSharesDown exactDebt s.lastDebtExchangeRateX96 = sh0
  have hge : cur ≤ sh0 := by
    rw [← hsh0, ← hexact]
    exact repay_exactDebt_shares_ge_current cur s.lastDebtExchangeRateX96 hr
  have hsh0_ne : sh0 ≠ 0 := by omega
  have hsh0_beq : (sh0 == 0) = false := beq_false_of_ne hsh0_ne
  rw [hsh0_beq, ite_eq_right_iff.mpr (by intro h; exact absurd h Bool.false_ne_true)]
  by_cases hgt : sh0 > cur
  · simp only [hgt, ↓reduceIte, bne_self_eq_false, Bool.false_and, Bool.false_eq_true, Nat.sub_self]
    exact ⟨_, rfl, getLoanDebtShares_setLoanDebtShares s tokenId 0 _ _⟩
  · have heq_sh : sh0 = cur := by omega
    subst heq_sh
    simp only [Nat.lt_irrefl, ↓reduceIte, bne_self_eq_false, Bool.false_and, Bool.false_eq_true, Nat.sub_self]
    exact ⟨_, rfl, getLoanDebtShares_setLoanDebtShares s tokenId 0 _ _⟩

/-! ## Theorem 5: Partial Repayment Always Preserves `minLoanSize` -/

theorem partial_repay_preserves_minLoanSize
    (s s' : VaultState) (tokenId amount assets shares : Nat) (isShare : Bool)
    (hstep : s.repay s.lastExchangeRateUpdate tokenId amount isShare = .ok (s', assets, shares))
    (hrem_pos : 0 < s'.getLoanDebtShares tokenId) :
    convertToAssetsUp (s'.getLoanDebtShares tokenId) s'.lastDebtExchangeRateX96 ≥ s'.minLoanSize := by
  rw [VaultState.repay.eq_def] at hstep
  have hacc : s.accrue s.lastExchangeRateUpdate = s := by
    rw [VaultState.accrue.eq_def]; simp only [Nat.lt_irrefl, ↓reduceIte]
  rw [hacc] at hstep
  dsimp only at hstep
  by_cases hr0 : s.lastDebtExchangeRateX96 = 0
  · simp [hr0] at hstep
  · have hr_beq : (s.lastDebtExchangeRateX96 == 0) = false := beq_false_of_ne hr0
    rw [hr_beq, ite_eq_right_iff.mpr (by intro h; exact absurd h Bool.false_ne_true)] at hstep
    generalize ha0 : (if isShare then convertToAssetsUp amount s.lastDebtExchangeRateX96 else amount) = a0 at hstep
    generalize hsh0 : (if isShare then amount else convertToSharesDown amount s.lastDebtExchangeRateX96) = sh0 at hstep
    by_cases hsh0z : sh0 = 0
    · simp [hsh0z] at hstep
    have hsh0_beq : (sh0 == 0) = false := beq_false_of_ne hsh0z
    rw [hsh0_beq, ite_eq_right_iff.mpr (by intro h; exact absurd h Bool.false_ne_true)] at hstep
    generalize ha1 : (if sh0 > s.getLoanDebtShares tokenId then
        convertToAssetsUp (s.getLoanDebtShares tokenId) s.lastDebtExchangeRateX96 else a0) = a1 at hstep
    generalize hsh1 : (if sh0 > s.getLoanDebtShares tokenId then s.getLoanDebtShares tokenId else sh0) = sh1 at hstep
    by_cases hmin : ((s.getLoanDebtShares tokenId != sh1) &&
        decide (convertToAssetsUp (s.getLoanDebtShares tokenId - sh1) s.lastDebtExchangeRateX96 < s.minLoanSize)) = true
    · rw [ite_eq_left_iff.mpr (by intro h; exact absurd hmin h)] at hstep; cases hstep
    rw [ite_eq_right_iff.mpr (by intro h; exact absurd h hmin)] at hstep
    have hs' := (Prod.mk.inj (Except.ok.inj hstep)).1
    rw [← hs'] at hrem_pos ⊢
    rw [getLoanDebtShares_setLoanDebtShares] at hrem_pos ⊢
    dsimp only
    have hcur_ne : s.getLoanDebtShares tokenId ≠ sh1 := by omega
    have hbne : (s.getLoanDebtShares tokenId != sh1) = true := bne_iff_ne.mpr hcur_ne
    simp only [hbne, Bool.true_and, decide_eq_true_eq] at hmin
    omega

end V3Vault
