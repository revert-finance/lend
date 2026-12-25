/-
  V3Vault/SolvencyProofs.lean
  Formal state-transition proofs for V3Vault solvency and reserve protection
  across deposit, mint, withdraw, redeem, borrow, repay, withdrawReserves,
  and liquidate (including bad-debt socialization).
-/

import V3Vault.State
import V3Vault.RoundingProofs
import V3Vault.LiquidationProofs

namespace V3Vault

/-! ## Core Accounting Invariants -/

/-- Vault solvency: cash balance + total debt value (rounded up) ≥ total lent value (rounded up). -/
def Solvent (s : VaultState) : Prop :=
  s.balance + convertToAssetsUp s.debtSharesTotal s.lastDebtExchangeRateX96 ≥
    convertToAssetsUp s.totalSupply s.lastLendExchangeRateX96

/-! ## Helper Arithmetic Lemmas for `convertToAssetsUp` Shifts -/

/-- Adding `shares` whose value is at most `assets * Q96` increases `convertToAssetsUp`
    by at most `assets`. -/
theorem convertToAssetsUp_add_le_add_assets
    (totalShares shares assets rate : Nat)
    (h : shares * rate ≤ assets * Q96) :
    convertToAssetsUp (totalShares + shares) rate ≤ convertToAssetsUp totalShares rate + assets := by
  unfold convertToAssetsUp
  rw [mulDivUp_le_iff Q96_pos]
  rw [Nat.add_mul, Nat.add_mul]
  have h1 : totalShares * rate ≤ mulDivUp totalShares rate Q96 * Q96 :=
    le_mulDivUp_mul totalShares rate Q96 Q96_pos
  omega

/-- Adding `shares` whose value is at least `assets * Q96` increases `convertToAssetsUp`
    by at least `assets`. -/
theorem convertToAssetsUp_add_ge_add_assets
    (totalShares shares assets rate : Nat)
    (h : assets * Q96 ≤ shares * rate) :
    convertToAssetsUp totalShares rate + assets ≤ convertToAssetsUp (totalShares + shares) rate := by
  unfold convertToAssetsUp
  rw [mulDivUp_eq_add_div _ _ Q96 Q96_pos, mulDivUp_eq_add_div _ _ Q96 Q96_pos]
  rw [← ceilDiv_add_mul (totalShares * rate) assets Q96 Q96_pos]
  apply Nat.div_le_div_right
  rw [Nat.add_mul]
  omega

/-- Subtracting `shares` whose value is at least `assets * Q96` decreases `convertToAssetsUp`
    by at least `assets`. -/
theorem convertToAssetsUp_sub_add_le
    (totalShares shares assets rate : Nat)
    (hsub : shares ≤ totalShares)
    (h : assets * Q96 ≤ shares * rate) :
    convertToAssetsUp (totalShares - shares) rate + assets ≤ convertToAssetsUp totalShares rate := by
  have h1 := convertToAssetsUp_add_ge_add_assets (totalShares - shares) shares assets rate h
  rw [Nat.sub_add_cancel hsub] at h1
  exact h1

/-- Subtracting `shares` whose value is at most `assets * Q96` decreases `convertToAssetsUp`
    by at most `assets`. -/
theorem convertToAssetsUp_le_sub_add
    (totalShares shares assets rate : Nat)
    (hsub : shares ≤ totalShares)
    (h : shares * rate ≤ assets * Q96) :
    convertToAssetsUp totalShares rate ≤ convertToAssetsUp (totalShares - shares) rate + assets := by
  have h1 := convertToAssetsUp_add_le_add_assets (totalShares - shares) shares assets rate h
  rw [Nat.sub_add_cancel hsub] at h1
  exact h1

private theorem accrue_self (s : VaultState) : s.accrue s.lastExchangeRateUpdate = s := by
  rw [VaultState.accrue.eq_def]
  simp only [Nat.lt_irrefl, ↓reduceIte]

/-! ## Solvency Preservation Across Every Same-Block Vault Operation -/

