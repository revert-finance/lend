/-
  V3Vault/RoundingProofs.lean
  Formal proofs of OpenZeppelin mulDiv floor/ceil identities, ERC-4626 share/asset
  conversion rounding, and no-free-lunch (no-arbitrage) properties of V3Vault.
-/

import V3Vault.Math

namespace V3Vault

/-! ## Basic Constants Positivity -/

theorem Q32_pos : 0 < Q32 := by decide
theorem Q64_pos : 0 < Q64 := by decide
theorem Q96_pos : 0 < Q96 := by decide
theorem Q96_gt_two : 2 < Q96 := by decide

/-! ## Core `mulDivDown` and `mulDivUp` Properties -/

theorem mulDivDown_le_mulDivUp (x y d : Nat) :
    mulDivDown x y d ≤ mulDivUp x y d := by
  unfold mulDivDown mulDivUp
  dsimp only
  split <;> omega

theorem mulDivUp_eq_add_div (x y d : Nat) (hd : 0 < d) :
    mulDivUp x y d = (x * y + d - 1) / d := by
  unfold mulDivUp
  dsimp only
  have hmod := Nat.div_add_mod (x * y) d
  have hlt := Nat.mod_lt (x * y) hd
  by_cases h0 : (x * y) % d = 0
  · simp [h0]
    have h1 : x * y + d - 1 = (d - 1) + ((x * y) / d) * d := by
      rw [Nat.mul_comm ((x * y) / d) d]; omega
    have h2 : (d - 1) / d = 0 := Nat.div_eq_of_lt (by omega)
    rw [h1, Nat.add_mul_div_right _ _ hd, h2, Nat.zero_add]
  · simp [h0]
    have h1 : x * y + d - 1 = ((x * y) % d - 1) + ((x * y) / d + 1) * d := by
      rw [Nat.add_mul, Nat.one_mul, Nat.mul_comm ((x * y) / d) d]; omega
    have h2 : ((x * y) % d - 1) / d = 0 := Nat.div_eq_of_lt (by omega)
    rw [h1, Nat.add_mul_div_right _ _ hd, h2, Nat.zero_add]

theorem mulDivDown_mul_le (x y d : Nat) :
    mulDivDown x y d * d ≤ x * y := by
  unfold mulDivDown
  exact Nat.div_mul_le_self (x * y) d

theorem le_mulDivUp_mul (x y d : Nat) (hd : 0 < d) :
    x * y ≤ mulDivUp x y d * d := by
  unfold mulDivUp
  dsimp only
  have hdiv := Nat.div_add_mod (x * y) d
  have hlt := Nat.mod_lt (x * y) hd
  by_cases h0 : (x * y) % d = 0
  · simp [h0]
    rw [Nat.mul_comm ((x * y) / d) d]
    omega
  · simp [h0]
    rw [Nat.add_mul, Nat.one_mul, Nat.mul_comm ((x * y) / d) d]
    omega

theorem le_mulDivDown_iff {x y d z : Nat} (hd : 0 < d) :
    z ≤ mulDivDown x y d ↔ z * d ≤ x * y := by
  unfold mulDivDown
  exact Nat.le_div_iff_mul_le hd

theorem mulDivUp_le_iff {x y d z : Nat} (hd : 0 < d) :
    mulDivUp x y d ≤ z ↔ x * y ≤ z * d := by
  rw [mulDivUp_eq_add_div x y d hd]
  constructor
  · intro h
    have h1 : (x * y + d - 1) / d * d ≤ z * d := Nat.mul_le_mul_right d h
    have hdiv := Nat.div_add_mod (x * y + d - 1) d
    have hlt := Nat.mod_lt (x * y + d - 1) hd
    rw [Nat.mul_comm] at h1
    omega
  · intro h
    rw [Nat.div_le_iff_le_mul_add_pred hd]
    rw [Nat.mul_comm d z]
    omega

theorem mulDivDown_mono_left {x1 x2 y d : Nat} (h : x1 ≤ x2) :
    mulDivDown x1 y d ≤ mulDivDown x2 y d := by
  unfold mulDivDown
  exact Nat.div_le_div_right (Nat.mul_le_mul_right y h)

