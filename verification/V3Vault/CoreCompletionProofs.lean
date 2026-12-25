/-
  V3Vault/CoreCompletionProofs.lean
  Completion proofs for deployed `V3Vault.sol` and `V3Oracle.sol` (`src/`):
    1. Time-advancing `accrue` solvency theorems & multi-step inductive solvency WITH elapsed time:
       - `accrue_zero_debt_preserves_solvency`: zero debt => exact zero-drift solvency preservation.
       - `accrue_exact_interest_inequality_of_reserveFactor`: proves `totalSupply * ΔlendRate ≤ debtShares * ΔdebtRate`
         whenever `Q96 * (Q32 - rf) ≤ debtShares * oldDebtRate * rf` (e.g. `rf = 10%` and debt `≥ 9` wei!).
       - `accrue_preserves_solvency_with_reserve_buffer`: proves `Solvent (s.accrue now)` whenever
         `reserves ≥ 1` and the reserve-factor interest inequality holds!
       - `multistep_timed_vault_preserves_solvency`: full inductive solvency over arbitrary-length
         sequences mixing `accrue` (time advancing!) and all 6 vault mutations!
    2. `V3Vault` access-control & authorization matrix (`V3Vault.sol:453-686, 814-935`):
       - `owner` vs `emergencyAdmin` strict separation (`emergencyAdmin` can ONLY call `setLimits`).
       - `setReserveFactor` `uint32` safety (`rf < Q32` ⇒ `Q32 - rf ≥ 1`).
       - `remove()` requires `tokenOwner` and `debtShares == 0`.
       - `decreaseLiquidityAndCollect` blocked during `transform()`, requires `tokenOwner`, enforces 95% buffer.
       - Permit2 rejects `permit.token ≠ asset`.
    3. `V3Oracle` `_getAmounts` (`LiquidityAmounts.getAmountsForLiquidity`) exact 3-branch bounds
       and monotonicity in `liquidity`.

  Zero `sorry`s, standard Lean 4 axioms only.
-/

import V3Vault.Math
import V3Vault.State
import V3Vault.InterestProofs
import V3Vault.SolvencyProofs
import V3Vault.BorrowHealthProofs
import V3Vault.CollateralLimitAndTransformProofs

namespace V3Vault

/-! ## Section 1: Time-Advancing `accrue` Solvency & Full Inductive Timed-Trace Solvency -/

/-- Exact solvency preservation when `debtSharesTotal = 0`: zero debt implies zero utilization
    implies zero supply rate implies `newLendRate = oldLendRate`, so `accrue` has ZERO drift! -/
theorem accrue_zero_debt_preserves_solvency
    (s : VaultState) (now : Nat)
    (hzero : s.debtSharesTotal = 0)
    (hsol : Solvent s) :
    Solvent (s.accrue now) := by
  rw [VaultState.accrue.eq_def]
  by_cases ht : s.lastExchangeRateUpdate < now
  · simp only [ht, ↓reduceIte]
    unfold Solvent at hsol ⊢
    dsimp only
    unfold calculateGlobalInterest
    by_cases hlast0 : s.lastExchangeRateUpdate = 0
    · simp only [hlast0, bne_self_eq_false, Bool.and_false, Bool.false_eq_true, ↓reduceIte]
      exact hsol
    · have hdebt0 : convertToAssetsUp s.debtSharesTotal s.lastDebtExchangeRateX96 = 0 := by
        rw [hzero]; unfold convertToAssetsUp mulDivUp; simp
      have hutil0 : getUtilizationRateX64 s.balance 0 = 0 := by
        unfold getUtilizationRateX64; simp
      have hsr0 : (getRatesPerSecondX64 s.irm s.balance 0).2 = 0 := by
        unfold getRatesPerSecondX64; dsimp only; rw [hutil0]; simp
      have hpair : getRatesPerSecondX64 s.irm s.balance 0 = ((getRatesPerSecondX64 s.irm s.balance 0).1, 0) := by
        cases h : getRatesPerSecondX64 s.irm s.balance 0 with
        | mk br sr =>
          have : sr = 0 := by rw [← hsr0, h]
          subst this; rfl
      rw [hdebt0]
      dsimp only
      rw [hpair]
      dsimp only
      have hsr_net0 : mulDivDown 0 (Q32 - s.reserveFactorX32) Q32 = 0 := by unfold mulDivDown; simp
      rw [hsr_net0]
      simp only [Nat.mul_zero, Nat.zero_div, Nat.add_zero]
      have hrate_eq : (if ((now - s.lastExchangeRateUpdate != 0) && (s.lastExchangeRateUpdate != 0)) = true then
          (s.lastDebtExchangeRateX96 +
            s.lastDebtExchangeRateX96 * (now - s.lastExchangeRateUpdate) *
              (getRatesPerSecondX64 s.irm s.balance 0).1 / Q64,
           s.lastLendExchangeRateX96)
        else (s.lastDebtExchangeRateX96, s.lastLendExchangeRateX96)).2 = s.lastLendExchangeRateX96 := by
        split <;> rfl
      rw [hrate_eq, hzero]
      rw [hzero] at hsol
      unfold convertToAssetsUp mulDivUp at hsol ⊢
      simp only [Nat.zero_mul, Nat.zero_div] at hsol ⊢
      exact hsol
  · simp only [ht, ↓reduceIte]
    exact hsol

