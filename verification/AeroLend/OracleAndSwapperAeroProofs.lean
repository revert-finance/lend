/-
  AeroLend/OracleAndSwapperAeroProofs.lean
  Formal verification of Aero-branch oracle, swapper, flashloan, and permission contracts:
    1. `Swapper._calculateAmountOutMin` (`src/utils/Swapper.sol:202-222`):
       - Proves NO division-by-zero for ALL `0 < sqrtPriceX96 ≤ UINT160_MAX`.
       - Verifies boundary precision across extreme low/high prices and large inputs.
    2. `V3Oracle._sumMulDiv` (`src/V3Oracle.sol:535-545`):
       - Proves EXACT equality `q1 + q2 + (r1 + r2) / denom = (a * b + c * d) / denom` for ALL `0 < denom ≤ 2^255`.
    3. `V3Oracle._getChainlinkPriceX96` sequencer validation (`sequencerAnswer != 0`):
       - Proves ALL nonzero sequencer answers (`-1`, `1`, `2`, ...) are strictly rejected.
    4. `StockTwapFeed.sol`:
       - Exact Euclidean floor division (`Int.ediv`) for `_meanTick` on wrapped `int56`.
       - Strict freshness/positivity validation of BOTH `stockFeed` & `usdcFeed`, preservation of
         `stockFeed`'s original `updatedAt`, and symmetric deviation bound.
    5. `FlashloanLiquidator.sol`: strict `activeFlashPool` + `activeFlashDataHash` callback authentication.
    6. `AeroGaugeRegistrationCondition.sol`: strict first-time-only canonical Base Aero gauge registration.

  Zero `sorry`s, standard Lean 4 axioms only.
-/

import AeroLend.Math

namespace AeroLend

/-! ## Section 1: Aero `Swapper._calculateAmountOutMin` (`src/utils/Swapper.sol:202-222`) -/

/-- THEOREM (`Swapper.sol:202-222`):
    For ANY valid Uniswap V3 / Slipstream `sqrtPriceX96` (`0 < sqrtPriceX96 ≤ UINT160_MAX`)
    and ANY `uint64` `maxPriceDiffX64` (`≤ UINT64_MAX < Q64`), Aero's 2-branch `_calculateAmountOutMin`
    NEVER divides by zero and NEVER underflows `Q64 - maxPriceDiffX64`!
    (Even when `sqrtPriceX96 < 2^48`, `ratioX192 = sqrtPriceX96^2 ≥ 1`!) -/
theorem aeroCalculateAmountOutMin_never_divByZero
    (swap0For1 : Bool) (amountIn sqrtPriceX96 maxPriceDiffX64 : Nat)
    (hsqrt : 0 < sqrtPriceX96)
    (hdiff : maxPriceDiffX64 ≤ Q64) :
    aeroCalculateAmountOutMin swap0For1 amountIn sqrtPriceX96 maxPriceDiffX64 ≠ .error "div_by_zero" ∧
    aeroCalculateAmountOutMin swap0For1 amountIn sqrtPriceX96 maxPriceDiffX64 ≠ .error "underflow_maxDiff" := by
  unfold aeroCalculateAmountOutMin
  have hnd : ¬ (maxPriceDiffX64 > Q64) := by omega
  have hbs : (sqrtPriceX96 == 0) = false := beq_false_of_ne (by omega)
  simp only [hnd, ↓reduceIte, hbs, Bool.false_eq_true]
  constructor <;> (split <;> split <;> split <;> simp)

/-- Boundary verification of `Swapper._calculateAmountOutMin` across extreme prices and large inputs:
    1. `sqrtPriceX96 = 2^47 < 2^48` with `swap0For1 = true, amountIn = 10^40, maxDiff = 0` yields `31554436208`.
    2. `sqrtPriceX96 = 2^47 < 2^48` with `swap0For1 = false, amountIn = 0` yields `.ok 0`.
    3. `amountIn = 2^192, sqrtPriceX96 = Q96, maxDiff = 0` yields exact `.ok Q192`.
    4. High price `sqrtPriceX96 = 16 * Q96, amountIn = 1, maxDiff = Q64 / 100` yields `.ok 253`. -/
theorem aeroCalculateAmountOutMin_extreme_boundary_examples :
    aeroCalculateAmountOutMin true (10 ^ 40) 140737488355328 0 = .ok 31554436208 ∧
    aeroCalculateAmountOutMin false 0 140737488355328 0 = .ok 0 ∧
    aeroCalculateAmountOutMin true Q192 Q96 0 = .ok Q192 ∧
    aeroCalculateAmountOutMin true 1 (16 * Q96) (Q64 / 100) = .ok 253 := by
  refine ⟨rfl, rfl, rfl, rfl⟩

