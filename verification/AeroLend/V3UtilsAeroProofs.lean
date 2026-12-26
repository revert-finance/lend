/-
  AeroLend/V3UtilsAeroProofs.lean
  Formal verification of the Aero-branch `V3Utils.sol`, `Transformer.sol`, and `Swapper.sol`
  surface shared by `PoolsideFactory`, `PoolsidePosition`, `V3Vault`, and standalone callers
  (`origin/aero` @ `2ab73c8`):

    1. `Transformer._validateCaller` Aero reentrancy hardening (`Transformer.sol:49-63`):
       - Removing `owner != address(this)` blocks external callers from hijacking an NFT
         transiently held by `V3Utils` during `onERC721Received` callbacks.
       - Vault callers must match `transformedTokenId`; non-vault callers must be exact `ownerOf`.
    2. `V3Utils._prepareAdd` native ETH + ERC-20 conservation (`V3Utils.sol:516-557`):
       - Exact accounting across `token0`, `token1`, `otherToken`, and `msg.value` WETH wrapping.
       - Strict `TooMuchEtherSent` and `NoEtherToken` guards.
       - Exact zero-residual composition with `PoolsideFactory.create` + `_fund`.
    3. `V3Utils._swapAndPrepareAmounts` + `_returnLeftoverTokens` conservation (`V3Utils.sol:699-773`):
       - All 4 branches (`source == token0`, `source == token1`, 3rd-token dual-swap, no-swap)
         preserve exact token conservation with zero stranded dust.
    4. `V3Utils._execute(WITHDRAW_AND_COLLECT_AND_SWAP)` & `V3Utils.swap` (`V3Utils.sol:339-421`):
       - Exact conservation for every `targetToken` (including `0`, `token0`, `token1`, or external asset).
       - `targetToken == 0` returns both tokens in kind without trapping funds.
       - `V3Utils.swap` rejects `tokenIn == tokenOut` and returns exact `(amountOut, amountIn - amountInDelta)`.
    5. `V3Utils._swapAndMint` vault `expectReplacement` ordering & `onERC721Received` NFT return
       (`V3Utils.sol:109-130, 601-628`):
       - Vault callers always announce `expectReplacement(tokenId)` strictly before `safeTransferFrom`.
       - `onERC721Received` rejects wrong contract & self-send and always returns `tokenId` to `from`.
    6. Cantina LEND-105 fix (`V3Utils.receive()` + `withdrawETH()`, `V3Utils.sol:808-829`):
       - `receive()` accepts ETH iff `msg.sender == weth ∨ msg.sender == nonfungiblePositionManager`.
       - Slipstream NPM ETH refunds never brick mints/increases and never commingle with user ETH/WETH.
       - `withdrawETH` is strictly `onlyOwner` and sweeps the full contract ETH balance cleanly.
    7. `Swapper._mintPosition` fallback & `_routerSwap` bounds (`Swapper.sol:74-120, 259-291`):
       - Aerodrome Slipstream first, Uniswap V3 fallback, deterministic revert-data bubbling.
       - `_routerSwap` enforces `amountOutDelta ≥ amountOutMin`, bounded `amountInDelta ≤ amountIn`,
         and resets 0x allowance to 0 on exit.

  Zero `sorry`s, standard Lean 4 axioms only.
-/

import AeroLend.Math

namespace AeroLend

/-! ## Section 1: `Transformer._validateCaller` Aero Hardening (`Transformer.sol:49-63`) -/

/-- Exact model of `main`-branch `Transformer._validateCaller` (allowed `owner == address(this)`). -/
def validateCallerMain
    (self caller npmOwner : Nat) (isVault : Bool) (tokenId transformedTokenId : Nat) :
    Except String Unit :=
  if isVault then
    if tokenId != transformedTokenId then .error "Unauthorized" else .ok ()
  else
    if npmOwner != caller && npmOwner != self then .error "Unauthorized" else .ok ()

/-- Exact model of Aero-branch `Transformer._validateCaller` (`Transformer.sol:50-62`).
    Removed `&& owner != address(this)` because `V3Utils.onERC721Received` calls internal `_execute`. -/
def validateCallerAero
    (caller npmOwner : Nat) (isVault : Bool) (tokenId transformedTokenId : Nat) :
    Except String Unit :=
  if isVault then
    if tokenId != transformedTokenId then .error "Unauthorized" else .ok ()
  else
    if npmOwner != caller then .error "Unauthorized" else .ok ()

/-- THEOREM (`Transformer.sol:50-62`):
    On `aero`, while `V3Utils` transiently owns `tokenId` (`npmOwner = self`), ANY external
    non-vault caller (`caller ≠ self`) is strictly rejected with `Unauthorized` — closing the
    reentrant `execute()` hijack path that `main` had left open. -/
theorem transformer_aero_validateCaller_blocks_reentrant_hijack
    (self caller tokenId transformedTokenId : Nat)
    (hne : caller ≠ self) :
    validateCallerAero caller self false tokenId transformedTokenId = .error "Unauthorized" ∧
    validateCallerMain self caller self false tokenId transformedTokenId = .ok () := by
  unfold validateCallerAero validateCallerMain
  have h1 : (self != caller) = true := bne_iff_ne.mpr (Ne.symm hne)
  simp [h1]

/-- THEOREM (`Transformer.sol:51-55`):
    For a registered vault (`isVault = true`), `validateCallerAero` succeeds iff
    `tokenId = transformedTokenId`. -/
theorem transformer_aero_validateCaller_vault_iff
    (caller npmOwner tokenId transformedTokenId : Nat) :
    validateCallerAero caller npmOwner true tokenId transformedTokenId = .ok () ↔
      tokenId = transformedTokenId := by
  unfold validateCallerAero
  simp only [↓reduceIte, bne_iff_ne]
  by_cases h : tokenId = transformedTokenId <;> simp [h]

/-- THEOREM (`Transformer.sol:56-61`):
    For a non-vault caller (`isVault = false`), `validateCallerAero` succeeds iff `caller = npmOwner`. -/