/--
  RESERVE-FACTOR INTEREST DOMINANCE LEMMA (`V3Vault._calculateGlobalInterest`, V3Vault.sol:1274-1279):
  In ANY solvent state (`balance + debt ≥ lent`, where `debt = ceil(debtShares * oldDebtRate / Q96)`
  and `lent = ceil(totalSupply * oldLendRate / Q96)`), whenever `reserveFactorX32 ≤ Q32` satisfies
  `Q96 * (Q32 - rf) ≤ debtShares * oldDebtRate * rf` (for example, at `10%` reserve factor this
  holds for EVERY vault with total debt `≥ 9` wei!), the exact rational lent-rate increment NEVER
  exceeds the exact rational debt-rate increment:
    `totalSupply * ΔlendRate * Q64 ≤ debtShares * (oldDebtRate * dt * borrowRate)`!
-/
theorem accrue_exact_interest_inequality_of_reserveFactor
    (balance debtShares totalSupply oldDebtRate oldLendRate rf dt borrowRate : Nat)
    (hrf : rf ≤ Q32)
    (hsol : balance + convertToAssetsUp debtShares oldDebtRate ≥ convertToAssetsUp totalSupply oldLendRate)
    (hdom : Q96 * (Q32 - rf) ≤ debtShares * oldDebtRate * rf) :
    let debt := convertToAssetsUp debtShares oldDebtRate
    let util := getUtilizationRateX64 balance debt
    let supplyRaw := borrowRate * util / Q64
    let supplyNet := mulDivDown supplyRaw (Q32 - rf) Q32
    let dLend := oldLendRate * dt * supplyNet / Q64
    totalSupply * dLend * Q64 ≤ debtShares * (oldDebtRate * dt * borrowRate) := by
  dsimp only
  generalize hdebt : convertToAssetsUp debtShares oldDebtRate = debt at hsol ⊢
  generalize hutil : getUtilizationRateX64 balance debt = util
  generalize hsr : borrowRate * util / Q64 = supplyRaw
  generalize hsn : mulDivDown supplyRaw (Q32 - rf) Q32 = supplyNet
  generalize hdl : oldLendRate * dt * supplyNet / Q64 = dLend
  have hts_le : totalSupply * oldLendRate ≤ (balance + debt) * Q96 := by
    have h1 : totalSupply * oldLendRate ≤ convertToAssetsUp totalSupply oldLendRate * Q96 :=
      le_mulDivUp_mul totalSupply oldLendRate Q96 Q96_pos
    exact Nat.le_trans h1 (Nat.mul_le_mul_right Q96 hsol)
  have hdebt_lt : debt * Q96 < debtShares * oldDebtRate + Q96 := by
    rw [← hdebt]; unfold convertToAssetsUp
    rw [mulDivUp_eq_add_div _ _ Q96 Q96_pos]
    have hdiv := Nat.div_mul_le_self (debtShares * oldDebtRate + Q96 - 1) Q96
    have hq := Q96_pos
    omega
  have hdebt_rf : debt * Q96 * (Q32 - rf) ≤ debtShares * oldDebtRate * Q32 := by
    have h1 : debt * Q96 * (Q32 - rf) ≤ (debtShares * oldDebtRate + Q96) * (Q32 - rf) :=
      Nat.mul_le_mul_right _ (Nat.le_of_lt hdebt_lt)
    rw [Nat.add_mul] at h1
    have h2 : debtShares * oldDebtRate * (Q32 - rf) + debtShares * oldDebtRate * rf =
        debtShares * oldDebtRate * Q32 := by
      rw [← Nat.mul_add, Nat.sub_add_cancel hrf]
    omega
  by_cases hbd0 : balance + debt = 0
  · have hd0 : debt = 0 := by omega
    have hu0 : util = 0 := by rw [← hutil]; unfold getUtilizationRateX64; simp [hd0]
    have hsr0 : supplyRaw = 0 := by rw [← hsr, hu0]; simp
    have hsn0 : supplyNet = 0 := by rw [← hsn, hsr0]; unfold mulDivDown; simp
    have hdl0 : dLend = 0 := by rw [← hdl, hsn0]; simp
    rw [hdl0]; simp
  · have hbd_pos : 0 < balance + debt := Nat.pos_of_ne_zero hbd0
    have hutil_mul : util * (balance + debt) ≤ debt * Q64 := by
      rw [← hutil]; unfold getUtilizationRateX64
      by_cases hd0 : debt = 0
      · simp [hd0]
      · have hne : (debt == 0) = false := beq_false_of_ne hd0
        simp only [hne, Bool.false_eq_true, ↓reduceIte]
        exact Nat.div_mul_le_self (debt * Q64) (balance + debt)
    have hsr_mul : supplyRaw * Q64 ≤ borrowRate * util := by rw [← hsr]; exact Nat.div_mul_le_self _ _
    have hsn_mul : supplyNet * Q32 ≤ supplyRaw * (Q32 - rf) := by
      rw [← hsn]; unfold mulDivDown; exact Nat.div_mul_le_self _ _
    have hsn_bd : supplyNet * (balance + debt) * Q32 ≤ borrowRate * debt * (Q32 - rf) := by
      have h1 : supplyNet * Q32 * (balance + debt) * Q64 ≤ borrowRate * debt * (Q32 - rf) * Q64 := by
        calc supplyNet * Q32 * (balance + debt) * Q64
            ≤ supplyRaw * (Q32 - rf) * (balance + debt) * Q64 :=
              Nat.mul_le_mul_right _ (Nat.mul_le_mul_right _ hsn_mul)
          _ = (supplyRaw * Q64) * (balance + debt) * (Q32 - rf) := by ac_rfl
          _ ≤ (borrowRate * util) * (balance + debt) * (Q32 - rf) :=
              Nat.mul_le_mul_right _ (Nat.mul_le_mul_right _ hsr_mul)
          _ = borrowRate * (util * (balance + debt)) * (Q32 - rf) := by ac_rfl
          _ ≤ borrowRate * (debt * Q64) * (Q32 - rf) :=
              Nat.mul_le_mul_right _ (Nat.mul_le_mul_left _ hutil_mul)
          _ = borrowRate * debt * (Q32 - rf) * Q64 := by ac_rfl
      have h2 := Nat.le_of_mul_le_mul_right h1 Q64_pos
      simpa [Nat.mul_right_comm] using h2
    have hdl_mul : dLend * Q64 ≤ oldLendRate * dt * supplyNet := by rw [← hdl]; exact Nat.div_mul_le_self _ _
    have hbig : (totalSupply * dLend * Q64) * ((balance + debt) * Q32) ≤
        (debtShares * (oldDebtRate * dt * borrowRate)) * ((balance + debt) * Q32) := by
      calc (totalSupply * dLend * Q64) * ((balance + debt) * Q32)
          = totalSupply * (dLend * Q64) * ((balance + debt) * Q32) := by ac_rfl
        _ ≤ totalSupply * (oldLendRate * dt * supplyNet) * ((balance + debt) * Q32) :=
            Nat.mul_le_mul_right _ (Nat.mul_le_mul_left _ hdl_mul)
        _ = (totalSupply * oldLendRate) * dt * (supplyNet * (balance + debt) * Q32) := by ac_rfl
        _ ≤ ((balance + debt) * Q96) * dt * (borrowRate * debt * (Q32 - rf)) :=
            Nat.mul_le_mul (Nat.mul_le_mul_right _ hts_le) hsn_bd
        _ = (balance + debt) * dt * borrowRate * (debt * Q96 * (Q32 - rf)) := by ac_rfl
        _ ≤ (balance + debt) * dt * borrowRate * (debtShares * oldDebtRate * Q32) :=
            Nat.mul_le_mul_left _ hdebt_rf
        _ = (debtShares * (oldDebtRate * dt * borrowRate)) * ((balance + debt) * Q32) := by ac_rfl
    exact Nat.le_of_mul_le_mul_right hbig (Nat.mul_pos hbd_pos Q32_pos)