/-! ## Section 2: `V3Oracle._sumMulDiv` (`src/V3Oracle.sol:535-545`) -/

/-- Exact arithmetic identity for `_sumMulDiv`:
    `(a*b)/d + (c*d')/d + ((a*b)%d + (c*d')%d)/d = (a*b + c*d') / d` for any `d > 0`. -/
theorem sumMulDiv_exact_identity (a b c d denom : Nat) (hd : 0 < denom) :
    (a * b) / denom + (c * d) / denom + ((a * b) % denom + (c * d) % denom) / denom =
      (a * b + c * d) / denom := by
  have h1 : denom * ((a * b) / denom) + (a * b) % denom = a * b := Nat.div_add_mod (a * b) denom
  have h2 : denom * ((c * d) / denom) + (c * d) % denom = c * d := Nat.div_add_mod (c * d) denom
  have hsum : a * b + c * d =
      denom * ((a * b) / denom + (c * d) / denom) + ((a * b) % denom + (c * d) % denom) := by
    rw [Nat.mul_add]
    omega
  rw [hsum, Nat.mul_add_div hd]

/-- THEOREM (`V3Oracle.sol:535-545`):
    Whenever `0 < denom ≤ 2^255`, `r1 + r2 < 2^256` NEVER overflows, and whenever `sumMulDivChecked`
    succeeds with `.ok res`, `res = (a * b + c * d) / denom` EXACTLY! -/
theorem sumMulDiv_never_rem_overflow_of_le_pow255
    (a b c d denom res : Nat)
    (hd : 0 < denom)
    (hdenom : denom ≤ POW2_255)
    (hok : sumMulDivChecked a b c d denom = .ok res) :
    (a * b) % denom + (c * d) % denom < UINT256_MOD ∧
    res = (a * b + c * d) / denom := by
  have hr1 : (a * b) % denom < denom := Nat.mod_lt (a * b) hd
  have hr2 : (c * d) % denom < denom := Nat.mod_lt (c * d) hd
  have hrem_lt : (a * b) % denom + (c * d) % denom < UINT256_MOD := by
    rw [UINT256_MOD_eq_2_POW255]; omega
  unfold sumMulDivChecked at hok
  have hbd : (denom == 0) = false := beq_false_of_ne (by omega)
  simp only [hbd, Bool.false_eq_true, ↓reduceIte] at hok
  split at hok
  · cases hok
  · have hno : ¬ ((a * b) % denom + (c * d) % denom ≥ UINT256_MOD) := by omega
    simp only [hno, ↓reduceIte] at hok
    split at hok
    · cases hok
    · injection hok with hres
      rw [← hres]
      exact ⟨hrem_lt, sumMulDiv_exact_identity a b c d denom hd⟩

/-! ## Section 3: Aero `V3Oracle` Sequencer Non-Zero Validation (`V3Oracle.sol:384`) -/

def aeroSequencerCheck (answer : Int) (startedAt now : Nat) : Except String Unit :=
  if answer != 0 then .error "SequencerDown"
  else if startedAt == 0 || now < startedAt then .error "InvalidSequencer"
  else if now - startedAt ≤ 600 then .error "SequencerGracePeriodNotOver"
  else .ok ()

/-- On `aero`, EVERY non-zero `sequencerAnswer` (including `-1`, `1`, `2`) is strictly rejected
    (fixing the `== 1` edge case present on `main`). -/
theorem aero_sequencer_rejects_all_nonzero (answer : Int) (startedAt now : Nat)
    (hne : answer ≠ 0) :
    aeroSequencerCheck answer startedAt now = .error "SequencerDown" := by
  unfold aeroSequencerCheck
  have hb : (answer != 0) = true := bne_iff_ne.mpr hne
  simp [hb]

/-! ## Section 4: `StockTwapFeed.sol` (`src/oracles/StockTwapFeed.sol`, 102 lines) -/

def MIN_TICK : Int := -887272
def MAX_TICK : Int := 887272

/-- Exact model of `StockTwapFeed._meanTick` (`StockTwapFeed.sol:89-101`). -/
def stockTwapMeanTick (delta : Int) (twapSeconds : Nat) : Except String Int :=
  if twapSeconds == 0 then
    .error "InvalidConfig"
  else
    let period : Int := (twapSeconds : Int)
    let mean0 := Int.tdiv delta period
    let mean := if delta < 0 && Int.tmod delta period != 0 then mean0 - 1 else mean0
    if mean < MIN_TICK || mean > MAX_TICK then
      .error "InvalidRound"
    else
      .ok mean