theorem mulDivUp_mono_left {x1 x2 y d : Nat} (hd : 0 < d) (h : x1 ≤ x2) :
    mulDivUp x1 y d ≤ mulDivUp x2 y d := by
  rw [mulDivUp_le_iff hd]
  exact Nat.le_trans (Nat.mul_le_mul_right y h) (le_mulDivUp_mul x2 y d hd)

theorem ceilDiv_add_mul (a b d : Nat) (hd : 0 < d) :
    (a + b * d + d - 1) / d = (a + d - 1) / d + b := by
  have h : a + b * d + d - 1 = (a + d - 1) + b * d := by omega
  rw [h, Nat.add_mul_div_right _ _ hd]

/-! ## ERC-4626 & Debt Share Conversion Invariants (No Free Lunch) -/

/-- Depositing `assets` (shares rounded DOWN) and immediately redeeming those shares
    (assets rounded DOWN) can NEVER return more than `assets`, for any `rate > 0`. -/
theorem deposit_then_redeem_no_profit (assets rate : Nat) :
    convertToAssetsDown (convertToSharesDown assets rate) rate ≤ assets := by
  unfold convertToAssetsDown convertToSharesDown
  rw [mulDivDown, Nat.div_le_iff_le_mul_add_pred Q96_pos]
  have h1 : mulDivDown assets Q96 rate * rate ≤ assets * Q96 := mulDivDown_mul_le assets Q96 rate
  rw [Nat.mul_comm Q96 assets]
  omega

/-- Minting `shares` (cost rounded UP) and immediately withdrawing those assets
    (shares burned rounded UP) ALWAYS burns at least `shares`, for any `rate > 0`. -/
theorem mint_then_withdraw_no_profit (shares rate : Nat) (hr : 0 < rate) :
    shares ≤ convertToSharesUp (convertToAssetsUp shares rate) rate := by
  unfold convertToSharesUp convertToAssetsUp
  have h1 : shares * rate ≤ mulDivUp shares rate Q96 * Q96 := le_mulDivUp_mul shares rate Q96 Q96_pos
  have h2 : mulDivUp shares rate Q96 * Q96 ≤
      mulDivUp (mulDivUp shares rate Q96) Q96 rate * rate :=
    le_mulDivUp_mul _ Q96 rate hr
  exact Nat.le_of_mul_le_mul_right (Nat.le_trans h1 h2) hr

/-- Borrowing `assets` (debt shares rounded UP) and immediately repaying those shares
    (assets required rounded UP) ALWAYS costs at least `assets`, for any `rate > 0`. -/
theorem borrow_then_repayShares_no_profit (assets rate : Nat) (hr : 0 < rate) :
    assets ≤ convertToAssetsUp (convertToSharesUp assets rate) rate := by
  unfold convertToAssetsUp convertToSharesUp
  have h1 : assets * Q96 ≤ mulDivUp assets Q96 rate * rate :=
    le_mulDivUp_mul assets Q96 rate hr
  have h2 : mulDivUp assets Q96 rate * rate ≤
      mulDivUp (mulDivUp assets Q96 rate) rate Q96 * Q96 :=
    le_mulDivUp_mul _ rate Q96 Q96_pos
  exact Nat.le_of_mul_le_mul_right (Nat.le_trans h1 h2) Q96_pos

/-- Repaying `assets` via asset amount (debt shares burned rounded DOWN) burns at most
    the shares that borrowing `assets` would mint (rounded UP). -/
theorem repayAssets_shares_le_borrow_shares (assets rate : Nat) :
    convertToSharesDown assets rate ≤ convertToSharesUp assets rate :=
  mulDivDown_le_mulDivUp assets Q96 rate

/-- ERC-4626 spec invariant: `previewRedeem(s) ≤ previewMint(s)`. -/
theorem previewRedeem_le_previewMint (shares rate : Nat) :
    convertToAssetsDown shares rate ≤ convertToAssetsUp shares rate :=
  mulDivDown_le_mulDivUp shares rate Q96

/-- ERC-4626 spec invariant: `previewDeposit(a) ≤ previewWithdraw(a)`. -/
theorem previewDeposit_le_previewWithdraw (assets rate : Nat) :
    convertToSharesDown assets rate ≤ convertToSharesUp assets rate :=
  mulDivDown_le_mulDivUp assets Q96 rate

end V3Vault