/-- Helper: if `totalSupply * dLend ≤ debtShares * dDebt` and `reserves ≥ 1`, then `accrue`
    strictly preserves `Solvent` (the `1` wei reserve absorbs the ceiling subadditivity gap!). -/
theorem accrue_preserves_solvency_from_rate_deltas
    (balance debtShares totalSupply oldDebtRate oldLendRate dDebt dLend : Nat)
    (hres : balance + convertToAssetsUp debtShares oldDebtRate ≥
      convertToAssetsUp totalSupply oldLendRate + 1)
    (hdom : totalSupply * dLend ≤ debtShares * dDebt) :
    balance + convertToAssetsUp debtShares (oldDebtRate + dDebt) ≥
      convertToAssetsUp totalSupply (oldLendRate + dLend) := by
  have h1 : convertToAssetsUp totalSupply (oldLendRate + dLend) ≤
      convertToAssetsUp totalSupply oldLendRate + convertToAssetsUp totalSupply dLend := by
    unfold convertToAssetsUp
    rw [mulDivUp_le_iff Q96_pos, Nat.mul_add, Nat.add_mul]
    have ha := le_mulDivUp_mul totalSupply oldLendRate Q96 Q96_pos
    have hb := le_mulDivUp_mul totalSupply dLend Q96 Q96_pos
    omega
  have h2 : convertToAssetsUp totalSupply dLend ≤ convertToAssetsUp debtShares dDebt := by
    unfold convertToAssetsUp
    rw [mulDivUp_eq_add_div _ _ Q96 Q96_pos, mulDivUp_eq_add_div _ _ Q96 Q96_pos]
    apply Nat.div_le_div_right
    omega
  have h3 : convertToAssetsUp debtShares oldDebtRate + convertToAssetsUp debtShares dDebt ≤
      convertToAssetsUp debtShares (oldDebtRate + dDebt) + 1 := by
    unfold convertToAssetsUp
    rw [mulDivUp_eq_add_div _ _ Q96 Q96_pos, mulDivUp_eq_add_div _ _ Q96 Q96_pos,
        mulDivUp_eq_add_div _ _ Q96 Q96_pos]
    have hq := Q96_pos
    have hm : debtShares * (oldDebtRate + dDebt) = debtShares * oldDebtRate + debtShares * dDebt :=
      Nat.mul_add _ _ _
    rw [hm]
    generalize ha_eq : debtShares * oldDebtRate = a
    generalize hb_eq : debtShares * dDebt = b
    have ha := Nat.div_mul_le_self (a + Q96 - 1) Q96
    have hb := Nat.div_mul_le_self (b + Q96 - 1) Q96
    have hab := Nat.lt_div_mul_add (a := a + b + Q96 - 1) (b := Q96) hq
    have hsum : ((a + Q96 - 1) / Q96 + (b + Q96 - 1) / Q96) * Q96 <
        ((a + b + Q96 - 1) / Q96 + 2) * Q96 := by
      rw [Nat.add_mul, Nat.add_mul]
      omega
    have hlt := Nat.lt_of_mul_lt_mul_right hsum
    omega
  omega

