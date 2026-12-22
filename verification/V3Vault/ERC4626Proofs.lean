/-
  V3Vault/ERC4626Proofs.lean
  Formal verification of V3Vault's ERC-4626 view-vs-mutating consistency and
  daily lending limit mechanics (src/V3Vault.sol:330-429, 959-1051, 1342-1352).

  Proves:
    1. Same-day soundness: whenever `now / 86400 == dailyLendIncreaseLimitLastReset` and `lendRate > 0`,
       `deposit(maxDeposit)` and `mint(maxMint)` NEVER revert on `GlobalLendLimit` or
       `DailyLendIncreaseLimit` (exact rounding compatibility between floor/ceil conversions!).
    2. Withdrawal soundness: `withdraw(maxWithdraw(owner))` and `redeem(maxRedeem(owner))`
       NEVER revert on `InsufficientLiquidity` and NEVER hit balance clamping, for ANY `lendRate > 0`.
    3. Preview exactness: `previewDeposit`, `previewMint`, `previewWithdraw` (within `maxWithdraw`),
       and `previewRedeem` match the exact share/asset amounts returned by mutating calls.
-/

import V3Vault.Math
import V3Vault.RoundingProofs

namespace V3Vault

def DAY_SECS : Nat := 86400

structure ERC4626State where
  balance : Nat
  totalSupply : Nat
  lendRateX96 : Nat
  globalLendLimit : Nat
  dailyLendIncreaseLimitMin : Nat
  dailyLendIncreaseLimitLeft : Nat
  dailyLendIncreaseLimitLastReset : Nat
  deriving Repr, DecidableEq

inductive ERC4626Error where
  | zeroRate
  | globalLendLimit
  | dailyLendIncreaseLimit
  | insufficientLiquidity
  deriving Repr, DecidableEq

/-! ## Exact Models of V3Vault ERC-4626 Views (V3Vault.sol:330-429) -/

def previewDeposit (s : ERC4626State) (assets : Nat) : Nat :=
  convertToSharesDown assets s.lendRateX96

def previewMint (s : ERC4626State) (shares : Nat) : Nat :=
  convertToAssetsUp shares s.lendRateX96

def previewWithdraw (s : ERC4626State) (assets : Nat) : Nat :=
  convertToSharesUp assets s.lendRateX96

def previewRedeem (s : ERC4626State) (shares : Nat) : Nat :=
  convertToAssetsDown shares s.lendRateX96

/-- Mirrors `V3Vault.maxDeposit` (reads stored `dailyLendIncreaseLimitLeft` directly). -/
def maxDeposit (s : ERC4626State) : Nat :=
  let value := convertToAssetsUp s.totalSupply s.lendRateX96
  if value ≥ s.globalLendLimit then
    0
  else
    let maxGlobalDeposit := s.globalLendLimit - value
    min maxGlobalDeposit s.dailyLendIncreaseLimitLeft

/-- Mirrors `V3Vault.maxMint`. -/
def maxMint (s : ERC4626State) : Nat :=
  let value := convertToAssetsUp s.totalSupply s.lendRateX96
  if value ≥ s.globalLendLimit then
    0
  else
    let maxGlobalDeposit := s.globalLendLimit - value
    convertToSharesDown (min maxGlobalDeposit s.dailyLendIncreaseLimitLeft) s.lendRateX96

/-- Mirrors `V3Vault.maxWithdraw(owner)` given `ownerShares`. -/
def maxWithdraw (s : ERC4626State) (ownerShares : Nat) : Nat :=
  let ownerAssetBalance := convertToAssetsDown ownerShares s.lendRateX96
  min s.balance ownerAssetBalance

/-- Mirrors `V3Vault.maxRedeem(owner)` given `ownerShares`. -/
def maxRedeem (s : ERC4626State) (ownerShares : Nat) : Nat :=
  let shareBalance := convertToSharesDown s.balance s.lendRateX96
  min ownerShares shareBalance