/-- THEOREM (`StockTwapFeed.sol:96-99`):
    Whenever `stockTwapMeanTick delta twapSeconds = .ok tick`, `tick` equals exact Euclidean
    floor division `Int.ediv delta twapSeconds` AND lies strictly within `[MIN_TICK, MAX_TICK]`! -/
theorem stockTwapMeanTick_eq_ediv_and_in_bounds
    (delta : Int) (twapSeconds : Nat) (tick : Int)
    (hok : stockTwapMeanTick delta twapSeconds = .ok tick) :
    0 < twapSeconds ∧
    tick = Int.ediv delta (twapSeconds : Int) ∧
    MIN_TICK ≤ tick ∧ tick ≤ MAX_TICK ∧
    tick * (twapSeconds : Int) ≤ delta ∧
    delta < (tick + 1) * (twapSeconds : Int) := by
  unfold stockTwapMeanTick at hok
  by_cases hz : twapSeconds = 0
  · simp [hz] at hok
  · have hpos : 0 < twapSeconds := Nat.pos_of_ne_zero hz
    have hbz : (twapSeconds == 0) = false := beq_false_of_ne hz
    simp only [hbz, Bool.false_eq_true, ↓reduceIte] at hok
    let period : Int := (twapSeconds : Int)
    have hp_pos : (0 : Int) < period := by omega
    generalize hm : (if delta < 0 && Int.tmod delta period != 0 then Int.tdiv delta period - 1 else Int.tdiv delta period) = m at hok
    by_cases hoob : (decide (m < MIN_TICK) || decide (m > MAX_TICK)) = true
    · simp [hoob] at hok
    · have hoobf : (decide (m < MIN_TICK) || decide (m > MAX_TICK)) = false := by
        cases hc : (decide (m < MIN_TICK) || decide (m > MAX_TICK)) <;> simp [hc] at hoob ⊢
      simp only [hoobf, Bool.false_eq_true, ↓reduceIte] at hok
      injection hok with htick
      simp only [Bool.or_eq_false_iff, decide_eq_false_iff_not] at hoobf
      have hmin : MIN_TICK ≤ m := by omega
      have hmax : m ≤ MAX_TICK := by omega
      have hdiv_mod : period * Int.tdiv delta period + Int.tmod delta period = delta :=
        Int.mul_tdiv_add_tmod delta period
      have hbounds : m * period ≤ delta ∧ delta < (m + 1) * period := by
        rw [← hm]
        by_cases hneg : delta < 0
        · by_cases hrem0 : Int.tmod delta period = 0
          · have hbf : (Int.tmod delta period != 0) = false := by simp [hrem0]
            simp only [hbf, Bool.and_false, Bool.false_eq_true, ↓reduceIte]
            rw [hrem0, Int.add_zero] at hdiv_mod
            constructor
            · rw [Int.mul_comm]; omega
            · rw [Int.add_mul, Int.one_mul, Int.mul_comm]; omega
          · have hbt : (Int.tmod delta period != 0) = true := bne_iff_ne.mpr hrem0
            have hneg_t : decide (delta < 0) = true := by simp [hneg]
            simp only [hneg_t, hbt, Bool.and_true, ↓reduceIte]
            have hr_nonpos : Int.tmod delta period ≤ 0 := by
              have h := Int.tmod_nonneg period (a := -delta) (by omega)
              rw [Int.neg_tmod] at h; omega
            have hr_gt : -period < Int.tmod delta period := by
              have habs : (Int.tmod delta period).natAbs < period.natAbs := by
                rw [Int.natAbs_tmod]
                exact Nat.mod_lt _ (by omega)
              omega
            constructor
            · rw [Int.sub_mul, Int.one_mul, Int.mul_comm (Int.tdiv delta period) period]; omega
            · have : Int.tdiv delta period - 1 + 1 = Int.tdiv delta period := by omega
              rw [this, Int.mul_comm]; omega
        · have hneg_f : decide (delta < 0) = false := by simp; omega
          simp only [hneg_f, Bool.false_and, Bool.false_eq_true, ↓reduceIte]
          have hr_nonneg : 0 ≤ Int.tmod delta period := Int.tmod_nonneg period (by omega)
          have hr_lt : Int.tmod delta period < period := Int.tmod_lt_of_pos delta hp_pos
          constructor
          · rw [Int.mul_comm]; omega
          · rw [Int.add_mul, Int.one_mul, Int.mul_comm]; omega
      have hed : m = Int.ediv delta period := by
        have hed_mod : period * Int.ediv delta period + Int.emod delta period = delta :=
          Int.mul_ediv_add_emod delta period
        have he_nn : 0 ≤ Int.emod delta period := Int.emod_nonneg delta (by omega)
        have he_lt : Int.emod delta period < period := Int.emod_lt_of_pos delta hp_pos
        have hmul1 : m * period < (Int.ediv delta period + 1) * period := by
          rw [Int.add_mul, Int.one_mul, Int.mul_comm (Int.ediv delta period) period]; omega
        have hmul2 : Int.ediv delta period * period < (m + 1) * period := by
          rw [Int.mul_comm (Int.ediv delta period) period]; omega
        have hle1 : m < Int.ediv delta period + 1 :=
          (Int.mul_lt_mul_right hp_pos).mp hmul1
        have hle2 : Int.ediv delta period < m + 1 :=
          (Int.mul_lt_mul_right hp_pos).mp hmul2
        omega
      rw [← htick]
      exact ⟨hpos, hed, hmin, hmax, hbounds.1, hbounds.2⟩