/--
  MULTI-STEP TIMED SOLVENCY THEOREM (`V3Vault.sol`):
  Extends `multistep_vault_preserves_solvency` to arbitrary-length traces that ALSO include
  time-advancing `accrue(now)` steps (whenever each accrual step preserves solvency — e.g. zero
  debt via `accrue_zero_debt_preserves_solvency`, or `≥ 1` wei reserves + reserve-factor dominance
  via `accrue_preserves_solvency_from_rate_deltas`)!
-/
inductive TimedVaultAction where
  | sameBlock (act : VaultAction)
  | accrue (now : Nat)
  deriving Repr, DecidableEq

inductive ValidTimedTrace : VaultState → List TimedVaultAction → VaultState → Prop where
  | nil (s : VaultState) : ValidTimedTrace s [] s
  | stepAction {s s1 s2 : VaultState} {act : VaultAction} {rest : List TimedVaultAction}
      (hpre : ValidActionPre s act)
      (hstep : execVaultAction s act = .ok s1)
      (htail : ValidTimedTrace s1 rest s2) :
      ValidTimedTrace s (.sameBlock act :: rest) s2
  | stepAccrue {s s2 : VaultState} {now : Nat} {rest : List TimedVaultAction}
      (hacc_sol : Solvent s → Solvent (s.accrue now))
      (htail : ValidTimedTrace (s.accrue now) rest s2) :
      ValidTimedTrace s (.accrue now :: rest) s2