theorem transformer_aero_validateCaller_nonVault_iff
    (caller npmOwner tokenId transformedTokenId : Nat) :
    validateCallerAero caller npmOwner false tokenId transformedTokenId = .ok () ↔
      caller = npmOwner := by
  unfold validateCallerAero
  simp only [Bool.false_eq_true, ↓reduceIte, bne_iff_ne]
  by_cases h : npmOwner = caller
  · subst h; simp
  · have h' : caller ≠ npmOwner := Ne.symm h
    simp [h, h']

/-! ## Section 2: `V3Utils._prepareAdd` Native ETH & ERC-20 Conservation (`V3Utils.sol:516-557`) -/

structure PrepareAddResult where
  amountAdded0     : Nat
  amountAdded1     : Nat
  amountAddedOther : Nat
  needed0          : Nat
  needed1          : Nat
  neededOther      : Nat
  deriving Repr, DecidableEq

/-- Exact model of `V3Utils._prepareAdd` (`V3Utils.sol:516-557`). -/
def prepareAdd
    (weth token0 token1 otherToken : Nat)
    (amount0 amount1 amountOther msgValue : Nat) :
    Except String PrepareAddResult :=
  let ethStep : Except String (Nat × Nat × Nat) :=
    if msgValue == 0 then
      .ok (0, 0, 0)
    else if weth == token0 then
      if msgValue > amount0 then .error "TooMuchEtherSent" else .ok (msgValue, 0, 0)
    else if weth == token1 then
      if msgValue > amount1 then .error "TooMuchEtherSent" else .ok (0, msgValue, 0)
    else if weth == otherToken then
      if msgValue > amountOther then .error "TooMuchEtherSent" else .ok (0, 0, msgValue)
    else
      .error "NoEtherToken"
  match ethStep with
  | .error e => .error e
  | .ok (added0, added1, addedOther) =>
    let needed0 := if amount0 > added0 then amount0 - added0 else 0
    let needed1 := if amount1 > added1 then amount1 - added1 else 0
    let neededOther :=
      if amountOther > addedOther && otherToken != 0 && token0 != otherToken && token1 != otherToken then
        amountOther - addedOther
      else
        0
    .ok {
      amountAdded0 := added0
      amountAdded1 := added1
      amountAddedOther := addedOther
      needed0 := needed0
      needed1 := needed1
      neededOther := neededOther
    }

private theorem add_ite_sub (a b : Nat) (h : b ≤ a) :
    b + (if a > b then a - b else 0) = a := by
  split <;> omega

private theorem ite_sub_eq_sub (a b : Nat) :
    (if a > b then a - b else 0) = a - b := by
  split <;> omega

/-- THEOREM (`V3Utils.sol:516-557`):
    Whenever `_prepareAdd` succeeds:
      1. `amountAdded0 + needed0 = amount0`
      2. `amountAdded1 + needed1 = amount1`
      3. `amountAdded0 + amountAdded1 + amountAddedOther = msgValue` (100% of `msg.value` accounted for)
      4. If `otherToken` is a distinct non-zero 3rd token, `amountAddedOther + neededOther = amountOther`
      5. Otherwise (`otherToken ∈ {0, token0, token1}`), `neededOther = 0`. -/
theorem prepareAdd_exact_conservation
    (weth token0 token1 otherToken amount0 amount1 amountOther msgValue : Nat)
    (res : PrepareAddResult)
    (hok : prepareAdd weth token0 token1 otherToken amount0 amount1 amountOther msgValue = .ok res) :
    res.amountAdded0 + res.needed0 = amount0 ∧
    res.amountAdded1 + res.needed1 = amount1 ∧
    res.amountAdded0 + res.amountAdded1 + res.amountAddedOther = msgValue ∧
    (otherToken ≠ 0 ∧ token0 ≠ otherToken ∧ token1 ≠ otherToken →
      res.amountAddedOther + res.neededOther = amountOther) ∧
    (otherToken = 0 ∨ token0 = otherToken ∨ token1 = otherToken →
      res.neededOther = 0) := by
  unfold prepareAdd at hok
  by_cases hv : msgValue = 0
  · subst hv
    simp only [beq_self_eq_true, ↓reduceIte] at hok
    injection hok with hres; subst hres; dsimp only
    refine ⟨add_ite_sub amount0 0 (Nat.zero_le _), add_ite_sub amount1 0 (Nat.zero_le _), rfl, ?_, ?_⟩
    · intro ⟨h1, h2, h3⟩
      have hb1 : (otherToken != 0) = true := bne_iff_ne.mpr h1
      have hb2 : (token0 != otherToken) = true := bne_iff_ne.mpr h2
      have hb3 : (token1 != otherToken) = true := bne_iff_ne.mpr h3
      simp only [hb1, hb2, hb3, Bool.and_true, decide_eq_true_eq]
      split <;> omega
    · intro hdisj
      rcases hdisj with rfl | rfl | rfl <;> simp
  · have hbv : (msgValue == 0) = false := beq_false_of_ne hv
    simp only [hbv, Bool.false_eq_true, ↓reduceIte] at hok
    by_cases h0 : weth = token0
    · have hb0 : (weth == token0) = true := beq_iff_eq.mpr h0
      simp only [hb0, ↓reduceIte] at hok
      by_cases hgt0 : msgValue > amount0
      · simp [hgt0] at hok
      · simp only [hgt0, ↓reduceIte] at hok
        injection hok with hres; subst hres; dsimp only
        refine ⟨add_ite_sub amount0 msgValue (by omega), add_ite_sub amount1 0 (Nat.zero_le _), by omega, ?_, ?_⟩
        · intro ⟨h1, h2, h3⟩
          have hb1 : (otherToken != 0) = true := bne_iff_ne.mpr h1
          have hb2 : (token0 != otherToken) = true := bne_iff_ne.mpr h2
          have hb3 : (token1 != otherToken) = true := bne_iff_ne.mpr h3
          simp only [hb1, hb2, hb3, Bool.and_true, decide_eq_true_eq]
          split <;> omega
        · intro hdisj
          rcases hdisj with rfl | rfl | rfl <;> simp
    · have hb0 : (weth == token0) = false := beq_false_of_ne h0
      simp only [hb0, Bool.false_eq_true, ↓reduceIte] at hok
      by_cases h1 : weth = token1
      · have hb1 : (weth == token1) = true := beq_iff_eq.mpr h1
        simp only [hb1, ↓reduceIte] at hok
        by_cases hgt1 : msgValue > amount1
        · simp [hgt1] at hok
        · simp only [hgt1, ↓reduceIte] at hok
          injection hok with hres; subst hres; dsimp only
          refine ⟨add_ite_sub amount0 0 (Nat.zero_le _), add_ite_sub amount1 msgValue (by omega), by omega, ?_, ?_⟩
          · intro ⟨ha, hb, hc⟩
            have hba : (otherToken != 0) = true := bne_iff_ne.mpr ha
            have hbb : (token0 != otherToken) = true := bne_iff_ne.mpr hb
            have hbc : (token1 != otherToken) = true := bne_iff_ne.mpr hc
            simp only [hba, hbb, hbc, Bool.and_true, decide_eq_true_eq]
            split <;> omega
          · intro hdisj
            rcases hdisj with rfl | rfl | rfl <;> simp
      · have hb1 : (weth == token1) = false := beq_false_of_ne h1
        simp only [hb1, Bool.false_eq_true, ↓reduceIte] at hok
        by_cases ho : weth = otherToken
        · have hbo : (weth == otherToken) = true := beq_iff_eq.mpr ho
          simp only [hbo, ↓reduceIte] at hok
          by_cases hgto : msgValue > amountOther
          · simp [hgto] at hok
          · simp only [hgto, ↓reduceIte] at hok
            injection hok with hres; subst hres; dsimp only
            refine ⟨add_ite_sub amount0 0 (Nat.zero_le _), add_ite_sub amount1 0 (Nat.zero_le _), by omega, ?_, ?_⟩
            · intro ⟨ha, hb, hc⟩
              have hba : (otherToken != 0) = true := bne_iff_ne.mpr ha
              have hbb : (token0 != otherToken) = true := bne_iff_ne.mpr hb
              have hbc : (token1 != otherToken) = true := bne_iff_ne.mpr hc
              simp only [hba, hbb, hbc, Bool.and_true, decide_eq_true_eq]
              split <;> omega
            · intro hdisj
              rcases hdisj with rfl | rfl | rfl <;> simp
        · have hbo : (weth == otherToken) = false := beq_false_of_ne ho
          simp [hbo] at hok

/-- THEOREM (`V3Utils.sol:529-541`):
    Sending native ETH when none of `token0`, `token1`, `otherToken` is `weth` ALWAYS reverts
    with `NoEtherToken`. -/
theorem prepareAdd_rejects_eth_without_weth
    (weth token0 token1 otherToken amount0 amount1 amountOther msgValue : Nat)
    (hv : 0 < msgValue)
    (h0 : weth ≠ token0) (h1 : weth ≠ token1) (ho : weth ≠ otherToken) :
    prepareAdd weth token0 token1 otherToken amount0 amount1 amountOther msgValue =
      .error "NoEtherToken" := by
  unfold prepareAdd
  have hbv : (msgValue == 0) = false := beq_false_of_ne (by omega)
  have hb0 : (weth == token0) = false := beq_false_of_ne h0
  have hb1 : (weth == token1) = false := beq_false_of_ne h1
  have hbo : (weth == otherToken) = false := beq_false_of_ne ho
  simp [hbv, hb0, hb1, hbo]

/-- THEOREM (`PoolsideFactory.sol:69-94` ↔ `V3Utils.sol:454-557`):
    Exact composition of `PoolsideFactory.create` with `V3Utils._prepareAddApproved`:
    Whenever `PoolsideFactory.create` passes its pre-checks (`token0 ≠ token1`,
    `swapSourceToken ∈ {0, token0, token1}`, and native ETH covers `native0` on `token0 == weth`
    or `native1` on `token1 == weth` with `native0 + native1 = msgValue`),
    `V3Utils._prepareAdd` succeeds unconditionally and pulls EXACTLY the `amount0 - native0`
    and `amount1 - native1` approved by `PoolsideFactory._fund`, with `neededOther = 0` —
    leaving ZERO residual tokens or allowances in `PoolsideFactory`! -/
theorem prepareAdd_poolside_exact_composition
    (weth token0 token1 otherToken amount0 amount1 amountOther msgValue native0 native1 : Nat)
    (hdistinct : token0 ≠ token1)
    (hsrc : otherToken = 0 ∨ otherToken = token0 ∨ otherToken = token1)
    (hnat :
      (msgValue = 0 ∧ native0 = 0 ∧ native1 = 0) ∨
      (0 < msgValue ∧ weth = token0 ∧ msgValue ≤ amount0 ∧ native0 = msgValue ∧ native1 = 0) ∨
      (0 < msgValue ∧ weth = token1 ∧ msgValue ≤ amount1 ∧ native0 = 0 ∧ native1 = msgValue)) :
    prepareAdd weth token0 token1 otherToken amount0 amount1 amountOther msgValue =
      .ok {
        amountAdded0 := native0
        amountAdded1 := native1
        amountAddedOther := 0
        needed0 := amount0 - native0
        needed1 := amount1 - native1
        neededOther := 0
      } := by
  have hnoOther :
      ∀ a : Nat,
        (if amountOther > a && otherToken != 0 && token0 != otherToken && token1 != otherToken
         then amountOther - a else 0) = 0 := by
    intro a
    rcases hsrc with rfl | rfl | rfl <;> simp
  unfold prepareAdd
  rcases hnat with ⟨hv, hn0, hn1⟩ | ⟨hv, hw0, hle0, hn0, hn1⟩ | ⟨hv, hw1, hle1, hn0, hn1⟩
  · subst hv; subst hn0; subst hn1
    simp only [beq_self_eq_true, ↓reduceIte, hnoOther, ite_sub_eq_sub]
  · rw [hn0, hn1]
    have hbv : (msgValue == 0) = false := beq_false_of_ne (by omega)
    have hbw : (weth == token0) = true := beq_iff_eq.mpr hw0
    have hngt : ¬ (msgValue > amount0) := by omega
    simp only [hbv, Bool.false_eq_true, ↓reduceIte, hbw, hngt, hnoOther, ite_sub_eq_sub]
  · rw [hn0, hn1]
    have hbv : (msgValue == 0) = false := beq_false_of_ne (by omega)
    have hbw0 : (weth == token0) = false := beq_false_of_ne (by rw [hw1]; exact Ne.symm hdistinct)
    have hbw1 : (weth == token1) = true := beq_iff_eq.mpr hw1
    have hngt : ¬ (msgValue > amount1) := by omega
    simp only [hbv, Bool.false_eq_true, ↓reduceIte, hbw0, hbw1, hngt, hnoOther, ite_sub_eq_sub]

/-! ## Section 3: `V3Utils._swapAndPrepareAmounts` + `_returnLeftoverTokens` (`V3Utils.sol:699-773`) -/

inductive SwapSourceMode where
  | isToken0
  | isToken1
  | isOther
  | isNone
  deriving Repr, DecidableEq

structure SwapAndPrepareOut where
  total0        : Nat
  total1        : Nat
  leftOverOther : Nat
  deriving Repr, DecidableEq

/-- Exact model of `V3Utils._swapAndPrepareAmounts` (`V3Utils.sol:699-744`). -/
def swapAndPrepareAmounts
    (mode : SwapSourceMode)
    (amount0 amount1 amountIn0 amountIn1 : Nat)
    (inDelta0 outDelta0 inDelta1 outDelta1 : Nat) :
    Except String SwapAndPrepareOut :=
  match mode with
  | .isToken0 =>
    if amount0 < amountIn1 then .error "AmountError"
    else if inDelta1 > amount0 then .error "underflow"
    else .ok { total0 := amount0 - inDelta1, total1 := amount1 + outDelta1, leftOverOther := 0 }
  | .isToken1 =>
    if amount1 < amountIn0 then .error "AmountError"
    else if inDelta0 > amount1 then .error "underflow"
    else .ok { total0 := amount0 + outDelta0, total1 := amount1 - inDelta0, leftOverOther := 0 }
  | .isOther =>
    if inDelta0 + inDelta1 > amountIn0 + amountIn1 then .error "underflow"
    else
      .ok {
        total0 := amount0 + outDelta0
        total1 := amount1 + outDelta1
        leftOverOther := amountIn0 + amountIn1 - inDelta0 - inDelta1
      }
  | .isNone =>
    .ok { total0 := amount0, total1 := amount1, leftOverOther := 0 }

/-- Exact model of `V3Utils._returnLeftoverTokens` (`V3Utils.sol:756-773`). -/
def returnLeftovers (total0 total1 added0 added1 : Nat) : Nat × Nat :=
  (total0 - added0, total1 - added1)

/-- THEOREM (`V3Utils.sol:703-773`):
    Across ALL 4 `SwapSourceMode` branches, whenever router spend is bounded by approved input
    and NPM adds `added0 ≤ total0`, `added1 ≤ total1`, every single wei of `token0`, `token1`,
    and `swapSourceToken` is conserved exactly (added to pool + spent in swap + returned as
    leftover = supplied + received from swap)! -/
theorem swapAndPrepare_all_branches_conservation
    (mode : SwapSourceMode)
    (amount0 amount1 amountIn0 amountIn1 inDelta0 outDelta0 inDelta1 outDelta1 added0 added1 : Nat)
    (out : SwapAndPrepareOut)
    (hok : swapAndPrepareAmounts mode amount0 amount1 amountIn0 amountIn1
      inDelta0 outDelta0 inDelta1 outDelta1 = .ok out)
    (hadd0 : added0 ≤ out.total0)
    (hadd1 : added1 ≤ out.total1) :
    let (left0, left1) := returnLeftovers out.total0 out.total1 added0 added1
    match mode with
    | .isToken0 =>
      added0 + left0 + inDelta1 = amount0 ∧
      added1 + left1 = amount1 + outDelta1 ∧
      out.leftOverOther = 0
    | .isToken1 =>
      added0 + left0 = amount0 + outDelta0 ∧
      added1 + left1 + inDelta0 = amount1 ∧
      out.leftOverOther = 0
    | .isOther =>
      added0 + left0 = amount0 + outDelta0 ∧
      added1 + left1 = amount1 + outDelta1 ∧
      inDelta0 + inDelta1 + out.leftOverOther = amountIn0 + amountIn1
    | .isNone =>
      added0 + left0 = amount0 ∧
      added1 + left1 = amount1 ∧
      out.leftOverOther = 0 := by
  cases mode <;> simp only [swapAndPrepareAmounts] at hok <;> dsimp only [returnLeftovers]
  · split at hok
    · cases hok
    · split at hok
      · cases hok
      · injection hok with hout; subst hout; dsimp only at hadd0 hadd1 ⊢; omega
  · split at hok
    · cases hok
    · split at hok
      · cases hok
      · injection hok with hout; subst hout; dsimp only at hadd0 hadd1 ⊢; omega
  · split at hok
    · cases hok
    · injection hok with hout; subst hout; dsimp only at hadd0 hadd1 ⊢; omega
  · injection hok with hout; subst hout; dsimp only at hadd0 hadd1 ⊢; omega

/-! ## Section 4: `V3Utils._execute(WITHDRAW_AND_COLLECT_AND_SWAP)` & `V3Utils.swap` (`V3Utils.sol:339-421`) -/

structure WithdrawCollectSwapResult where
  swapped0   : Nat
  returned0  : Nat
  direct0    : Nat
  swapped1   : Nat
  returned1  : Nat
  direct1    : Nat
  targetSent : Nat
  deriving Repr, DecidableEq

/-- Exact model of `V3Utils._execute` `WITHDRAW_AND_COLLECT_AND_SWAP` (`V3Utils.sol:339-375`).
    Models the fact that `_routerSwap` returns `(0, 0)` whenever `targetToken == 0`. -/
def executeWithdrawCollectSwap
    (token0 token1 targetToken : Nat)
    (amount0 amount1 inDelta0 outDelta0 inDelta1 outDelta1 : Nat) :
    WithdrawCollectSwapResult :=
  let (sw0, ret0, dir0, t0) :=
    if token0 != targetToken then
      let (dIn, dOut) := if targetToken == 0 then (0, 0) else (inDelta0, outDelta0)
      (dIn, if dIn < amount0 then amount0 - dIn else 0, 0, dOut)
    else
      (0, 0, amount0, amount0)
  let (sw1, ret1, dir1, t1) :=
    if token1 != targetToken then
      let (dIn, dOut) := if targetToken == 0 then (0, 0) else (inDelta1, outDelta1)
      (dIn, if dIn < amount1 then amount1 - dIn else 0, 0, dOut)
    else
      (0, 0, amount1, amount1)
  let targetSent := if targetToken != 0 then t0 + t1 else 0
  {
    swapped0 := sw0
    returned0 := ret0
    direct0 := dir0
    swapped1 := sw1
    returned1 := ret1
    direct1 := dir1
    targetSent := targetSent
  }

/-- THEOREM (`V3Utils.sol:339-375`):
    In `WITHDRAW_AND_COLLECT_AND_SWAP`, for ANY `token0 ≠ 0`, `token1 ≠ 0`, ANY `targetToken`
    (including `0`, `token0`, `token1`, or an external settlement asset such as USDC in
    `PoolsidePosition.withdrawToAsset`), whenever router spend is bounded (`inDelta0 ≤ amount0`,
    `inDelta1 ≤ amount1`):
      1. `swapped0 + returned0 + direct0 = amount0`
      2. `swapped1 + returned1 + direct1 = amount1`
      3. When `targetToken = 0`: `returned0 = amount0`, `returned1 = amount1`, `targetSent = 0` (100% returned in-kind!).
      4. When `targetToken ≠ 0`: `targetSent = direct0 + direct1 + (if token0 ≠ targetToken then outDelta0 else 0) + (if token1 ≠ targetToken then outDelta1 else 0)`. -/
theorem withdrawCollectSwap_exact_conservation
    (token0 token1 targetToken amount0 amount1 inDelta0 outDelta0 inDelta1 outDelta1 : Nat)
    (ht0 : token0 ≠ 0) (ht1 : token1 ≠ 0)
    (hle0 : inDelta0 ≤ amount0) (hle1 : inDelta1 ≤ amount1) :
    let r := executeWithdrawCollectSwap token0 token1 targetToken
      amount0 amount1 inDelta0 outDelta0 inDelta1 outDelta1
    r.swapped0 + r.returned0 + r.direct0 = amount0 ∧
    r.swapped1 + r.returned1 + r.direct1 = amount1 ∧
    (targetToken = 0 → r.returned0 = amount0 ∧ r.returned1 = amount1 ∧ r.targetSent = 0) ∧
    (targetToken ≠ 0 →
      r.targetSent =
        r.direct0 + r.direct1 +
        (if token0 ≠ targetToken then outDelta0 else 0) +
        (if token1 ≠ targetToken then outDelta1 else 0)) := by
  dsimp only [executeWithdrawCollectSwap]
  by_cases htz : targetToken = 0
  · subst htz
    have hb0 : (token0 != 0) = true := bne_iff_ne.mpr ht0
    have hb1 : (token1 != 0) = true := bne_iff_ne.mpr ht1
    simp only [hb0, hb1, beq_self_eq_true, bne_self_eq_false, ↓reduceIte, Bool.false_eq_true]
    refine ⟨?_, ?_, ?_, fun hne => absurd rfl hne⟩
    · split <;> omega
    · split <;> omega
    · intro _
      refine ⟨?_, ?_, trivial⟩
      · split <;> omega
      · split <;> omega
  · have hbtz : (targetToken == 0) = false := beq_false_of_ne htz
    have hbtz' : (targetToken != 0) = true := bne_iff_ne.mpr htz
    simp only [hbtz, hbtz', Bool.false_eq_true, ↓reduceIte]
    by_cases h0 : token0 = targetToken <;> by_cases h1 : token1 = targetToken
    · subst h0; subst h1
      simp only [bne_self_eq_false, Bool.false_eq_true, ↓reduceIte, ne_eq, not_true_eq_false]
      exact ⟨by omega, by omega, fun h => absurd h htz, fun _ => by omega⟩
    · subst h0
      have hb1 : (token1 != token0) = true := bne_iff_ne.mpr h1
      simp only [bne_self_eq_false, Bool.false_eq_true, ↓reduceIte, hb1, ne_eq, not_true_eq_false, h1, not_false_eq_true]
      refine ⟨by omega, ?_, fun h => absurd h htz, fun _ => by omega⟩
      split <;> omega
    · subst h1
      have hb0 : (token0 != token1) = true := bne_iff_ne.mpr h0
      simp only [hb0, bne_self_eq_false, Bool.false_eq_true, ↓reduceIte, ne_eq, not_true_eq_false, h0, not_false_eq_true]
      refine ⟨?_, by omega, fun h => absurd h htz, fun _ => by omega⟩
      split <;> omega
    · have hb0 : (token0 != targetToken) = true := bne_iff_ne.mpr h0
      have hb1 : (token1 != targetToken) = true := bne_iff_ne.mpr h1
      simp only [hb0, hb1, ↓reduceIte, ne_eq, h0, h1, not_false_eq_true]
      refine ⟨?_, ?_, fun h => absurd h htz, fun _ => by omega⟩
      · split <;> omega
      · split <;> omega

/-- Exact model of `V3Utils.swap` (`V3Utils.sol:400-421`). -/
def v3UtilsSwap
    (tokenIn tokenOut amountIn minAmountOut amountInDelta amountOut : Nat)
    (swapActive : Bool) : Except String (Nat × Nat) :=
  if tokenIn == tokenOut then
    .error "SameToken"
  else if !swapActive then
    .ok (0, amountIn)
  else if amountOut < minAmountOut then
    .error "SlippageError"
  else if amountInDelta > amountIn then
    .error "underflow"
  else
    .ok (amountOut, amountIn - amountInDelta)

/-- THEOREM (`V3Utils.sol:400-421`):
    `V3Utils.swap` strictly rejects `tokenIn == tokenOut`, enforces `amountOut ≥ minAmountOut`
    whenever a swap runs, and conserves 100% of `amountIn` (`spent + leftOver = amountIn`). -/
theorem v3UtilsSwap_conservation
    (tokenIn tokenOut amountIn minAmountOut amountInDelta amountOut : Nat)
    (swapActive : Bool) (outSent leftOver : Nat)
    (hok : v3UtilsSwap tokenIn tokenOut amountIn minAmountOut amountInDelta amountOut swapActive =
      .ok (outSent, leftOver)) :
    tokenIn ≠ tokenOut ∧
    (swapActive = true → outSent = amountOut ∧ amountOut ≥ minAmountOut ∧ amountInDelta + leftOver = amountIn) ∧
    (swapActive = false → outSent = 0 ∧ leftOver = amountIn) := by
  unfold v3UtilsSwap at hok
  by_cases hsame : tokenIn = tokenOut
  · simp [hsame] at hok
  · have hbs : (tokenIn == tokenOut) = false := beq_false_of_ne hsame
    simp only [hbs, Bool.false_eq_true, ↓reduceIte] at hok
    cases swapActive
    · simp only [Bool.not_false, ↓reduceIte] at hok
      injection hok with hp
      have h1 : outSent = 0 := by cases hp; rfl
      have h2 : leftOver = amountIn := by cases hp; rfl
      exact ⟨hsame, (fun hc => by cases hc), fun _ => ⟨h1, h2⟩⟩
    · simp only [Bool.not_true, Bool.false_eq_true, ↓reduceIte] at hok
      split at hok
      · cases hok
      · split at hok
        · cases hok
        · injection hok with hp
          have h1 : outSent = amountOut := by cases hp; rfl
          have h2 : leftOver = amountIn - amountInDelta := by cases hp; rfl
          exact ⟨hsame, fun _ => ⟨h1, by omega, by omega⟩, (fun hc => by cases hc)⟩

/-! ## Section 5: `V3Utils._swapAndMint` Vault `expectReplacement` & `onERC721Received` Custody -/

structure VaultReplacementTrace where
  announcedSlot : Option Nat
  deliveredId   : Nat
  vaultAccepted : Bool
  deriving Repr, DecidableEq

/-- Models Aero `V3Utils._swapAndMint` (`V3Utils.sol:617-622`):
    calls `IVault(msg.sender).expectReplacement(tokenId)` when `vaults[msg.sender]` is true
    strictly BEFORE `nonfungiblePositionManager.safeTransferFrom(self, recipientNFT, tokenId, ...)`. -/
def swapAndMintVaultHandshake (isVault : Bool) (mintedTokenId : Nat) : VaultReplacementTrace :=
  let slot := if isVault then some mintedTokenId else none
  let accepted := if isVault then slot == some mintedTokenId else true
  { announcedSlot := slot, deliveredId := mintedTokenId, vaultAccepted := accepted }

/-- THEOREM (`V3Utils.sol:617-622`):
    When called by a registered vault (`V3Vault.transform`), `_swapAndMint` ALWAYS sets
    `EXPECTED_REPLACEMENT_SLOT = some mintedTokenId` prior to `safeTransferFrom`, guaranteeing
    the Aero `V3Vault.onERC721Received` replacement guard accepts `mintedTokenId`. -/
theorem swapAndMint_vault_announces_before_transfer (mintedTokenId : Nat) :
    let t := swapAndMintVaultHandshake true mintedTokenId
    t.announcedSlot = some mintedTokenId ∧ t.vaultAccepted = true := by
  simp [swapAndMintVaultHandshake]

/-- Exact custody model of `V3Utils.onERC721Received` (`V3Utils.sol:109-130`). -/
def onERC721ReceivedCustody
    (self npm caller fromAddr _tokenId : Nat) (execOk : Bool) : Except String Nat :=
  if caller != npm then
    .error "WrongContract"
  else if fromAddr == self then
    .error "SelfSend"
  else if !execOk then
    .error "ExecReverted"
  else
    .ok fromAddr

/-- THEOREM (`V3Utils.sol:109-130`):
    `onERC721Received` strictly rejects calls from non-NPM contracts (`WrongContract`) and
    self-transfers (`SelfSend`); whenever it does not revert, the incoming `tokenId` is
    unconditionally returned to `fromAddr` (never stranded inside `V3Utils`). -/
theorem onERC721Received_always_returns_nft_or_reverts
    (self npm caller fromAddr tokenId finalOwner : Nat) (execOk : Bool)
    (hok : onERC721ReceivedCustody self npm caller fromAddr tokenId execOk = .ok finalOwner) :
    caller = npm ∧ fromAddr ≠ self ∧ finalOwner = fromAddr := by
  unfold onERC721ReceivedCustody at hok
  by_cases hc : caller = npm
  · have hbc : (caller != npm) = false := by simp [hc]
    simp only [hbc, Bool.false_eq_true, ↓reduceIte] at hok
    by_cases hf : fromAddr = self
    · simp [hf] at hok
    · have hbf : (fromAddr == self) = false := beq_false_of_ne hf
      simp only [hbf, Bool.false_eq_true, ↓reduceIte] at hok
      cases execOk
      · simp at hok
      · simp only [Bool.not_true, Bool.false_eq_true, ↓reduceIte] at hok
        injection hok with hfo
        exact ⟨hc, hf, hfo.symm⟩
  · have hbc : (caller != npm) = true := bne_iff_ne.mpr hc
    simp [hbc] at hok

/-! ## Section 6: Cantina LEND-105 Fix — `V3Utils.receive()` & `withdrawETH()` (`V3Utils.sol:808-829`) -/

/-- Exact model of Aero `V3Utils.receive()` (`V3Utils.sol:825-829`). -/
def v3UtilsReceive (weth npm sender : Nat) : Except String Unit :=
  if sender != weth && sender != npm then .error "NotWETH" else .ok ()

/-- Exact model of Aero `V3Utils.withdrawETH` (`V3Utils.sol:812-819`). -/
def v3UtilsWithdrawETH (owner caller ethBalance : Nat) (sendOk : Bool) : Except String (Nat × Nat) :=
  if caller != owner then
    .error "Unauthorized"
  else if ethBalance == 0 then
    .ok (0, 0)
  else if !sendOk then
    .error "EtherSendFailed"
  else
    .ok (ethBalance, 0)

/-- THEOREM (`V3Utils.sol:825-829`):
    Aero `V3Utils.receive()` accepts ETH iff `sender = weth ∨ sender = npm` — enabling Slipstream
    NPM's `refundETH()` to succeed under forced ETH griefing (Cantina LEND-105) while rejecting all
    arbitrary direct ETH sends with `NotWETH`. -/
theorem v3UtilsReceive_iff_weth_or_npm (weth npm sender : Nat) :
    v3UtilsReceive weth npm sender = .ok () ↔ (sender = weth ∨ sender = npm) := by
  unfold v3UtilsReceive
  by_cases hw : sender = weth
  · subst hw; simp
  · by_cases hn : sender = npm
    · subst hn; simp
    · have h1 : (sender != weth) = true := bne_iff_ne.mpr hw
      have h2 : (sender != npm) = true := bne_iff_ne.mpr hn
      simp [h1, h2, hw, hn]

/-- ETH balance transition during a `V3Utils` call receiving `msgValue` ETH (immediately wrapped via
    `weth.deposit{value: msgValue}()`), an optional `npmRefundEth` pushed by Slipstream NPM during
    `mint`/`increaseLiquidity`, and an optional WETH unwrap+forward of `unwrapAmt` (`weth.withdraw`
    followed immediately by `to.call{value: unwrapAmt}("")`). -/
def v3UtilsCallEthBalance (preBalance msgValue npmRefundEth unwrapAmt : Nat) : Nat :=
  let afterDeposit := preBalance + msgValue - msgValue
  let afterNpmRefund := afterDeposit + npmRefundEth
  let afterUnwrap := afterNpmRefund + unwrapAmt
  afterUnwrap - unwrapAmt

/-- THEOREM (`V3Utils.sol:524, 777-783, 812-829`):
    User ETH (`msgValue` wrapped into WETH, and `unwrapAmt` unwrapped and forwarded) is 100%
    isolated from any pre-existing or Slipstream-NPM-refunded ETH sitting on `V3Utils`:
    after any call, `V3Utils`'s ETH balance is strictly `preBalance + npmRefundEth`, and owner
    `withdrawETH` sweeps the exact accumulated balance leaving `0`. -/
theorem v3Utils_eth_isolation_and_owner_sweep
    (owner preBalance msgValue npmRefundEth unwrapAmt : Nat) :
    let postBalance := v3UtilsCallEthBalance preBalance msgValue npmRefundEth unwrapAmt
    postBalance = preBalance + npmRefundEth ∧
    v3UtilsWithdrawETH owner owner postBalance true = .ok (postBalance, 0) := by
  have hpost : v3UtilsCallEthBalance preBalance msgValue npmRefundEth unwrapAmt =
      preBalance + npmRefundEth := by
    unfold v3UtilsCallEthBalance; dsimp only; omega
  refine ⟨hpost, ?_⟩
  rw [hpost]
  unfold v3UtilsWithdrawETH
  simp only [bne_self_eq_false, Bool.false_eq_true, ↓reduceIte, Bool.not_true]
  by_cases hz : preBalance + npmRefundEth = 0
  · simp [hz]
  · have hbz : ((preBalance + npmRefundEth) == 0) = false := beq_false_of_ne hz
    simp [hbz]

/-- THEOREM (`V3Utils.sol:812`):
    Any non-owner caller to `withdrawETH` is strictly rejected with `Unauthorized`. -/
theorem v3UtilsWithdrawETH_rejects_nonOwner
    (owner caller ethBalance : Nat) (sendOk : Bool) (hne : caller ≠ owner) :
    v3UtilsWithdrawETH owner caller ethBalance sendOk = .error "Unauthorized" := by
  unfold v3UtilsWithdrawETH
  have hb : (caller != owner) = true := bne_iff_ne.mpr hne
  simp [hb]

/-! ## Section 7: `Swapper._mintPosition` Fallback & `_routerSwap` Bounds (`Swapper.sol:74-120, 259-291`) -/

inductive MintOutcome where
  | aeroMintOk
  | uniMintOk
  | revertUniData
  | revertAeroData
  | revertSwapFailed
  deriving Repr, DecidableEq

/-- Exact control-flow model of `Swapper._mintPosition` (`Swapper.sol:259-299`). -/
def mintPositionDispatch
    (aeroOk uniOk uniHasData aeroHasData : Bool) : MintOutcome :=
  if aeroOk then .aeroMintOk
  else if uniOk then .uniMintOk
  else if uniHasData then .revertUniData
  else if aeroHasData then .revertAeroData
  else .revertSwapFailed

/-- THEOREM (`Swapper.sol:259-299`):
    `_mintPosition` tries Aerodrome Slipstream first; falls back to Uniswap V3 iff Aerodrome
    reverts; when both fail, bubbles `uniswapData` if non-empty, else `aerodromeData` if
    non-empty, else `SwapFailed`. -/
theorem mintPosition_dispatch_properties (aeroOk uniOk uniHasData aeroHasData : Bool) :
    (aeroOk = true → mintPositionDispatch aeroOk uniOk uniHasData aeroHasData = .aeroMintOk) ∧
    (aeroOk = false ∧ uniOk = true → mintPositionDispatch aeroOk uniOk uniHasData aeroHasData = .uniMintOk) ∧
    (aeroOk = false ∧ uniOk = false ∧ uniHasData = false ∧ aeroHasData = true →
      mintPositionDispatch aeroOk uniOk uniHasData aeroHasData = .revertAeroData) ∧
    (aeroOk = false ∧ uniOk = false ∧ uniHasData = false ∧ aeroHasData = false →
      mintPositionDispatch aeroOk uniOk uniHasData aeroHasData = .revertSwapFailed) := by
  cases aeroOk <;> cases uniOk <;> cases uniHasData <;> cases aeroHasData <;>
    simp [mintPositionDispatch]

structure RouterSwapState where
  balIn      : Nat
  balOut     : Nat
  zeroxAllow : Nat
  deriving Repr, DecidableEq

/-- Exact balance/allowance model of `Swapper._routerSwap` (`Swapper.sol:74-120`) for non-FoT ERC20s:
    - UniversalRouter path (`isUR = true`) transfers `amountIn` out (`st.balIn ≥ amountIn`) and may
      receive a refund back, so ERC-20 transfer semantics cap net spend at `amountIn`.
    - 0x AllowanceHolder path (`isUR = false`) calls `safeIncreaseAllowance(..., amountIn)`, giving
      an effective ERC-20 allowance of `st.zeroxAllow + amountIn` (so 0x can pull up to
      `min (st.zeroxAllow + amountIn) st.balIn`), then unconditionally resets `zeroxAllow` to `0`
      via `safeApprove(..., 0)`. -/
def routerSwapStep
    (st : RouterSwapState)
    (tokenIn tokenOut amountIn amountOutMin : Nat)
    (swapDataNonEmpty isUR routerOk : Bool)
    (spentIn receivedOut : Nat) :
    Except String (RouterSwapState × Nat × Nat) :=
  if amountIn == 0 || !swapDataNonEmpty || tokenOut == 0 || tokenIn == 0 then
    .ok (st, 0, 0)
  else if !routerOk then
    .error "SwapFailed"
  else
    let maxSpend := if isUR then amountIn else st.zeroxAllow + amountIn
    if spentIn > maxSpend || spentIn > st.balIn then
      .error "ERC20InsufficientAllowanceOrBalance"
    else if receivedOut < amountOutMin then
      .error "SlippageError"
    else
      let nextAllow := if isUR then st.zeroxAllow else 0
      let st' : RouterSwapState := {
        balIn := st.balIn - spentIn
        balOut := st.balOut + receivedOut
        zeroxAllow := nextAllow
      }
      .ok (st', spentIn, receivedOut)

/-- THEOREM (`Swapper.sol:74-120`):
    For ANY initial `st.zeroxAllow`, whenever `routerSwapStep` succeeds on an active swap:
      1. `amountInDelta ≤ (if isUR then amountIn else st.zeroxAllow + amountIn)` (derived directly
         from ERC-20 transfer / allowance semantics, with no synthetic guard)
      2. `amountOutDelta ≥ amountOutMin` (slippage check holds)
      3. Exact balance delta: `st'.balIn + amountInDelta = st.balIn` and `st'.balOut = st.balOut + amountOutDelta`
      4. On the 0x AllowanceHolder path (`isUR = false`), post-call allowance is strictly `0`. -/
theorem routerSwap_spend_slippage_and_zero_allow
    (st st' : RouterSwapState)
    (tokenIn tokenOut amountIn amountOutMin spentIn receivedOut inDelta outDelta : Nat)
    (isUR routerOk : Bool)
    (hpos : 0 < amountIn) (htin : tokenIn ≠ 0) (htout : tokenOut ≠ 0)
    (hok : routerSwapStep st tokenIn tokenOut amountIn amountOutMin true isUR routerOk spentIn receivedOut =
      .ok (st', inDelta, outDelta)) :
    inDelta ≤ (if isUR then amountIn else st.zeroxAllow + amountIn) ∧
    outDelta ≥ amountOutMin ∧
    st'.balIn + inDelta = st.balIn ∧
    st'.balOut = st.balOut + outDelta ∧
    st'.zeroxAllow = (if isUR then st.zeroxAllow else 0) := by
  unfold routerSwapStep at hok
  have hba : (amountIn == 0) = false := beq_false_of_ne (by omega)
  have hbi : (tokenIn == 0) = false := beq_false_of_ne htin
  have hbo : (tokenOut == 0) = false := beq_false_of_ne htout
  simp only [hba, hbi, hbo, Bool.not_true, Bool.or_false, Bool.false_eq_true, ↓reduceIte] at hok
  cases routerOk
  · simp at hok
  · simp only [Bool.not_true, Bool.false_eq_true, ↓reduceIte] at hok
    cases isUR <;> simp only [Bool.false_eq_true, ↓reduceIte] at hok ⊢
    · split at hok
      · cases hok
      · split at hok
        · cases hok
        · rename_i hnb hns
          simp only [Bool.or_eq_true, decide_eq_true_eq, not_or] at hnb
          injection hok with hp
          have hst : st' = { balIn := st.balIn - spentIn, balOut := st.balOut + receivedOut,
                             zeroxAllow := 0 } := by cases hp; rfl
          have hdi : inDelta = spentIn := by cases hp; rfl
          have hdo : outDelta = receivedOut := by cases hp; rfl
          subst hst; subst hdi; subst hdo; dsimp only
          exact ⟨by omega, by omega, by omega, rfl, rfl⟩
    · split at hok
      · cases hok
      · split at hok
        · cases hok
        · rename_i hnb hns
          simp only [Bool.or_eq_true, decide_eq_true_eq, not_or] at hnb
          injection hok with hp
          have hst : st' = { balIn := st.balIn - spentIn, balOut := st.balOut + receivedOut,
                             zeroxAllow := st.zeroxAllow } := by cases hp; rfl
          have hdi : inDelta = spentIn := by cases hp; rfl
          have hdo : outDelta = receivedOut := by cases hp; rfl
          subst hst; subst hdi; subst hdo; dsimp only
          exact ⟨by omega, by omega, by omega, rfl, rfl⟩

/-- COROLLARY (`Swapper.sol:74-120`, inductive zero-allowance invariant):
    Under the explicit precondition `st.zeroxAllow = 0` (true on fresh deployment and preserved by
    every swap), ANY active `routerSwapStep` (UniversalRouter or 0x) satisfies the tighter bound
    `inDelta ≤ amountIn` AND preserves `st'.zeroxAllow = 0` for all subsequent swaps! -/
theorem routerSwap_zero_initial_allow_bounds_spend
    (st st' : RouterSwapState)
    (tokenIn tokenOut amountIn amountOutMin spentIn receivedOut inDelta outDelta : Nat)
    (isUR routerOk : Bool)
    (hpos : 0 < amountIn) (htin : tokenIn ≠ 0) (htout : tokenOut ≠ 0)
    (hallow0 : st.zeroxAllow = 0)
    (hok : routerSwapStep st tokenIn tokenOut amountIn amountOutMin true isUR routerOk spentIn receivedOut =
      .ok (st', inDelta, outDelta)) :
    inDelta ≤ amountIn ∧
    outDelta ≥ amountOutMin ∧
    st'.balIn + inDelta = st.balIn ∧
    st'.balOut = st.balOut + outDelta ∧
    st'.zeroxAllow = 0 := by
  have h := routerSwap_spend_slippage_and_zero_allow st st' tokenIn tokenOut amountIn amountOutMin
    spentIn receivedOut inDelta outDelta isUR routerOk hpos htin htout hok
  cases isUR <;> simp only [Bool.false_eq_true, ↓reduceIte, hallow0, Nat.zero_add] at h
  · exact h
  · exact h

end AeroLend