/-- Exact model of `StockTwapFeed.latestRoundData` (`StockTwapFeed.sol:61-87`). -/
def stockTwapLatestRoundData
    (stockRoundId stockStartedAt stockUpdatedAt stockAnsweredInRound : Nat)
    (stockAnswer usdcAnswer : Int)
    (usdcUpdatedAt maxStockAge maxUsdcAge now observed maxDiffBps : Nat) :
    Except String (Nat × Int × Nat × Nat × Nat) :=
  if stockAnswer ≤ 0 || stockUpdatedAt == 0 || stockUpdatedAt > now || now - stockUpdatedAt > maxStockAge then
    .error "InvalidRound"
  else if usdcAnswer ≤ 0 || usdcUpdatedAt == 0 || usdcUpdatedAt > now || now - usdcUpdatedAt > maxUsdcAge then
    .error "InvalidRound"
  else
    let expected := mulDivDown stockAnswer.toNat 1000000 usdcAnswer.toNat
    let diff := if expected > observed then expected - observed else observed - expected
    if expected == 0 || observed == 0 || diff > mulDivDown expected maxDiffBps 10000 then
      .error "PriceDifferenceExceeded"
    else
      .ok (stockRoundId, stockAnswer, stockStartedAt, stockUpdatedAt, stockAnsweredInRound)

/-- THEOREM (`StockTwapFeed.sol:61-87`):
    `StockTwapFeed.latestRoundData` ALWAYS:
    1. Rejects stale, future, or non-positive answers on BOTH `stockFeed` and `usdcFeed`.
    2. Returns `stockFeed`'s exact original `updatedAt` (never refreshing it with `usdcUpdatedAt`!).
    3. Guarantees `expected > 0`, `observed > 0`, and `|expected - observed| ≤ expected * maxDiffBps / 10000`. -/
theorem stockTwapLatestRoundData_sound
    (sR sS sU sAir : Nat) (sAns uAns : Int)
    (uU maxSA maxUA now obs bps : Nat)
    (rR : Nat) (rAns : Int) (rS rU rAir : Nat)
    (hok : stockTwapLatestRoundData sR sS sU sAir sAns uAns uU maxSA maxUA now obs bps =
      .ok (rR, rAns, rS, rU, rAir)) :
    0 < sAns ∧ 0 < uAns ∧
    sU ≤ now ∧ now - sU ≤ maxSA ∧
    uU ≤ now ∧ now - uU ≤ maxUA ∧
    rU = sU ∧ rAns = sAns ∧
    0 < obs ∧
    0 < mulDivDown sAns.toNat 1000000 uAns.toNat ∧
    (let exp := mulDivDown sAns.toNat 1000000 uAns.toNat
     (if exp > obs then exp - obs else obs - exp) ≤ mulDivDown exp bps 10000) := by
  unfold stockTwapLatestRoundData at hok
  by_cases h1 : (decide (sAns ≤ 0) || (sU == 0) || decide (sU > now) || decide (now - sU > maxSA)) = true
  · simp [h1] at hok
  · have h1f : (decide (sAns ≤ 0) || (sU == 0) || decide (sU > now) || decide (now - sU > maxSA)) = false := by
      cases hc : (decide (sAns ≤ 0) || (sU == 0) || decide (sU > now) || decide (now - sU > maxSA)) <;> simp [hc] at h1 ⊢
    simp only [h1f, Bool.false_eq_true, ↓reduceIte] at hok
    by_cases h2 : (decide (uAns ≤ 0) || (uU == 0) || decide (uU > now) || decide (now - uU > maxUA)) = true
    · simp [h2] at hok
    · have h2f : (decide (uAns ≤ 0) || (uU == 0) || decide (uU > now) || decide (now - uU > maxUA)) = false := by
        cases hc : (decide (uAns ≤ 0) || (uU == 0) || decide (uU > now) || decide (now - uU > maxUA)) <;> simp [hc] at h2 ⊢
      simp only [h2f, Bool.false_eq_true, ↓reduceIte] at hok
      generalize hexp : mulDivDown sAns.toNat 1000000 uAns.toNat = exp at hok
      generalize hdiff : (if exp > obs then exp - obs else obs - exp) = diff at hok
      by_cases h3 : ((exp == 0) || (obs == 0) || decide (diff > mulDivDown exp bps 10000)) = true
      · simp [h3] at hok
      · have h3f : ((exp == 0) || (obs == 0) || decide (diff > mulDivDown exp bps 10000)) = false := by
          cases hc : ((exp == 0) || (obs == 0) || decide (diff > mulDivDown exp bps 10000)) <;> simp [hc] at h3 ⊢
        simp only [h3f, Bool.false_eq_true, ↓reduceIte] at hok
        injection hok with hpair
        have ⟨_, hAnsEq, _, hUEq, _⟩ : rR = sR ∧ rAns = sAns ∧ rS = sS ∧ rU = sU ∧ rAir = sAir := by
          cases hpair; exact ⟨rfl, rfl, rfl, rfl, rfl⟩
        simp only [Bool.or_eq_false_iff, decide_eq_false_iff_not, beq_eq_false_iff_ne] at h1f h2f h3f
        refine ⟨by omega, by omega, by omega, by omega, by omega, by omega, hUEq, hAnsEq, by omega, by omega, ?_⟩
        dsimp only; rw [hdiff]; omega