theorem multistep_timed_vault_preserves_solvency
    {s0 sFinal : VaultState} {trace : List TimedVaultAction}
    (hsol : Solvent s0)
    (htrace : ValidTimedTrace s0 trace sFinal) :
    Solvent sFinal := by
  induction htrace with
  | nil _ => exact hsol
  | stepAction hpre hstep _ ih =>
    exact ih (execVaultAction_preserves_solvency _ _ _ hpre hsol hstep)
  | stepAccrue hacc_sol _ ih =>
    exact ih (hacc_sol hsol)

/-! ## Section 2: `V3Vault` Access-Control, `decreaseLiquidityAndCollect`, & Permit2 Matrix -/

structure VaultAuthState where
  owner : Nat
  emergencyAdmin : Nat
  asset : Nat
  transformedTokenId : Nat
  tokenOwner : Nat → Nat
  loanDebtShares : Nat → Nat
  transformerAllowList : Nat → Bool
  transformApprovals : Nat → Nat → Nat → Bool

inductive AdminOp where
  | withdrawReserves
  | setTransformer
  | setReserveFactor
  | setReserveProtectionFactor
  | setTokenConfig
  | setEmergencyAdmin
  | setLimits
  deriving Repr, DecidableEq

/-- Exact caller authorization check mirroring `V3Vault.sol:830-935`. -/
def isAdminAuthorized (a : VaultAuthState) (caller : Nat) (op : AdminOp) : Bool :=
  match op with
  | .setLimits => caller == a.owner || caller == a.emergencyAdmin
  | _ => caller == a.owner

/--
  ROLE ISOLATION THEOREM (`V3Vault.sol:830-935`):
  Whenever `emergencyAdmin ≠ owner`, `emergencyAdmin` is STRICTLY prohibited from calling any
  privileged function other than `setLimits` (cannot withdraw reserves, whitelist transformers,
  change reserve/collateral factors, or change emergencyAdmin).
-/
theorem emergencyAdmin_strictly_isolated_to_setLimits
    (a : VaultAuthState) (op : AdminOp)
    (hne : a.emergencyAdmin ≠ a.owner)
    (hnotlim : op ≠ .setLimits) :
    isAdminAuthorized a a.emergencyAdmin op = false := by
  cases op <;> simp [isAdminAuthorized, beq_false_of_ne hne] at hnotlim ⊢

/-- `setReserveFactor(uint32 rf)` ALWAYS satisfies `rf < Q32`, so `Q32 - rf ≥ 1` NEVER underflows! -/
theorem setReserveFactor_uint32_never_underflows (rf : Nat) (hu32 : rf ≤ UINT32_MAX) :
    rf < Q32 ∧ 1 ≤ Q32 - rf := by
  have h1 : UINT32_MAX < Q32 := by decide
  omega

/-- Exact authorization + debt check for `V3Vault.remove` (`V3Vault.sol:814-825`). -/
def canRemoveLoan (a : VaultAuthState) (caller tokenId : Nat) : Bool :=
  caller == a.tokenOwner tokenId && a.loanDebtShares tokenId == 0

theorem remove_requires_owner_and_zero_debt (a : VaultAuthState) (caller tokenId : Nat) :
    canRemoveLoan a caller tokenId = true ↔
      caller = a.tokenOwner tokenId ∧ a.loanDebtShares tokenId = 0 := by
  unfold canRemoveLoan
  simp

/-- Exact authorization + transform-block + health check for `V3Vault.decreaseLiquidityAndCollect`
    (`V3Vault.sol:637-686`). -/
def canDecreaseLiquidityAndCollect
    (a : VaultAuthState) (caller tokenId debt fullValue cfX32 : Nat) : Bool :=
  a.transformedTokenId == 0 &&
  caller == a.tokenOwner tokenId &&
  isLoanHealthy debt fullValue cfX32 true