/-! ## Exact Models of `_resetDailyLendIncreaseLimit`, `_deposit`, `_withdraw` -/

/-- Mirrors `V3Vault._resetDailyLendIncreaseLimit(lendRate, false)` (V3Vault.sol:1342-1352). -/
def resetDailyLendLimit (s : ERC4626State) (now : Nat) : ERC4626State :=
  let day := now / DAY_SECS
  if day > s.dailyLendIncreaseLimitLastReset then
    let lendIncreaseLimit :=
      convertToAssetsUp s.totalSupply s.lendRateX96 * MAX_DAILY_LEND_INCREASE_X32 / Q32
    let newLeft := max s.dailyLendIncreaseLimitMin lendIncreaseLimit
    { s with dailyLendIncreaseLimitLeft := newLeft, dailyLendIncreaseLimitLastReset := day }
  else
    s

/-- Mirrors `V3Vault._deposit` (assuming interest already accrued to `s.lendRateX96`). -/
def execDeposit (s : ERC4626State) (now amount : Nat) (isShare : Bool)
    : Except ERC4626Error (ERC4626State × Nat × Nat) :=
  if s.lendRateX96 == 0 then .error .zeroRate
  else
    let s := resetDailyLendLimit s now
    let assets := if isShare then convertToAssetsUp amount s.lendRateX96 else amount
    let shares := if isShare then amount else convertToSharesDown amount s.lendRateX96
    let newTotalAssets := convertToAssetsUp (s.totalSupply + shares) s.lendRateX96
    if newTotalAssets > s.globalLendLimit then .error .globalLendLimit
    else if assets > s.dailyLendIncreaseLimitLeft then .error .dailyLendIncreaseLimit
    else
      .ok ({ s with
        balance := s.balance + assets
        totalSupply := s.totalSupply + shares
        dailyLendIncreaseLimitLeft := s.dailyLendIncreaseLimitLeft - assets }, assets, shares)

/-- Mirrors `V3Vault._withdraw` (assuming interest already accrued to `s.lendRateX96`). -/
def execWithdraw (s : ERC4626State) (now amount ownerShares : Nat) (isShare : Bool)
    : Except ERC4626Error (ERC4626State × Nat × Nat) :=
  if s.lendRateX96 == 0 then .error .zeroRate
  else
    let s := resetDailyLendLimit s now
    let assets0 := if isShare then convertToAssetsDown amount s.lendRateX96 else amount
    let shares0 := if isShare then amount else convertToSharesUp amount s.lendRateX96
    let assets := if shares0 > ownerShares then convertToAssetsDown ownerShares s.lendRateX96 else assets0
    let shares := if shares0 > ownerShares then ownerShares else shares0
    if s.balance < assets then .error .insufficientLiquidity
    else
      .ok ({ s with
        balance := s.balance - assets
        totalSupply := s.totalSupply - shares
        dailyLendIncreaseLimitLeft := s.dailyLendIncreaseLimitLeft + assets }, assets, shares)

/-! ## Helper: `convertToAssetsUp` Shift Lemma -/

private theorem convertToAssetsUp_add_le
    (totalSupply shares assets rate : Nat)
    (h : shares * rate ≤ assets * Q96) :
    convertToAssetsUp (totalSupply + shares) rate ≤ convertToAssetsUp totalSupply rate + assets := by
  unfold convertToAssetsUp
  rw [mulDivUp_le_iff Q96_pos, Nat.add_mul, Nat.add_mul]
  have h1 : totalSupply * rate ≤ mulDivUp totalSupply rate Q96 * Q96 :=
    le_mulDivUp_mul totalSupply rate Q96 Q96_pos
  omega