/-- `deposit` (assets-denominated) and `mint` (shares-denominated) BOTH preserve exact solvency
    with zero rounding leakage, for ANY `lendRate > 0`. -/
theorem deposit_preserves_solvency
    (s s' : VaultState) (amount assets shares : Nat) (isShare : Bool)
    (hsol : Solvent s)
    (hstep : s.deposit s.lastExchangeRateUpdate amount isShare = .ok (s', assets, shares)) :
    Solvent s' := by
  rw [VaultState.deposit.eq_def, accrue_self] at hstep
  dsimp only at hstep
  by_cases hr0 : s.lastLendExchangeRateX96 = 0
  · simp [hr0] at hstep
  · have hr_beq : (s.lastLendExchangeRateX96 == 0) = false := by simp [hr0]
    simp only [hr_beq, Bool.false_eq_true, ↓reduceIte] at hstep
    generalize ha0 : (if isShare then convertToAssetsUp amount s.lastLendExchangeRateX96 else amount) = a0 at hstep
    generalize hsh0 : (if isShare then amount else convertToSharesDown amount s.lastLendExchangeRateX96) = sh0 at hstep
    by_cases hlim : convertToAssetsUp (s.totalSupply + sh0) s.lastLendExchangeRateX96 > s.globalLendLimit
    · simp only [hlim, ↓reduceIte] at hstep; cases hstep
    · simp only [hlim, ↓reduceIte] at hstep
      injection hstep with hpair
      injection hpair with hs' _
      have hval : sh0 * s.lastLendExchangeRateX96 ≤ a0 * Q96 := by
        rw [← ha0, ← hsh0]
        cases isShare
        · simp only [Bool.false_eq_true, ↓reduceIte]
          exact mulDivDown_mul_le amount Q96 s.lastLendExchangeRateX96
        · simp only [↓reduceIte]
          exact le_mulDivUp_mul amount s.lastLendExchangeRateX96 Q96 Q96_pos
      rw [← hs']
      unfold Solvent at hsol ⊢
      dsimp only
      have hbound := convertToAssetsUp_add_le_add_assets s.totalSupply sh0 a0 s.lastLendExchangeRateX96 hval
      omega

/-- `withdraw` (assets-denominated, including clamped balance) and `redeem` (shares-denominated)
    BOTH preserve exact solvency with zero rounding leakage, for ANY `lendRate > 0`. -/
theorem withdraw_preserves_solvency
    (s s' : VaultState) (amount ownerBalance assets shares : Nat) (isShare : Bool)
    (howner : ownerBalance ≤ s.totalSupply)
    (hsol : Solvent s)
    (hstep : s.withdraw s.lastExchangeRateUpdate amount ownerBalance isShare = .ok (s', assets, shares)) :
    Solvent s' := by
  rw [VaultState.withdraw.eq_def, accrue_self] at hstep
  dsimp only at hstep
  by_cases hr0 : s.lastLendExchangeRateX96 = 0
  · simp [hr0] at hstep
  · have hrate_pos : 0 < s.lastLendExchangeRateX96 := Nat.pos_of_ne_zero hr0
    have hr_beq : (s.lastLendExchangeRateX96 == 0) = false := by simp [hr0]
    simp only [hr_beq, Bool.false_eq_true, ↓reduceIte] at hstep
    generalize ha0 : (if isShare then convertToAssetsDown amount s.lastLendExchangeRateX96 else amount) = a0 at hstep
    generalize hsh0 : (if isShare then amount else convertToSharesUp amount s.lastLendExchangeRateX96) = sh0 at hstep
    generalize ha1 : (if sh0 > ownerBalance then convertToAssetsDown ownerBalance s.lastLendExchangeRateX96 else a0) = a1 at hstep
    generalize hsh1 : (if sh0 > ownerBalance then ownerBalance else sh0) = sh1 at hstep
    by_cases hliq : s.balance < a1
    · simp only [hliq, ↓reduceIte] at hstep; cases hstep
    · simp only [hliq, ↓reduceIte] at hstep
      injection hstep with hpair
      injection hpair with hs' _
      have hsh1_le_owner : sh1 ≤ ownerBalance := by
        rw [← hsh1]; by_cases h : sh0 > ownerBalance <;> simp [h] <;> omega
      have hsh1_le_ts : sh1 ≤ s.totalSupply := Nat.le_trans hsh1_le_owner howner
      have hval : a1 * Q96 ≤ sh1 * s.lastLendExchangeRateX96 := by
        rw [← ha1, ← hsh1]
        by_cases hclamp : sh0 > ownerBalance
        · simp only [hclamp, ↓reduceIte]
          exact mulDivDown_mul_le ownerBalance s.lastLendExchangeRateX96 Q96
        · simp only [hclamp, ↓reduceIte]
          rw [← ha0, ← hsh0]
          cases isShare
          · simp only [Bool.false_eq_true, ↓reduceIte]
            exact le_mulDivUp_mul amount Q96 s.lastLendExchangeRateX96 hrate_pos
          · simp only [↓reduceIte]
            exact mulDivDown_mul_le amount s.lastLendExchangeRateX96 Q96
      rw [← hs']
      unfold Solvent at hsol ⊢
      dsimp only
      have hsub := convertToAssetsUp_sub_add_le s.totalSupply sh1 a1 s.lastLendExchangeRateX96 hsh1_le_ts hval
      omega

/-- `borrow` preserves exact solvency with zero rounding leakage. -/
theorem borrow_preserves_solvency
    (s s' : VaultState) (tokenId assets fullValue cfX32 shares : Nat)
    (hsol : Solvent s)
    (hstep : s.borrow s.lastExchangeRateUpdate tokenId assets fullValue cfX32 = .ok (s', shares)) :
    Solvent s' := by
  rw [VaultState.borrow.eq_def, accrue_self] at hstep
  dsimp only at hstep
  by_cases hr0 : s.lastDebtExchangeRateX96 = 0
  · simp [hr0] at hstep
  · have hrate_pos : 0 < s.lastDebtExchangeRateX96 := Nat.pos_of_ne_zero hr0
    have hr_beq : (s.lastDebtExchangeRateX96 == 0) = false := by simp [hr0]
    simp only [hr_beq, Bool.false_eq_true, ↓reduceIte] at hstep
    by_cases hgl : s.debtSharesTotal + convertToSharesUp assets s.lastDebtExchangeRateX96 >
        convertToSharesDown s.globalDebtLimit s.lastDebtExchangeRateX96
    · simp only [hgl, ↓reduceIte] at hstep; cases hstep
    simp only [hgl, ↓reduceIte] at hstep
    by_cases hmin : convertToAssetsUp (s.getLoanDebtShares tokenId +
        convertToSharesUp assets s.lastDebtExchangeRateX96) s.lastDebtExchangeRateX96 < s.minLoanSize
    · simp only [hmin, ↓reduceIte] at hstep; cases hstep
    simp only [hmin] at hstep
    by_cases hcol : (!isLoanHealthy (convertToAssetsUp (s.getLoanDebtShares tokenId +
        convertToSharesUp assets s.lastDebtExchangeRateX96) s.lastDebtExchangeRateX96) fullValue cfX32 true) = true
    · simp only [hcol, ↓reduceIte] at hstep; cases hstep
    simp only [hcol] at hstep
    by_cases hbal : s.balance < assets
    · simp only [hbal, ↓reduceIte] at hstep; cases hstep
    simp only [hbal, ↓reduceIte] at hstep
    injection hstep with hpair
    injection hpair with hs' _
    rw [← hs']
    unfold Solvent at hsol ⊢
    dsimp only
    have hval : assets * Q96 ≤
        convertToSharesUp assets s.lastDebtExchangeRateX96 * s.lastDebtExchangeRateX96 :=
      le_mulDivUp_mul assets Q96 s.lastDebtExchangeRateX96 hrate_pos
    have hadd := convertToAssetsUp_add_ge_add_assets
      s.debtSharesTotal (convertToSharesUp assets s.lastDebtExchangeRateX96) assets s.lastDebtExchangeRateX96 hval
    omega

/-- `repay` (both asset-denominated and share-denominated, including capped full repayment)
    preserves exact solvency with zero rounding leakage. -/
theorem repay_preserves_solvency
    (s s' : VaultState) (tokenId amount assets shares : Nat) (isShare : Bool)
    (hloan_le : s.getLoanDebtShares tokenId ≤ s.debtSharesTotal)
    (hsol : Solvent s)
    (hstep : s.repay s.lastExchangeRateUpdate tokenId amount isShare = .ok (s', assets, shares)) :
    Solvent s' := by
  rw [VaultState.repay.eq_def, accrue_self] at hstep
  dsimp only at hstep
  by_cases hr0 : s.lastDebtExchangeRateX96 = 0
  · simp [hr0] at hstep
  · have hr_beq : (s.lastDebtExchangeRateX96 == 0) = false := by simp [hr0]
    simp only [hr_beq, Bool.false_eq_true, ↓reduceIte] at hstep
    generalize ha0 : (if isShare then convertToAssetsUp amount s.lastDebtExchangeRateX96 else amount) = a0 at hstep
    generalize hsh0 : (if isShare then amount else convertToSharesDown amount s.lastDebtExchangeRateX96) = sh0 at hstep
    by_cases hsh0_zero : sh0 = 0
    · simp [hsh0_zero] at hstep
    have hsh0_beq : (sh0 == 0) = false := by simp [hsh0_zero]
    simp only [hsh0_beq, Bool.false_eq_true, ↓reduceIte] at hstep
    generalize ha1 : (if sh0 > s.getLoanDebtShares tokenId then
        convertToAssetsUp (s.getLoanDebtShares tokenId) s.lastDebtExchangeRateX96 else a0) = a1 at hstep
    generalize hsh1 : (if sh0 > s.getLoanDebtShares tokenId then s.getLoanDebtShares tokenId else sh0) = sh1 at hstep
    by_cases hmin : ((s.getLoanDebtShares tokenId != sh1) &&
        decide (convertToAssetsUp (s.getLoanDebtShares tokenId - sh1) s.lastDebtExchangeRateX96 < s.minLoanSize)) = true
    · simp only [hmin, ↓reduceIte] at hstep; cases hstep
    simp only [hmin] at hstep
    injection hstep with hpair
    injection hpair with hs' _
    have hsh1_le_cur : sh1 ≤ s.getLoanDebtShares tokenId := by
      rw [← hsh1]; by_cases h : sh0 > s.getLoanDebtShares tokenId <;> simp [h] <;> omega
    have hsh1_le_tot : sh1 ≤ s.debtSharesTotal := Nat.le_trans hsh1_le_cur hloan_le
    have hval : sh1 * s.lastDebtExchangeRateX96 ≤ a1 * Q96 := by
      rw [← ha1, ← hsh1]
      by_cases hcap : sh0 > s.getLoanDebtShares tokenId
      · simp only [hcap, ↓reduceIte]
        exact le_mulDivUp_mul (s.getLoanDebtShares tokenId) s.lastDebtExchangeRateX96 Q96 Q96_pos
      · simp only [hcap, ↓reduceIte]
        rw [← ha0, ← hsh0]
        cases isShare
        · simp only [Bool.false_eq_true, ↓reduceIte]
          exact mulDivDown_mul_le amount Q96 s.lastDebtExchangeRateX96
        · simp only [↓reduceIte]
          exact le_mulDivUp_mul amount s.lastDebtExchangeRateX96 Q96 Q96_pos
    rw [← hs']
    unfold Solvent at hsol ⊢
    dsimp only
    have hbound := convertToAssetsUp_le_sub_add s.debtSharesTotal sh1 a1 s.lastDebtExchangeRateX96 hsh1_le_tot hval
    omega

/-- `withdrawReserves` preserves BOTH solvency AND the reserve protection floor. -/
theorem withdrawReserves_preserves_solvency_and_protection
    (s s' : VaultState) (amount : Nat)
    (hsol : Solvent s)
    (hstep : s.withdrawReserves s.lastExchangeRateUpdate amount = .ok s') :
    Solvent s' ∧
    (amount > 0 →
      getReserves s'.balance s'.debtSharesTotal s'.totalSupply
        s'.lastDebtExchangeRateX96 s'.lastLendExchangeRateX96 ≥
      convertToAssetsUp s'.totalSupply s'.lastLendExchangeRateX96 *
        s'.reserveProtectionFactorX32 / Q32) := by
  rw [VaultState.withdrawReserves.eq_def, accrue_self] at hstep
  dsimp only at hstep
  generalize hres : getReserves s.balance s.debtSharesTotal s.totalSupply
      s.lastDebtExchangeRateX96 s.lastLendExchangeRateX96 = res at hstep
  generalize hprot : convertToAssetsUp s.totalSupply s.lastLendExchangeRateX96 *
      s.reserveProtectionFactorX32 / Q32 = prot at hstep
  by_cases havail : amount > min s.balance (if res > prot then res - prot else 0)
  · simp only [havail, ↓reduceIte] at hstep; cases hstep
  simp only [havail, ↓reduceIte] at hstep
  injection hstep with hs'
  rw [← hs']
  unfold Solvent at hsol ⊢
  dsimp only
  rw [getReserves.eq_def] at hres ⊢
  dsimp only at hres ⊢
  generalize hdebt : convertToAssetsUp s.debtSharesTotal s.lastDebtExchangeRateX96 = debt at hsol hres ⊢
  generalize hlent : convertToAssetsUp s.totalSupply s.lastLendExchangeRateX96 = lent at hsol hres hprot ⊢
  rw [hprot]
  have hres_val : res = s.balance + debt - lent := by
    rw [← hres]; by_cases h : s.balance + debt > lent <;> simp [h] <;> omega
  have hle_bal : amount ≤ s.balance := by omega
  have hle_unprot : amount ≤ (if res > prot then res - prot else 0) := by omega
  constructor
  · by_cases hgt : res > prot
    · simp only [hgt, ↓reduceIte] at hle_unprot; omega
    · simp only [hgt, ↓reduceIte] at hle_unprot; omega
  · intro hpos
    by_cases hgt : res > prot
    · simp only [hgt, ↓reduceIte] at hle_unprot
      by_cases h2 : s.balance - amount + debt > lent
      · simp only [h2, ↓reduceIte]; omega
      · simp only [h2, ↓reduceIte]; omega
    · simp only [hgt, ↓reduceIte] at hle_unprot; omega

/-- Settlement leg of `liquidate` preserves solvency for any conservation-satisfying `liq0`. -/
theorem applyReserveLiquidation_preserves_solvency
    (s s' : VaultState) (tokenId debtShares : Nat)
    (liq0 liq : LiquidationResult) (missing : Nat)
    (hloan_le : debtShares ≤ s.debtSharesTotal)
    (hcons : liq0.liquidatorCost + liq0.reserveCost =
      convertToAssetsUp debtShares s.lastDebtExchangeRateX96)
    (hsol : Solvent s)
    (hstep : s.applyReserveLiquidation tokenId debtShares liq0 = .ok (s', liq, missing)) :
    Solvent s' := by
  rw [VaultState.applyReserveLiquidation.eq_def] at hstep
  have hloan_le_totDebt :
      convertToAssetsUp debtShares s.lastDebtExchangeRateX96 ≤
        convertToAssetsUp s.debtSharesTotal s.lastDebtExchangeRateX96 :=
    mulDivUp_mono_left Q96_pos hloan_le
  have hdebt_step :
      convertToAssetsUp s.debtSharesTotal s.lastDebtExchangeRateX96 ≤
        convertToAssetsUp (s.debtSharesTotal - debtShares) s.lastDebtExchangeRateX96 +
        convertToAssetsUp debtShares s.lastDebtExchangeRateX96 := by
    apply convertToAssetsUp_le_sub_add s.debtSharesTotal debtShares _ s.lastDebtExchangeRateX96 hloan_le
    exact le_mulDivUp_mul debtShares s.lastDebtExchangeRateX96 Q96 Q96_pos
  by_cases hrc0 : liq0.reserveCost = 0
  · have hrc_f : (liq0.reserveCost != 0) = false := by simp [hrc0]
    rw [hrc_f, ite_eq_right_iff.mpr (by intro h; exact absurd h Bool.false_ne_true)] at hstep
    have hs' := (Prod.mk.inj (Except.ok.inj hstep)).1
    rw [← hs']
    unfold Solvent at hsol ⊢
    dsimp only
    omega
  · have hrc_bne : (liq0.reserveCost != 0) = true := bne_iff_ne.mpr hrc0
    rw [hrc_bne, ite_eq_left_iff.mpr (by intro h; exact absurd rfl h)] at hstep
    have hrc_le_tot : liq0.reserveCost ≤ convertToAssetsUp s.debtSharesTotal s.lastDebtExchangeRateX96 := by
      omega
    rcases handleReserveLiquidationChecked_solvency_spec liq0.reserveCost s.balance s.debtSharesTotal
        s.totalSupply s.lastDebtExchangeRateX96 s.lastLendExchangeRateX96 hsol hrc_le_tot with
        ⟨res, hres_ok, hres_bound⟩
    rw [hres_ok] at hstep
    dsimp only at hstep
    have hs' := (Prod.mk.inj (Except.ok.inj hstep)).1
    rw [← hs']
    unfold Solvent
    dsimp only
    omega

/--
  MAIN LIQUIDATION SOLVENCY THEOREM:
  `liquidate` — across BOTH standard liquidations AND bad-debt socializations
  (`_handleReserveLiquidation`) — ALWAYS preserves exact vault solvency!
-/
theorem liquidate_preserves_solvency
    (s s' : VaultState) (tokenId fullValue cfX32 : Nat)
    (liq : LiquidationResult) (missing : Nat)
    (hloan_le : s.getLoanDebtShares tokenId ≤ s.debtSharesTotal)
    (hcf : cfX32 < Q32)
    (hsol : Solvent s)
    (hstep : s.liquidate s.lastExchangeRateUpdate tokenId fullValue cfX32 = .ok (s', liq, missing)) :
    Solvent s' := by
  rw [VaultState.liquidate.eq_def, accrue_self] at hstep
  dsimp only at hstep
  cases hhealthy : isLoanHealthy
      (convertToAssetsUp (s.getLoanDebtShares tokenId) s.lastDebtExchangeRateX96) fullValue cfX32 false
  · rw [hhealthy, ite_eq_right_iff.mpr (by intro h; exact absurd h Bool.false_ne_true)] at hstep
    have hunhealthy : calcCollateralValue fullValue cfX32 <
        convertToAssetsUp (s.getLoanDebtShares tokenId) s.lastDebtExchangeRateX96 := by
      unfold isLoanHealthy at hhealthy
      simp only [Bool.false_eq_true, ↓reduceIte, decide_eq_false_iff_not] at hhealthy
      omega
    rcases calculateLiquidationChecked_ok_spec
        (convertToAssetsUp (s.getLoanDebtShares tokenId) s.lastDebtExchangeRateX96)
        fullValue cfX32 hcf hunhealthy with ⟨liq0, hliq_ok, hcons⟩
    rw [hliq_ok] at hstep
    dsimp only at hstep
    exact applyReserveLiquidation_preserves_solvency s s' tokenId (s.getLoanDebtShares tokenId)
      liq0 liq missing hloan_le hcons hsol hstep
  · rw [hhealthy, ite_eq_left_iff.mpr (by intro h; exact absurd rfl h)] at hstep
    cases hstep

end V3Vault