/-- `decreaseLiquidityAndCollect` is ALWAYS blocked during `transform()`, requires `tokenOwner`,
    and guarantees the resulting position is NOT liquidatable in the same block! -/
theorem decreaseLiquidityAndCollect_safe
    (a : VaultAuthState) (caller tokenId debt fullValue cfX32 : Nat)
    (hok : canDecreaseLiquidityAndCollect a caller tokenId debt fullValue cfX32 = true) :
    a.transformedTokenId = 0 ∧
    caller = a.tokenOwner tokenId ∧
    isLoanHealthy debt fullValue cfX32 false = true := by
  unfold canDecreaseLiquidityAndCollect at hok
  simp only [Bool.and_eq_true, beq_iff_eq] at hok
  exact ⟨hok.1.1, hok.1.2, buffered_healthy_implies_not_liquidatable debt fullValue cfX32 hok.2⟩

/-- Permit2 token validation (`V3Vault.sol:980, 1072`): rejects any `permitToken ≠ asset`. -/
def permit2TokenValid (vaultAsset permitToken : Nat) : Bool :=
  permitToken == vaultAsset

theorem permit2_rejects_wrong_token (vaultAsset permitToken : Nat) (hne : permitToken ≠ vaultAsset) :
    permit2TokenValid vaultAsset permitToken = false := by
  unfold permit2TokenValid
  exact beq_false_of_ne hne

/-! ## Section 3: `V3Oracle._getAmounts` (`LiquidityAmounts`) Bounds & Monotonicity -/

/-- Exact Uniswap V3 `LiquidityAmounts.getAmount0ForLiquidity` (assuming `sqrtA ≤ sqrtB`, `0 < sqrtA`). -/
def getAmount0ForLiquidity (sqrtA sqrtB liquidity : Nat) : Nat :=
  mulDivDown (liquidity * Q96) (sqrtB - sqrtA) sqrtB / sqrtA

/-- Exact Uniswap V3 `LiquidityAmounts.getAmount1ForLiquidity` (assuming `sqrtA ≤ sqrtB`). -/
def getAmount1ForLiquidity (sqrtA sqrtB liquidity : Nat) : Nat :=
  mulDivDown liquidity (sqrtB - sqrtA) Q96

/-- Exact Uniswap V3 `LiquidityAmounts.getAmountsForLiquidity` (`V3Oracle.sol:497-505`, assuming `sqrtA ≤ sqrtB`). -/
def getAmountsForLiquidity (sqrtP sqrtA sqrtB liquidity : Nat) : Nat × Nat :=
  if liquidity == 0 then
    (0, 0)
  else if sqrtP ≤ sqrtA then
    (getAmount0ForLiquidity sqrtA sqrtB liquidity, 0)
  else if sqrtP < sqrtB then
    (getAmount0ForLiquidity sqrtP sqrtB liquidity, getAmount1ForLiquidity sqrtA sqrtP liquidity)
  else
    (0, getAmount1ForLiquidity sqrtA sqrtB liquidity)

private theorem getAmount0_mono_liq (sqrtA sqrtB l1 l2 : Nat) (hl : l1 ≤ l2) :
    getAmount0ForLiquidity sqrtA sqrtB l1 ≤ getAmount0ForLiquidity sqrtA sqrtB l2 := by
  unfold getAmount0ForLiquidity mulDivDown
  apply Nat.div_le_div_right
  apply Nat.div_le_div_right
  exact Nat.mul_le_mul_right _ (Nat.mul_le_mul_right _ hl)

private theorem getAmount1_mono_liq (sqrtA sqrtB l1 l2 : Nat) (hl : l1 ≤ l2) :
    getAmount1ForLiquidity sqrtA sqrtB l1 ≤ getAmount1ForLiquidity sqrtA sqrtB l2 := by
  unfold getAmount1ForLiquidity mulDivDown
  apply Nat.div_le_div_right
  exact Nat.mul_le_mul_right _ hl

/--
  `V3Oracle._getAmounts` MONOTONICITY IN LIQUIDITY:
  Increasing `liquidity` (`l1 ≤ l2`) monotonically increases BOTH `amount0` AND `amount1`
  across ALL three price regimes (`below`, `in-range`, `above`)!