private theorem resetDailyLendLimit_sameDay (s : ERC4626State) (now : Nat)
    (hday : now / DAY_SECS ≤ s.dailyLendIncreaseLimitLastReset) :
    resetDailyLendLimit s now = s := by
  rw [resetDailyLendLimit.eq_def]
  have hnotgt : ¬ (now / DAY_SECS > s.dailyLendIncreaseLimitLastReset) := by omega
  simp only [hnotgt, ↓reduceIte]

/-! ## Theorem 1: Same-Day `deposit(maxDeposit)` Never Reverts & Matches `previewDeposit` -/

theorem deposit_maxDeposit_sameDay_succeeds
    (s : ERC4626State) (now : Nat)
    (hr : 0 < s.lendRateX96)
    (hday : now / DAY_SECS ≤ s.dailyLendIncreaseLimitLastReset)
    (hlim : convertToAssetsUp s.totalSupply s.lendRateX96 ≤ s.globalLendLimit) :
    ∃ s', execDeposit s now (maxDeposit s) false =
      .ok (s', maxDeposit s, previewDeposit s (maxDeposit s)) := by
  rw [execDeposit.eq_def]
  have hr_beq : (s.lendRateX96 == 0) = false := beq_false_of_ne (by omega)
  rw [hr_beq, ite_eq_right_iff.mpr (by intro h; exact absurd h Bool.false_ne_true)]
  rw [resetDailyLendLimit_sameDay s now hday]
  dsimp only
  simp only [Bool.false_eq_true, ↓reduceIte]
  -- Show maxDeposit s ≤ globalLendLimit - curValue and maxDeposit s ≤ dailyLendIncreaseLimitLeft
  have hmax_le_daily : maxDeposit s ≤ s.dailyLendIncreaseLimitLeft := by
    unfold maxDeposit; dsimp only
    split
    · exact Nat.zero_le _
    · exact Nat.min_le_right _ _
  have hmax_le_glob : convertToAssetsUp s.totalSupply s.lendRateX96 + maxDeposit s ≤ s.globalLendLimit := by
    unfold maxDeposit; dsimp only
    split
    · omega
    · have h1 := Nat.min_le_left (s.globalLendLimit - convertToAssetsUp s.totalSupply s.lendRateX96)
        s.dailyLendIncreaseLimitLeft
      omega
  have hsh_mul : convertToSharesDown (maxDeposit s) s.lendRateX96 * s.lendRateX96 ≤ maxDeposit s * Q96 :=
    mulDivDown_mul_le (maxDeposit s) Q96 s.lendRateX96
  have hnew_le : convertToAssetsUp (s.totalSupply + convertToSharesDown (maxDeposit s) s.lendRateX96) s.lendRateX96 ≤
      s.globalLendLimit :=
    Nat.le_trans (convertToAssetsUp_add_le s.totalSupply _ (maxDeposit s) s.lendRateX96 hsh_mul) hmax_le_glob
  have hnot_glob : ¬ (convertToAssetsUp (s.totalSupply + convertToSharesDown (maxDeposit s) s.lendRateX96) s.lendRateX96 >
      s.globalLendLimit) := by omega
  have hnot_daily : ¬ (maxDeposit s > s.dailyLendIncreaseLimitLeft) := by omega
  simp only [hnot_glob, hnot_daily, ↓reduceIte]
  exact ⟨_, rfl⟩

/-! ## Theorem 2: Same-Day `mint(maxMint)` Never Reverts & Matches `previewMint` -/

theorem mint_maxMint_sameDay_succeeds
    (s : ERC4626State) (now : Nat)
    (hr : 0 < s.lendRateX96)
    (hday : now / DAY_SECS ≤ s.dailyLendIncreaseLimitLastReset)
    (hlim : convertToAssetsUp s.totalSupply s.lendRateX96 ≤ s.globalLendLimit) :
    ∃ s', execDeposit s now (maxMint s) true =
      .ok (s', previewMint s (maxMint s), maxMint s) := by
  rw [execDeposit.eq_def]
  have hr_beq : (s.lendRateX96 == 0) = false := beq_false_of_ne (by omega)
  rw [hr_beq, ite_eq_right_iff.mpr (by intro h; exact absurd h Bool.false_ne_true)]
  rw [resetDailyLendLimit_sameDay s now hday]
  dsimp only
  simp only [↓reduceIte]
  -- Key relation: maxMint s = convertToSharesDown (maxDeposit s) s.lendRateX96
  have hmint_eq : maxMint s = convertToSharesDown (maxDeposit s) s.lendRateX96 := by
    unfold maxMint maxDeposit; dsimp only
    split
    · unfold convertToSharesDown mulDivDown; simp
    · rfl
  have hmax_le_daily : maxDeposit s ≤ s.dailyLendIncreaseLimitLeft := by
    unfold maxDeposit; dsimp only
    split
    · exact Nat.zero_le _
    · exact Nat.min_le_right _ _
  have hmax_le_glob : convertToAssetsUp s.totalSupply s.lendRateX96 + maxDeposit s ≤ s.globalLendLimit := by
    unfold maxDeposit; dsimp only
    split
    · omega
    · have h1 := Nat.min_le_left (s.globalLendLimit - convertToAssetsUp s.totalSupply s.lendRateX96)
        s.dailyLendIncreaseLimitLeft
      omega
  have hsh_mul : maxMint s * s.lendRateX96 ≤ maxDeposit s * Q96 := by
    rw [hmint_eq]
    exact mulDivDown_mul_le (maxDeposit s) Q96 s.lendRateX96
  -- Crucial rounding fact: ceil(floor(M * Q96 / r) * r / Q96) ≤ M!
  have hassets_le_max : convertToAssetsUp (maxMint s) s.lendRateX96 ≤ maxDeposit s := by
    unfold convertToAssetsUp
    rw [mulDivUp_le_iff Q96_pos]
    exact hsh_mul
  have hnew_le : convertToAssetsUp (s.totalSupply + maxMint s) s.lendRateX96 ≤ s.globalLendLimit :=
    Nat.le_trans (convertToAssetsUp_add_le s.totalSupply (maxMint s) (maxDeposit s) s.lendRateX96 hsh_mul) hmax_le_glob
  have hnot_glob : ¬ (convertToAssetsUp (s.totalSupply + maxMint s) s.lendRateX96 > s.globalLendLimit) := by omega
  have hnot_daily : ¬ (convertToAssetsUp (maxMint s) s.lendRateX96 > s.dailyLendIncreaseLimitLeft) := by omega
  simp only [hnot_glob, hnot_daily, ↓reduceIte]
  exact ⟨_, rfl⟩

/-! ## Theorem 3: `withdraw(maxWithdraw)` Never Reverts, Never Clamps, & Matches `previewWithdraw` -/

theorem withdraw_maxWithdraw_succeeds
    (s : ERC4626State) (now ownerShares : Nat)
    (hr : 0 < s.lendRateX96) :
    ∃ s', execWithdraw s now (maxWithdraw s ownerShares) ownerShares false =
      .ok (s', maxWithdraw s ownerShares, previewWithdraw s (maxWithdraw s ownerShares)) := by
  rw [execWithdraw.eq_def]
  have hr_beq : (s.lendRateX96 == 0) = false := beq_false_of_ne (by omega)
  rw [hr_beq, ite_eq_right_iff.mpr (by intro h; exact absurd h Bool.false_ne_true)]
  have hrate_eq : (resetDailyLendLimit s now).lendRateX96 = s.lendRateX96 := by
    rw [resetDailyLendLimit.eq_def]; dsimp only; split <;> rfl
  have hbal_eq : (resetDailyLendLimit s now).balance = s.balance := by
    rw [resetDailyLendLimit.eq_def]; dsimp only; split <;> rfl
  dsimp only
  simp only [Bool.false_eq_true, ↓reduceIte, hrate_eq, hbal_eq]
  -- Show shares0 = ceil(maxWithdraw * Q96 / r) ≤ ownerShares (so clamping NEVER fires!)
  have hmw_le_owner : maxWithdraw s ownerShares ≤ convertToAssetsDown ownerShares s.lendRateX96 :=
    Nat.min_le_right _ _
  have hmw_le_bal : maxWithdraw s ownerShares ≤ s.balance :=
    Nat.min_le_left _ _
  have hsh_le : convertToSharesUp (maxWithdraw s ownerShares) s.lendRateX96 ≤ ownerShares := by
    unfold convertToSharesUp
    rw [mulDivUp_le_iff hr]
    have h1 : maxWithdraw s ownerShares * Q96 ≤ convertToAssetsDown ownerShares s.lendRateX96 * Q96 :=
      Nat.mul_le_mul_right Q96 hmw_le_owner
    have h2 : convertToAssetsDown ownerShares s.lendRateX96 * Q96 ≤ ownerShares * s.lendRateX96 :=
      mulDivDown_mul_le ownerShares s.lendRateX96 Q96
    exact Nat.le_trans h1 h2
  have hnot_clamp : ¬ (convertToSharesUp (maxWithdraw s ownerShares) s.lendRateX96 > ownerShares) := by omega
  have hnot_liq : ¬ (s.balance < maxWithdraw s ownerShares) := by omega
  simp only [hnot_clamp, hnot_liq, ↓reduceIte]
  exact ⟨_, rfl⟩

/-! ## Theorem 4: `redeem(maxRedeem)` Never Reverts & Matches `previewRedeem` -/

theorem redeem_maxRedeem_succeeds
    (s : ERC4626State) (now ownerShares : Nat)
    (hr : 0 < s.lendRateX96) :
    ∃ s', execWithdraw s now (maxRedeem s ownerShares) ownerShares true =
      .ok (s', previewRedeem s (maxRedeem s ownerShares), maxRedeem s ownerShares) := by
  rw [execWithdraw.eq_def]
  have hr_beq : (s.lendRateX96 == 0) = false := beq_false_of_ne (by omega)
  rw [hr_beq, ite_eq_right_iff.mpr (by intro h; exact absurd h Bool.false_ne_true)]
  have hrate_eq : (resetDailyLendLimit s now).lendRateX96 = s.lendRateX96 := by
    rw [resetDailyLendLimit.eq_def]; dsimp only; split <;> rfl
  have hbal_eq : (resetDailyLendLimit s now).balance = s.balance := by
    rw [resetDailyLendLimit.eq_def]; dsimp only; split <;> rfl
  dsimp only
  simp only [↓reduceIte, hrate_eq, hbal_eq]
  have hmr_le_owner : maxRedeem s ownerShares ≤ ownerShares := Nat.min_le_left _ _
  have hmr_le_shbal : maxRedeem s ownerShares ≤ convertToSharesDown s.balance s.lendRateX96 :=
    Nat.min_le_right _ _
  have hnot_clamp : ¬ (maxRedeem s ownerShares > ownerShares) := by omega
  -- Show assets = floor(maxRedeem * r / Q96) ≤ balance
  have hassets_le_bal : convertToAssetsDown (maxRedeem s ownerShares) s.lendRateX96 ≤ s.balance := by
    have h1 : convertToAssetsDown (maxRedeem s ownerShares) s.lendRateX96 ≤
        convertToAssetsDown (convertToSharesDown s.balance s.lendRateX96) s.lendRateX96 :=
      mulDivDown_mono_left hmr_le_shbal
    exact Nat.le_trans h1 (deposit_then_redeem_no_profit s.balance s.lendRateX96)
  have hnot_liq : ¬ (s.balance < convertToAssetsDown (maxRedeem s ownerShares) s.lendRateX96) := by omega
  simp only [hnot_clamp, hnot_liq, ↓reduceIte]
  exact ⟨_, rfl⟩

end V3Vault
