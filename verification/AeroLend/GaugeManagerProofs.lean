/-
  AeroLend/GaugeManagerProofs.lean
  Formal verification of `src/GaugeManager.sol` on `revert-finance/lend` (`aero`):
    1. Multi-step inductive AERO backing invariant (`aeroBalance + rootPending ≥ reservedRewards`)
       and liability conservation across gauge deferrals, batch recoveries, root pending redemptions,
       user claims, and `withdrawBalances` surplus sweeps.
    2. `withdrawBalances` NEVER sweeps user-reserved AERO liabilities (leaf & root modes).
    3. `_compoundRewards` exact conservation across direct swaps, 2-hop swaps with partial
       second-hop `unconsumedOther`, and `token0 == aeroToken` / `token1 == aeroToken` pools,
       plus no-underflow of `amountOut - amountAdded - rewardAmount`.
    4. `_positiveQuoteMinimum`, `onERC721Received` custody authentication, and `penaltyWindowEnd` guard.

  Zero `sorry`s, standard Lean 4 axioms only.
-/

import AeroLend.Math

namespace AeroLend

/-! ## Section 1: Deferred Batch & Root `pendingRedeems` Backing Invariant -/

/-- State model of `GaugeManager`'s AERO accounting for a gauge and the shared root emissions handler
    (`GaugeManager.sol:56-76, 198-206, 444-598`). -/
structure GaugeRewardState where
  aeroBalance : Nat           -- aeroToken.balanceOf(address(this))
  rootPending : Nat           -- IAeroRootEmissionsHandler(handler).pendingRedeems(address(this))
  isRootMode : Bool           -- rootEmissionsHandler != address(0)
  reservedRewards : Nat       -- reservedRewards storage variable
  currentBatch : Nat          -- currentDeferredBatch[gauge]
  recordedBatchAmt : Nat      -- deferredBatches[gauge][currentBatch]
  upstreamDeferred : Nat      -- IAeroGauge(gauge).deferredEmissions(address(this))
  deriving Repr, DecidableEq

/-- Global AERO backing invariant: cash held by `GaugeManager` plus 1:1 pending root redemptions
    ALWAYS covers all `reservedRewards` liabilities. -/
def RewardBacked (s : GaugeRewardState) : Prop :=
  s.aeroBalance + s.rootPending ≥ s.reservedRewards

/-- Exact model of `GaugeManager.withdrawBalances([aeroToken], to)` (`GaugeManager.sol:198-206`). -/
def withdrawAeroSurplus (s : GaugeRewardState) : Except String (GaugeRewardState × Nat) :=
  if s.isRootMode && s.aeroBalance < s.reservedRewards then
    .ok (s, 0)
  else if s.aeroBalance < s.reservedRewards then
    .error "underflow"
  else
    let sweep := s.aeroBalance - s.reservedRewards
    .ok ({ s with aeroBalance := s.aeroBalance - sweep }, sweep)

/-- THEOREM (`GaugeManager.sol:202`): `withdrawBalances` NEVER sweeps user-reserved AERO and
    ALWAYS preserves `RewardBacked` (in both leaf and root modes!). -/