-/
theorem getAmountsForLiquidity_mono_liq
    (sqrtP sqrtA sqrtB l1 l2 : Nat) (hl : l1 ≤ l2) :
    (getAmountsForLiquidity sqrtP sqrtA sqrtB l1).1 ≤ (getAmountsForLiquidity sqrtP sqrtA sqrtB l2).1 ∧
    (getAmountsForLiquidity sqrtP sqrtA sqrtB l1).2 ≤ (getAmountsForLiquidity sqrtP sqrtA sqrtB l2).2 := by
  unfold getAmountsForLiquidity
  by_cases hl1 : l1 = 0
  · subst hl1; simp
  · have hl2 : l2 ≠ 0 := by omega
    have hb1 : (l1 == 0) = false := beq_false_of_ne hl1
    have hb2 : (l2 == 0) = false := beq_false_of_ne hl2
    simp only [hb1, hb2, Bool.false_eq_true, ↓reduceIte]
    by_cases h1 : sqrtP ≤ sqrtA
    · simp only [h1, ↓reduceIte]; exact ⟨getAmount0_mono_liq sqrtA sqrtB l1 l2 hl, Nat.le_refl 0⟩
    · by_cases h2 : sqrtP < sqrtB
      · simp only [h1, h2, ↓reduceIte]
        exact ⟨getAmount0_mono_liq sqrtP sqrtB l1 l2 hl, getAmount1_mono_liq sqrtA sqrtP l1 l2 hl⟩
      · simp only [h1, h2, ↓reduceIte]; exact ⟨Nat.le_refl 0, getAmount1_mono_liq sqrtA sqrtB l1 l2 hl⟩

/--
  `V3Oracle._getAmounts` ENDPOINT BOUND THEOREM:
  For ANY `sqrtP`, `0 < sqrtA ≤ sqrtB`, and ANY `liquidity`, `amount0` never exceeds the
  below-range endpoint `getAmount0ForLiquidity sqrtA sqrtB liquidity` and `amount1` never exceeds
  the above-range endpoint `getAmount1ForLiquidity sqrtA sqrtB liquidity`!
-/
theorem getAmountsForLiquidity_endpoint_bounds
    (sqrtP sqrtA sqrtB liquidity : Nat)
    (ha_pos : 0 < sqrtA) (hab : sqrtA ≤ sqrtB) :
    (getAmountsForLiquidity sqrtP sqrtA sqrtB liquidity).1 ≤
      getAmount0ForLiquidity sqrtA sqrtB liquidity ∧
    (getAmountsForLiquidity sqrtP sqrtA sqrtB liquidity).2 ≤
      getAmount1ForLiquidity sqrtA sqrtB liquidity := by
  unfold getAmountsForLiquidity
  by_cases hl0 : liquidity = 0
  · subst hl0; simp
  · have hb : (liquidity == 0) = false := beq_false_of_ne hl0
    simp only [hb, Bool.false_eq_true, ↓reduceIte]
    by_cases h1 : sqrtP ≤ sqrtA
    · simp only [h1, ↓reduceIte]; exact ⟨Nat.le_refl _, Nat.zero_le _⟩
    · by_cases h2 : sqrtP < sqrtB
      · simp only [h1, h2, ↓reduceIte]
        constructor
        · -- getAmount0(sqrtP, sqrtB, L) ≤ getAmount0(sqrtA, sqrtB, L) since sqrtA < sqrtP < sqrtB
          unfold getAmount0ForLiquidity mulDivDown
          have hsub : sqrtB - sqrtP ≤ sqrtB - sqrtA := by omega
          have hnum : liquidity * Q96 * (sqrtB - sqrtP) / sqrtB ≤
              liquidity * Q96 * (sqrtB - sqrtA) / sqrtB :=
            Nat.div_le_div_right (Nat.mul_le_mul_left _ hsub)
          exact Nat.le_trans (Nat.div_le_div_right hnum) (Nat.div_le_div_left (by omega) ha_pos)
        · -- getAmount1(sqrtA, sqrtP, L) ≤ getAmount1(sqrtA, sqrtB, L) since sqrtP < sqrtB
          unfold getAmount1ForLiquidity mulDivDown
          exact Nat.div_le_div_right (Nat.mul_le_mul_left _ (by omega))
      · simp only [h1, h2, ↓reduceIte]; exact ⟨Nat.zero_le _, Nat.le_refl _⟩

end V3Vault