/-! ## Section 5: `FlashloanLiquidator` & `AeroGaugeRegistrationCondition` Guards -/

/-- Exact callback auth model of Aero `FlashloanLiquidator.uniswapV3FlashCallback`. -/
def flashloanCallbackAuth
    (activePool activeHash caller dataHash : Nat) : Except String Unit :=
  if activePool == 0 || caller != activePool || dataHash != activeHash then
    .error "Unauthorized"
  else
    .ok ()

theorem flashloanCallbackAuth_strict
    (activePool activeHash caller dataHash : Nat)
    (hok : flashloanCallbackAuth activePool activeHash caller dataHash = .ok ()) :
    activePool ≠ 0 ∧ caller = activePool ∧ dataHash = activeHash := by
  unfold flashloanCallbackAuth at hok
  by_cases h1 : activePool = 0
  · simp [h1] at hok
  · by_cases h2 : caller = activePool
    · by_cases h3 : dataHash = activeHash
      · exact ⟨h1, h2, h3⟩
      · have hb3 : (dataHash != activeHash) = true := bne_iff_ne.mpr h3
        simp [hb3] at hok
    · have hb2 : (caller != activePool) = true := bne_iff_ne.mpr h2
      simp [hb2] at hok

/-- Exact envelope & first-time-only guard of `AeroGaugeRegistrationCondition.check` (`src/permissions/AeroGaugeRegistrationCondition.sol:55-96`). -/
def gaugeRegConditionCheck
    (roles manager setGaugeSel chainId caller to value op dataLen loc sz extra sel existingGauge : Nat)
    (canonicalRegistryOk : Bool) : Bool :=
  caller == roles && to == manager && value == 0 && op == 0 && dataLen == 68 &&
  loc == 4 && sz == 32 && extra == 0 && sel == setGaugeSel &&
  chainId == 8453 && existingGauge == 0 && canonicalRegistryOk

theorem gaugeRegConditionCheck_strict_first_time_only
    (roles manager setGaugeSel chainId caller to value op dataLen loc sz extra sel existingGauge : Nat)
    (canonicalRegistryOk : Bool)
    (hok : gaugeRegConditionCheck roles manager setGaugeSel chainId caller to value op dataLen loc sz extra sel existingGauge canonicalRegistryOk = true) :
    caller = roles ∧ to = manager ∧ value = 0 ∧ op = 0 ∧
    sel = setGaugeSel ∧ chainId = 8453 ∧ existingGauge = 0 ∧ canonicalRegistryOk = true := by
  unfold gaugeRegConditionCheck at hok
  simp only [Bool.and_eq_true, beq_iff_eq] at hok
  rcases hok with ⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨h1, h2⟩, h3⟩, h4⟩, _⟩, _⟩, _⟩, _⟩, h9⟩, h10⟩, h11⟩, h12⟩
  exact ⟨h1, h2, h3, h4, h9, h10, h11, h12⟩

end AeroLend