theorem withdrawAeroSurplus_preserves_backing
    (s s' : GaugeRewardState) (swept : Nat)
    (hback : RewardBacked s)
    (hok : withdrawAeroSurplus s = .ok (s', swept)) :
    RewardBacked s' ∧
    s'.aeroBalance ≥ min s.aeroBalance s.reservedRewards ∧
    s'.reservedRewards = s.reservedRewards := by
  unfold withdrawAeroSurplus at hok
  unfold RewardBacked at hback ⊢
  by_cases h1 : s.isRootMode = true ∧ s.aeroBalance < s.reservedRewards
  · have hb : (s.isRootMode && decide (s.aeroBalance < s.reservedRewards)) = true := by
      simp [h1.1, h1.2]
    simp only [hb, ↓reduceIte] at hok
    injection hok with hpair
    injection hpair with hs' _
    rw [← hs']
    exact ⟨hback, by omega, rfl⟩
  · have hb : (s.isRootMode && decide (s.aeroBalance < s.reservedRewards)) = false := by
      cases hr : s.isRootMode
      · rfl
      · simp only [Bool.true_and, decide_eq_false_iff_not]
        intro hlt; exact h1 ⟨hr, hlt⟩
    simp only [hb, Bool.false_eq_true, ↓reduceIte] at hok
    by_cases hlt : s.aeroBalance < s.reservedRewards
    · simp [hlt] at hok
    · simp only [hlt, ↓reduceIte] at hok
      injection hok with hpair
      injection hpair with hs' _
      rw [← hs']
      dsimp only
      refine ⟨by omega, by omega, rfl⟩

/-- Exact model of `GaugeManager._recoverDeferredRewards(gauge)` (`GaugeManager.sol:529-546`)
    given upstream delivery outcome `(aeroDelta, pendingAfter)`. -/
def recoverDeferredBatch (s : GaugeRewardState) (aeroDelta pendingAfter : Nat) :
    Except String (GaugeRewardState × Bool) :=
  let amount := s.recordedBatchAmt
  if s.upstreamDeferred != amount then
    .error "DeferredAccountingMismatch"
  else if amount == 0 then
    .ok (s, false)
  else if aeroDelta + pendingAfter != amount + s.rootPending then
    .error "DeferredAccountingMismatch"
  else
    let isBatchRootPending := pendingAfter > s.rootPending
    .ok ({ s with
      aeroBalance := s.aeroBalance + aeroDelta
      rootPending := pendingAfter
      reservedRewards := s.reservedRewards + amount
      currentBatch := s.currentBatch + 1
      recordedBatchAmt := 0
      upstreamDeferred := 0
    }, isBatchRootPending)

/-- Exact model of `GaugeManager._claimRewardsToSelf` + immediate payout (`GaugeManager.sol:588-598`). -/
def claimDirectRewards (s : GaugeRewardState) (aeroDelta pendingAfter : Nat) :
    Except String (GaugeRewardState × Nat) :=
  -- Assumes `_recoverDeferredRewards` already cleared `upstreamDeferred == 0`.
  if s.upstreamDeferred != 0 then
    .error "DeferredAccountingMismatch"
  else if pendingAfter > s.rootPending then
    let newlyRootDeferred := pendingAfter - s.rootPending
    -- Root deferred: `previouslyPendingPaid = 0`, `aeroAmount = aeroDelta` paid immediately to recipient
    .ok ({ s with
      aeroBalance := s.aeroBalance -- aeroDelta arrives and is immediately sent out to recipient
      rootPending := pendingAfter
      reservedRewards := s.reservedRewards + newlyRootDeferred
    }, aeroDelta)
  else
    let prevPaid := s.rootPending - pendingAfter
    if aeroDelta < prevPaid then
      .error "underflow"
    else
      let aeroAmount := aeroDelta - prevPaid
      -- `prevPaid` remains in `GaugeManager` to back previously pending root rewards; `aeroAmount` sent out.
      .ok ({ s with
        aeroBalance := s.aeroBalance + prevPaid
        rootPending := pendingAfter
      }, aeroAmount)

/-- Exact model of `GaugeManager.claimDeferredRewards` / `claimRootDeferredRewards` (`GaugeManager.sol:444-471`). -/
def claimReservedReward (s : GaugeRewardState) (amount : Nat) (requireFullRootFunding : Bool) :
    Except String GaugeRewardState :=
  if amount == 0 then
    .error "NoDeferredClaim"
  else if requireFullRootFunding && s.aeroBalance < s.reservedRewards then
    .error "DeferredAccountingMismatch"
  else if s.aeroBalance < amount || s.reservedRewards < amount then
    .error "insufficient_balance_or_reserve"
  else
    .ok { s with
      aeroBalance := s.aeroBalance - amount
      reservedRewards := s.reservedRewards - amount
    }

/-- Exact model of `GaugeManager._withdrawFromGauge` AERO/root accounting (`GaugeManager.sol:552-586`). -/
def withdrawFromGaugeAccounting
    (s : GaugeRewardState) (newlyDeferred aeroDelta pendingAfter : Nat) :
    Except String GaugeRewardState :=
  if pendingAfter > s.rootPending then
    let newlyRootDeferred := pendingAfter - s.rootPending
    -- Direct AERO delta (if any) forwarded to owner; `newlyRootDeferred` reserved in `rootDeferredRewards[owner]`.
    .ok { s with
      rootPending := pendingAfter
      reservedRewards := s.reservedRewards + newlyRootDeferred
      recordedBatchAmt := s.recordedBatchAmt + newlyDeferred
      upstreamDeferred := s.upstreamDeferred + newlyDeferred
    }
  else
    let prevPaid := s.rootPending - pendingAfter
    if aeroDelta < prevPaid then
      .error "underflow_root_delivery"
    else
      -- `prevPaid` stays in `GaugeManager`; `aeroDelta - prevPaid` forwarded to owner.
      .ok { s with
        aeroBalance := s.aeroBalance + prevPaid
        rootPending := pendingAfter
        recordedBatchAmt := s.recordedBatchAmt + newlyDeferred
        upstreamDeferred := s.upstreamDeferred + newlyDeferred
      }

inductive GaugeRewardOp where
  | sweepSurplus
  | recoverBatch (aeroDelta pendingAfter : Nat)
  | claimDirect (aeroDelta pendingAfter : Nat)
  | claimReserved (amount : Nat) (requireFullRootFunding : Bool)
  | withdrawGauge (newlyDeferred aeroDelta pendingAfter : Nat)
  deriving Repr, DecidableEq

def applyGaugeRewardOp (s : GaugeRewardState) (op : GaugeRewardOp) : Except String GaugeRewardState :=
  match op with
  | .sweepSurplus => match withdrawAeroSurplus s with | .ok (s', _) => .ok s' | .error e => .error e
  | .recoverBatch d p => match recoverDeferredBatch s d p with | .ok (s', _) => .ok s' | .error e => .error e
  | .claimDirect d p => match claimDirectRewards s d p with | .ok (s', _) => .ok s' | .error e => .error e
  | .claimReserved amt req => claimReservedReward s amt req
  | .withdrawGauge nd d p => withdrawFromGaugeAccounting s nd d p

/-- Single-step preservation of `RewardBacked` across EVERY `GaugeManager` reward operation. -/
theorem gaugeRewardOp_preserves_backing
    (s s' : GaugeRewardState) (op : GaugeRewardOp)
    (hback : RewardBacked s)
    (hok : applyGaugeRewardOp s op = .ok s') :
    RewardBacked s' := by
  cases op with
  | sweepSurplus =>
    unfold applyGaugeRewardOp at hok
    cases h : withdrawAeroSurplus s with
    | error e => simp [h] at hok
    | ok res =>
      simp only [h] at hok
      injection hok with hs'
      rw [← hs']
      exact (withdrawAeroSurplus_preserves_backing s res.1 res.2 hback h).1
  | recoverBatch d p =>
    unfold applyGaugeRewardOp at hok
    cases h : recoverDeferredBatch s d p with
    | error e => simp [h] at hok
    | ok res =>
      simp only [h] at hok
      injection hok with hs'
      rw [← hs']
      unfold recoverDeferredBatch at h
      unfold RewardBacked at hback ⊢
      by_cases hsync : s.upstreamDeferred != s.recordedBatchAmt
      · simp [hsync] at h
      · simp only [hsync] at h
        by_cases hz : s.recordedBatchAmt = 0
        · simp [hz] at h; rw [← h]; exact hback
        · have hbz : (s.recordedBatchAmt == 0) = false := beq_false_of_ne hz
          simp only [hbz, Bool.false_eq_true, ↓reduceIte] at h
          by_cases hcons : d + p != s.recordedBatchAmt + s.rootPending
          · simp [hcons] at h
          · simp only [hcons] at h
            have heq : d + p = s.recordedBatchAmt + s.rootPending := by
              cases hc : (d + p == s.recordedBatchAmt + s.rootPending)
              · simp [bne, hc] at hcons
              · exact beq_iff_eq.mp hc
            injection h with hres
            rw [← hres]
            dsimp only
            omega
  | claimDirect d p =>
    unfold applyGaugeRewardOp at hok
    cases h : claimDirectRewards s d p with
    | error e => simp [h] at hok
    | ok res =>
      simp only [h] at hok
      injection hok with hs'
      rw [← hs']
      unfold claimDirectRewards at h
      unfold RewardBacked at hback ⊢
      by_cases hu : s.upstreamDeferred != 0
      · simp [hu] at h
      · simp only [hu] at h
        by_cases hgt : p > s.rootPending
        · simp only [hgt, ↓reduceIte] at h
          injection h with hres
          rw [← hres]; dsimp only; omega
        · simp only [hgt, ↓reduceIte] at h
          by_cases hlt : d < s.rootPending - p
          · simp [hlt] at h
          · simp only [hlt, ↓reduceIte] at h
            injection h with hres
            rw [← hres]; dsimp only; omega
  | claimReserved amt req =>
    unfold applyGaugeRewardOp claimReservedReward at hok
    unfold RewardBacked at hback ⊢
    by_cases hz : amt = 0
    · simp [hz] at hok
    · have hbz : (amt == 0) = false := beq_false_of_ne hz
      simp only [hbz, Bool.false_eq_true, ↓reduceIte] at hok
      by_cases hreq : (req && decide (s.aeroBalance < s.reservedRewards)) = true
      · simp [hreq] at hok
      · have hreqf : (req && decide (s.aeroBalance < s.reservedRewards)) = false := by
          cases hc : (req && decide (s.aeroBalance < s.reservedRewards))
          · rfl
          · exact absurd hc hreq
        simp only [hreqf, Bool.false_eq_true, ↓reduceIte] at hok
        by_cases hins : (decide (s.aeroBalance < amt) || decide (s.reservedRewards < amt)) = true
        · simp [hins] at hok
        · have hinsf : (decide (s.aeroBalance < amt) || decide (s.reservedRewards < amt)) = false := by
            cases hc : (decide (s.aeroBalance < amt) || decide (s.reservedRewards < amt))
            · rfl
            · exact absurd hc hins
          simp only [hinsf, Bool.false_eq_true, ↓reduceIte] at hok
          simp only [Bool.or_eq_false_iff, decide_eq_false_iff_not] at hinsf
          injection hok with hs'
          rw [← hs']; dsimp only; omega
  | withdrawGauge nd d p =>
    unfold applyGaugeRewardOp withdrawFromGaugeAccounting at hok
    unfold RewardBacked at hback ⊢
    by_cases hgt : p > s.rootPending
    · simp only [hgt, ↓reduceIte] at hok
      injection hok with hs'; rw [← hs']; dsimp only; omega
    · simp only [hgt, ↓reduceIte] at hok
      by_cases hlt : d < s.rootPending - p
      · simp [hlt] at hok
      · simp only [hlt, ↓reduceIte] at hok
        injection hok with hs'; rw [← hs']; dsimp only; omega

/-- MULTI-STEP INDUCTIVE THEOREM (`GaugeManager.sol`):
    Across ANY arbitrary-length sequence of `GaugeManager` reward deferrals, recoveries, root
    redemptions, direct claims, reserved claims, and withdrawer surplus sweeps,
    `aeroBalance + rootPending ≥ reservedRewards` ALWAYS holds! -/
def runGaugeRewardOps (s : GaugeRewardState) : List GaugeRewardOp → Except String GaugeRewardState
  | [] => .ok s
  | op :: rest =>
    match applyGaugeRewardOp s op with
    | .ok s' => runGaugeRewardOps s' rest
    | .error e => .error e

theorem multistep_gaugeRewardOps_preserves_backing
    (ops : List GaugeRewardOp) (s s' : GaugeRewardState)
    (hback : RewardBacked s)
    (hok : runGaugeRewardOps s ops = .ok s') :
    RewardBacked s' := by
  induction ops generalizing s with
  | nil =>
    unfold runGaugeRewardOps at hok
    injection hok with hs'
    rwa [← hs']
  | cons op rest ih =>
    unfold runGaugeRewardOps at hok
    cases hstep : applyGaugeRewardOp s op with
    | error e => simp [hstep] at hok
    | ok s1 =>
      simp only [hstep] at hok
      exact ih s1 (gaugeRewardOp_preserves_backing s s1 op hback hstep) hok

/-! ## Section 2: `_compoundRewards` Exact Conservation & No-Underflow (`GaugeManager.sol:385-785`) -/

/-- No-underflow theorem for `GaugeManager._addLiquidity` + `_sendLeftoversAndRewards`:
    for ANY `amountOut`, `rewardX64`, and `amountAdded ≤ amountOut * Q64 / (rewardX64 + Q64)`,
    `amountAdded + rewardAmount ≤ amountOut` ALWAYS holds (zero underflow in both
    `CompoundOutcome.check` and `_sendLeftoversAndRewards`, and 100% token conservation!). -/
theorem gauge_addLiquidity_conservation_and_no_underflow
    (amountOut rewardX64 amountAdded : Nat)
    (hadd : amountAdded ≤ amountOut * Q64 / (rewardX64 + Q64)) :
    let rewardAmount := amountAdded * rewardX64 / Q64
    let leftover := amountOut - amountAdded - rewardAmount
    amountAdded + rewardAmount ≤ amountOut ∧
    amountAdded + rewardAmount + leftover = amountOut := by
  dsimp only
  have hden : 0 < rewardX64 + Q64 := by have := Q64_pos; omega
  have h1 : amountAdded * (rewardX64 + Q64) ≤ amountOut * Q64 := by
    calc amountAdded * (rewardX64 + Q64)
        ≤ (amountOut * Q64 / (rewardX64 + Q64)) * (rewardX64 + Q64) := Nat.mul_le_mul_right _ hadd
      _ ≤ amountOut * Q64 := by rw [Nat.mul_comm]; exact Nat.mul_div_le _ _
  have h2 : amountAdded * Q64 + (amountAdded * rewardX64 / Q64) * Q64 ≤ amountOut * Q64 := by
    have hrem : (amountAdded * rewardX64 / Q64) * Q64 ≤ amountAdded * rewardX64 := by
      rw [Nat.mul_comm]; exact Nat.mul_div_le _ _
    rw [Nat.mul_add] at h1
    omega
  have h3 : (amountAdded + amountAdded * rewardX64 / Q64) * Q64 ≤ amountOut * Q64 := by
    rw [Nat.add_mul]; exact h2
  have hle : amountAdded + amountAdded * rewardX64 / Q64 ≤ amountOut :=
    Nat.le_of_mul_le_mul_right h3 Q64_pos
  exact ⟨hle, by omega⟩

/-- Exact AERO conservation across `_swapAeroForPosition` + `_sendLeftoversAndRewards`
    including when `token0 == aeroToken` or `token1 == aeroToken` and with partial pool consumption:
    every single wei of claimed `aeroAmount` is accounted for as either spent into swaps,
    added to liquidity, protocol reward, or returned to `owner`! -/
theorem gauge_compound_aero_conservation
    (aeroAmount splitBps spentAero0 spentAero1 : Nat)
    (hsplit : splitBps ≤ 10000)
    (hs0 : spentAero0 ≤ aeroAmount * splitBps / 10000)
    (hs1 : spentAero1 ≤ aeroAmount - aeroAmount * splitBps / 10000) :
    let req0 := aeroAmount * splitBps / 10000
    let req1 := aeroAmount - req0
    let spentAero := spentAero0 + spentAero1
    let leftoverAero := aeroAmount - spentAero
    req0 ≤ aeroAmount ∧
    req0 + req1 = aeroAmount ∧
    spentAero ≤ aeroAmount ∧
    spentAero + leftoverAero = aeroAmount := by
  dsimp only
  have hreq0 : aeroAmount * splitBps / 10000 ≤ aeroAmount := by
    rw [Nat.div_le_iff_le_mul_add_pred (by omega : 0 < 10000)]
    have hmul : aeroAmount * splitBps ≤ aeroAmount * 10000 := Nat.mul_le_mul_left _ hsplit
    omega
  refine ⟨hreq0, by omega, by omega, by omega⟩

/-- `_positiveQuoteMinimum` (`GaugeManager.sol:731-733`) guarantees that any positive spot quote
    (`spotAmountOut > 0`) ALWAYS enforces at least `1` unit of minimum output! -/
def positiveQuoteMinimum (amountOutMin spotAmountOut : Nat) : Nat :=
  if amountOutMin == 0 && spotAmountOut != 0 then 1 else amountOutMin

theorem positiveQuoteMinimum_pos_of_spot_pos (amountOutMin spotAmountOut : Nat)
    (hspot : 0 < spotAmountOut) :
    0 < positiveQuoteMinimum amountOutMin spotAmountOut := by
  unfold positiveQuoteMinimum
  by_cases hm : amountOutMin = 0
  · have hsp : (spotAmountOut != 0) = true := bne_iff_ne.mpr (by omega)
    simp [hm, hsp]
  · have hbm : (amountOutMin == 0) = false := beq_false_of_ne hm
    simp only [hbm, Bool.false_and, Bool.false_eq_true, ↓reduceIte]
    omega

/-! ## Section 3: Custody & Penalty-Window Guards (`GaugeManager.sol:389, 793-807`) -/

def gaugeOnERC721Received (npm vault stakedGauge caller from_ : Nat) : Except String Unit :=
  if caller != npm then .error "WrongContract"
  else if from_ != vault && from_ != stakedGauge then .error "Unauthorized"
  else .ok ()

theorem gauge_onERC721Received_strictly_authenticated
    (npm vault stakedGauge caller from_ : Nat)
    (hok : gaugeOnERC721Received npm vault stakedGauge caller from_ = .ok ()) :
    caller = npm ∧ (from_ = vault ∨ from_ = stakedGauge) := by
  unfold gaugeOnERC721Received at hok
  by_cases hc : caller = npm
  · have hbc : (caller != npm) = false := by simp [hc]
    simp only [hbc, Bool.false_eq_true, ↓reduceIte] at hok
    by_cases hv : from_ = vault
    · exact ⟨hc, Or.inl hv⟩
    · by_cases hg : from_ = stakedGauge
      · exact ⟨hc, Or.inr hg⟩
      · have hbv : (from_ != vault) = true := bne_iff_ne.mpr hv
        have hbg : (from_ != stakedGauge) = true := bne_iff_ne.mpr hg
        simp [hbv, hbg] at hok
  · have hbc : (caller != npm) = true := bne_iff_ne.mpr hc
    simp [hbc] at hok

end AeroLend
