/-
  V3Vault/CollateralTransformProofs.lean
  Formal verification of:
    1. Global `debtSharesTotal` & per-token `tokenConfigs[T].totalDebtShares` conservation
       across `create`, `borrow`, `repay`, `liquidate`, and `transform()` position replacement
       (V3Vault.sol:523-630, 1170-1174, 1299-1340).
    2. Enumerable token ownership (`ownedTokens`, `ownedTokensIndex`, `tokenOwner`)
       swap-and-pop bijectivity across `add`, `remove`, and remove-then-add transfer
       (V3Vault.sol:1393-1409).
-/

import V3Vault.Math

namespace V3Vault

/-! ## Part 1: Per-Token & Global Debt-Share Accounting -/

/-- A collateralized loan position with its underlying pool token pair `(token0, token1)`. -/
structure LoanRecord where
  tokenId : Nat
  token0 : Nat
  token1 : Nat
  debtShares : Nat
  deriving Repr, DecidableEq

/-- Accounting state tracking all loans, global `debtSharesTotal`, per-token `tokenDebtShares`,
    and the `transformedTokenId` reentrancy mutex. -/
structure CollateralState where
  loans : List LoanRecord
  debtSharesTotal : Nat
  tokenDebtShares : Nat → Nat
  transformedTokenId : Nat

def sumDebtShares (ls : List LoanRecord) : Nat :=
  ls.foldl (fun acc r => acc + r.debtShares) 0

def sumTokenDebtShares (t : Nat) (ls : List LoanRecord) : Nat :=
  ls.foldl (fun acc r => acc + (if r.token0 == t then r.debtShares else 0)
                             + (if r.token1 == t then r.debtShares else 0)) 0

/-- All stored loans have distinct `tokenId`s and distinct pair tokens `token0 ≠ token1`. -/
def ValidLoans (ls : List LoanRecord) : Prop :=
  (ls.map (·.tokenId)).Nodup ∧ ∀ r ∈ ls, r.token0 ≠ r.token1

/-- Global + per-token debt-share conservation invariant. -/
def DebtAccountingInvariant (s : CollateralState) : Prop :=
  ValidLoans s.loans ∧
  s.debtSharesTotal = sumDebtShares s.loans ∧
  ∀ t : Nat, s.tokenDebtShares t = sumTokenDebtShares t s.loans

/-! ### Foldl Helper Lemmas -/

private theorem foldl_add_shift {α : Type} (f : α → Nat) (ls : List α) (init : Nat) :
    ls.foldl (fun acc x => acc + f x) init = init + ls.foldl (fun acc x => acc + f x) 0 := by
  induction ls generalizing init with
  | nil => simp
  | cons x xs ih =>
    simp only [List.foldl_cons, Nat.zero_add]
    rw [ih (init + f x), ih (f x), Nat.add_assoc]

private theorem sumDebtShares_cons (r : LoanRecord) (ls : List LoanRecord) :
    sumDebtShares (r :: ls) = r.debtShares + sumDebtShares ls := by
  unfold sumDebtShares
  simp only [List.foldl_cons, Nat.zero_add]
  exact foldl_add_shift (fun x => x.debtShares) ls r.debtShares

private theorem sumTokenDebtShares_cons (t : Nat) (r : LoanRecord) (ls : List LoanRecord) :
    sumTokenDebtShares t (r :: ls) =
      ((if r.token0 == t then r.debtShares else 0) + (if r.token1 == t then r.debtShares else 0)) +
      sumTokenDebtShares t ls := by
  unfold sumTokenDebtShares
  simp only [List.foldl_cons, Nat.zero_add]
  have h := foldl_add_shift
    (fun x : LoanRecord => (if x.token0 == t then x.debtShares else 0) +
                           (if x.token1 == t then x.debtShares else 0))
    ls
    ((if r.token0 == t then r.debtShares else 0) + (if r.token1 == t then r.debtShares else 0))
  -- Align left-associated `(acc + a) + b` with `acc + (a + b)`
  have hassoc : ∀ (xs : List LoanRecord) (acc : Nat),
      xs.foldl (fun a x => a + (if x.token0 == t then x.debtShares else 0) +
                               (if x.token1 == t then x.debtShares else 0)) acc =
      xs.foldl (fun a x => a + ((if x.token0 == t then x.debtShares else 0) +
                                (if x.token1 == t then x.debtShares else 0))) acc := by
    intro xs
    induction xs with
    | nil => intro acc; rfl
    | cons y ys ihy =>
      intro acc
      rw [List.foldl_cons, List.foldl_cons, Nat.add_assoc]
      exact ihy _
  rw [hassoc, h, ← hassoc]

/-- Mirrors `V3Vault._updateAndCheckCollateral` state update for `(token0, token1)` from `oldShares` to `newShares`. -/
def updateTokenDebtShares (m : Nat → Nat) (t0 t1 oldShares newShares : Nat) : Nat → Nat :=
  fun t =>
    if oldShares > newShares then
      let diff := oldShares - newShares
      m t - (if t == t0 then diff else 0) - (if t == t1 then diff else 0)
    else
      let diff := newShares - oldShares
      m t + (if t == t0 then diff else 0) + (if t == t1 then diff else 0)

/-! ### Accounting Transition Operations -/

/-- `create` / `onERC721Received` (non-transform): registers a fresh loan with 0 debtShares. -/
def CollateralState.addFreshLoan (s : CollateralState) (tokenId t0 t1 : Nat) : CollateralState :=
  { s with loans := { tokenId, token0 := t0, token1 := t1, debtShares := 0 } :: s.loans }

/-- `borrow` on the head loan (by list permutation, representative of any loan in `s.loans`). -/
def CollateralState.borrowHead (s : CollateralState) (delta : Nat) : CollateralState :=
  match s.loans with
  | [] => s
  | r :: rest =>
    { s with
      loans := { r with debtShares := r.debtShares + delta } :: rest
      debtSharesTotal := s.debtSharesTotal + delta
      tokenDebtShares := updateTokenDebtShares s.tokenDebtShares r.token0 r.token1 r.debtShares (r.debtShares + delta) }

/-- `repay` (or `_cleanupLoan` on liquidation when `delta = r.debtShares`) on the head loan. -/
def CollateralState.repayHead (s : CollateralState) (delta : Nat) : CollateralState :=
  match s.loans with
  | [] => s
  | r :: rest =>
    let d := min delta r.debtShares
    { s with
      loans := { r with debtShares := r.debtShares - d } :: rest
      debtSharesTotal := s.debtSharesTotal - d
      tokenDebtShares := updateTokenDebtShares s.tokenDebtShares r.token0 r.token1 r.debtShares (r.debtShares - d) }

/--
  `transform` replacement (`V3Vault.onERC721Received` when `oldTokenId ≠ 0` and `newTokenId ≠ oldTokenId`):
    - Moves `debtShares` from `oldLoan` (head of `s.loans`) to a fresh `newLoan` with possibly
      DIFFERENT pool tokens `(newT0, newT1)`.
    - Calls `_cleanupLoan(oldTokenId)` (subtracts `debtShares` from `(oldT0, oldT1)`, sets `oldLoan.debtShares = 0`).
    - Calls `_updateAndCheckCollateral(newTokenId, 0, debtShares)` (adds `debtShares` to `(newT0, newT1)`).
-/
def CollateralState.transformReplaceHead
    (s : CollateralState) (newTokenId newT0 newT1 : Nat) : CollateralState :=
  match s.loans with
  | [] => s
  | old :: rest =>
    let sh := old.debtShares
    let afterCleanup := updateTokenDebtShares s.tokenDebtShares old.token0 old.token1 sh 0
    let afterNew := updateTokenDebtShares afterCleanup newT0 newT1 0 sh
    { s with
      loans := { tokenId := newTokenId, token0 := newT0, token1 := newT1, debtShares := sh } ::
               { old with debtShares := 0 } :: rest
      -- Note: debtSharesTotal is unchanged!
      tokenDebtShares := afterNew
      transformedTokenId := newTokenId }

/-! ### Conservation Theorems -/

/-- `addFreshLoan` preserves global and per-token debt-share conservation. -/
theorem addFreshLoan_preserves_debtAccounting
    (s : CollateralState) (tokenId t0 t1 : Nat)
    (hfresh : tokenId ∉ s.loans.map (·.tokenId))
    (hpair : t0 ≠ t1)
    (hinv : DebtAccountingInvariant s) :
    DebtAccountingInvariant (s.addFreshLoan tokenId t0 t1) := by
  rcases hinv with ⟨⟨hnodup, hpairs⟩, htot, htok⟩
  refine ⟨⟨?_, ?_⟩, ?_, ?_⟩
  · simp only [CollateralState.addFreshLoan, List.map_cons, List.nodup_cons]
    exact ⟨hfresh, hnodup⟩
  · intro r hr
    simp only [CollateralState.addFreshLoan, List.mem_cons] at hr
    rcases hr with rfl | hmem
    · exact hpair
    · exact hpairs r hmem
  · simp only [CollateralState.addFreshLoan, sumDebtShares_cons, Nat.zero_add]
    exact htot
  · intro t
    simp only [CollateralState.addFreshLoan, sumTokenDebtShares_cons]
    have h0 : (if t0 == t then 0 else 0) = 0 := by split <;> rfl
    have h1 : (if t1 == t then 0 else 0) = 0 := by split <;> rfl
    rw [h0, h1, Nat.add_zero, Nat.zero_add]
    exact htok t

/-- `borrow` preserves global and per-token debt-share conservation. -/
theorem borrowHead_preserves_debtAccounting
    (s : CollateralState) (delta : Nat)
    (hinv : DebtAccountingInvariant s) :
    DebtAccountingInvariant (s.borrowHead delta) := by
  rcases hinv with ⟨⟨hnodup, hpairs⟩, htot, htok⟩
  cases hls : s.loans with
  | nil =>
    rw [CollateralState.borrowHead, hls]
    exact ⟨⟨hnodup, hpairs⟩, htot, htok⟩
  | cons r rest =>
    rw [CollateralState.borrowHead, hls]
    dsimp only
    rw [hls] at hnodup hpairs htot htok
    refine ⟨⟨?_, ?_⟩, ?_, ?_⟩
    · simpa using hnodup
    · intro x hx
      simp only [List.mem_cons] at hx
      rcases hx with rfl | hmem
      · exact hpairs r (by simp)
      · exact hpairs x (by simp [hmem])
    · simp only [sumDebtShares_cons] at htot ⊢
      omega
    · intro t
      have htk := htok t
      simp only [sumTokenDebtShares_cons] at htk ⊢
      unfold updateTokenDebtShares
      have hnotgt : ¬ (r.debtShares > r.debtShares + delta) := by omega
      simp only [hnotgt, ↓reduceIte, Nat.add_sub_cancel_left]
      by_cases h0 : r.token0 = t <;> by_cases h1 : r.token1 = t
      · exfalso; exact hpairs r (by simp) (h0.trans h1.symm)
      · have hb0 : (t == r.token0) = true := beq_iff_eq.mpr h0.symm
        have hb0' : (r.token0 == t) = true := beq_iff_eq.mpr h0
        have hb1 : (t == r.token1) = false := beq_false_of_ne (Ne.symm h1)
        have hb1' : (r.token1 == t) = false := beq_false_of_ne h1
        simp only [hb0, hb0', hb1, hb1', ↓reduceIte, Bool.false_eq_true] at htk ⊢
        omega
      · have hb0 : (t == r.token0) = false := beq_false_of_ne (Ne.symm h0)
        have hb0' : (r.token0 == t) = false := beq_false_of_ne h0
        have hb1 : (t == r.token1) = true := beq_iff_eq.mpr h1.symm
        have hb1' : (r.token1 == t) = true := beq_iff_eq.mpr h1
        simp only [hb0, hb0', hb1, hb1', ↓reduceIte, Bool.false_eq_true] at htk ⊢
        omega
      · have hb0 : (t == r.token0) = false := beq_false_of_ne (Ne.symm h0)
        have hb0' : (r.token0 == t) = false := beq_false_of_ne h0
        have hb1 : (t == r.token1) = false := beq_false_of_ne (Ne.symm h1)
        have hb1' : (r.token1 == t) = false := beq_false_of_ne h1
        simp only [hb0, hb0', hb1, hb1', ↓reduceIte, Bool.false_eq_true] at htk ⊢
        omega

/-- `repay` (and liquidation `_cleanupLoan` when `delta ≥ r.debtShares`) preserves
    both global and per-token debt-share conservation. -/
theorem repayHead_preserves_debtAccounting
    (s : CollateralState) (delta : Nat)
    (hinv : DebtAccountingInvariant s) :
    DebtAccountingInvariant (s.repayHead delta) := by
  rcases hinv with ⟨⟨hnodup, hpairs⟩, htot, htok⟩
  cases hls : s.loans with
  | nil =>
    rw [CollateralState.repayHead, hls]
    exact ⟨⟨hnodup, hpairs⟩, htot, htok⟩
  | cons r rest =>
    rw [CollateralState.repayHead, hls]
    dsimp only
    rw [hls] at hnodup hpairs htot htok
    have hd_le : min delta r.debtShares ≤ r.debtShares := Nat.min_le_right delta r.debtShares
    generalize min delta r.debtShares = d at hd_le ⊢
    refine ⟨⟨?_, ?_⟩, ?_, ?_⟩
    · simpa using hnodup
    · intro x hx
      simp only [List.mem_cons] at hx
      rcases hx with rfl | hmem
      · exact hpairs r (by simp)
      · exact hpairs x (by simp [hmem])
    · simp only [sumDebtShares_cons] at htot ⊢
      omega
    · intro t
      have htk := htok t
      simp only [sumTokenDebtShares_cons] at htk ⊢
      unfold updateTokenDebtShares
      by_cases hd0 : d = 0
      · subst hd0
        simp only [Nat.sub_zero, Nat.lt_irrefl, ↓reduceIte, Nat.sub_self]
        have hz0 : (if t == r.token0 then 0 else 0) = 0 := by split <;> rfl
        have hz1 : (if t == r.token1 then 0 else 0) = 0 := by split <;> rfl
        simp only [hz0, hz1, Nat.add_zero]
        exact htk
      · have hgt : r.debtShares > r.debtShares - d := by omega
        have hdiff : r.debtShares - (r.debtShares - d) = d := by omega
        simp only [hgt, ↓reduceIte, hdiff]
        by_cases h0 : r.token0 = t <;> by_cases h1 : r.token1 = t
        · exfalso; exact hpairs r (by simp) (h0.trans h1.symm)
        · have hb0 : (t == r.token0) = true := beq_iff_eq.mpr h0.symm
          have hb0' : (r.token0 == t) = true := beq_iff_eq.mpr h0
          have hb1 : (t == r.token1) = false := beq_false_of_ne (Ne.symm h1)
          have hb1' : (r.token1 == t) = false := beq_false_of_ne h1
          simp only [hb0, hb0', hb1, hb1', ↓reduceIte, Bool.false_eq_true] at htk ⊢
          omega
        · have hb0 : (t == r.token0) = false := beq_false_of_ne (Ne.symm h0)
          have hb0' : (r.token0 == t) = false := beq_false_of_ne h0
          have hb1 : (t == r.token1) = true := beq_iff_eq.mpr h1.symm
          have hb1' : (r.token1 == t) = true := beq_iff_eq.mpr h1
          simp only [hb0, hb0', hb1, hb1', ↓reduceIte, Bool.false_eq_true] at htk ⊢
          omega
        · have hb0 : (t == r.token0) = false := beq_false_of_ne (Ne.symm h0)
          have hb0' : (r.token0 == t) = false := beq_false_of_ne h0
          have hb1 : (t == r.token1) = false := beq_false_of_ne (Ne.symm h1)
          have hb1' : (r.token1 == t) = false := beq_false_of_ne h1
          simp only [hb0, hb0', hb1, hb1', ↓reduceIte, Bool.false_eq_true] at htk ⊢
          omega

/--
  `transform` position replacement preserves BOTH global `debtSharesTotal` AND
  every token's `tokenConfigs[T].totalDebtShares` — even when swapping to a completely
  different pool `(newT0, newT1)` (assuming `newT0 ≠ newT1` and `newTokenId` is fresh).
-/
theorem transformReplaceHead_preserves_debtAccounting
    (s : CollateralState) (newTokenId newT0 newT1 : Nat)
    (hfresh : newTokenId ∉ s.loans.map (·.tokenId))
    (hpair : newT0 ≠ newT1)
    (hinv : DebtAccountingInvariant s) :
    DebtAccountingInvariant (s.transformReplaceHead newTokenId newT0 newT1) := by
  rcases hinv with ⟨⟨hnodup, hpairs⟩, htot, htok⟩
  cases hls : s.loans with
  | nil =>
    rw [CollateralState.transformReplaceHead, hls]
    exact ⟨⟨hnodup, hpairs⟩, htot, htok⟩
  | cons old rest =>
    rw [CollateralState.transformReplaceHead, hls]
    dsimp only
    rw [hls] at hnodup hpairs htot htok hfresh
    refine ⟨⟨?_, ?_⟩, ?_, ?_⟩
    · simp only [List.map_cons, List.nodup_cons] at hnodup hfresh ⊢
      exact ⟨hfresh, hnodup⟩
    · intro x hx
      simp only [List.mem_cons] at hx
      rcases hx with rfl | rfl | hmem
      · exact hpair
      · exact hpairs old (by simp)
      · exact hpairs x (by simp [hmem])
    · simp only [sumDebtShares_cons, Nat.zero_add] at htot ⊢
      exact htot
    · intro t
      have htk := htok t
      simp only [sumTokenDebtShares_cons] at htk ⊢
      have hzero_old :
          (if old.token0 == t then 0 else 0) + (if old.token1 == t then 0 else 0) = 0 := by
        split <;> split <;> rfl
      rw [hzero_old, Nat.zero_add]
      unfold updateTokenDebtShares
      have hnotgt0 : ¬ (0 > old.debtShares) := by omega
      simp only [hnotgt0, ↓reduceIte, Nat.sub_zero, Nat.zero_sub]
      -- First show the intermediate `afterCleanup t = sumTokenDebtShares t rest`
      have hclean :
          (if old.debtShares > 0 then
            s.tokenDebtShares t - (if t == old.token0 then old.debtShares else 0) -
              (if t == old.token1 then old.debtShares else 0)
          else
            s.tokenDebtShares t + (if t == old.token0 then 0 else 0) +
              (if t == old.token1 then 0 else 0)) = sumTokenDebtShares t rest := by
        by_cases hsh : old.debtShares = 0
        · simp only [hsh, Nat.lt_irrefl, ↓reduceIte] at htk ⊢
          have hz : (if old.token0 == t then 0 else 0) + (if old.token1 == t then 0 else 0) = 0 := by
            split <;> split <;> rfl
          have hz' : (if t == old.token0 then 0 else 0) = 0 := by split <;> rfl
          have hz'' : (if t == old.token1 then 0 else 0) = 0 := by split <;> rfl
          simp only [hz, hz', hz'', Nat.zero_add, Nat.add_zero] at htk ⊢
          exact htk
        · have hpos : old.debtShares > 0 := Nat.pos_of_ne_zero hsh
          simp only [hpos, ↓reduceIte]
          by_cases h0 : old.token0 = t <;> by_cases h1 : old.token1 = t
          · exfalso; exact hpairs old (by simp) (h0.trans h1.symm)
          · have hb0 : (t == old.token0) = true := beq_iff_eq.mpr h0.symm
            have hb0' : (old.token0 == t) = true := beq_iff_eq.mpr h0
            have hb1 : (t == old.token1) = false := beq_false_of_ne (Ne.symm h1)
            have hb1' : (old.token1 == t) = false := beq_false_of_ne h1
            simp only [hb0, hb0', hb1, hb1', ↓reduceIte, Bool.false_eq_true] at htk ⊢
            omega
          · have hb0 : (t == old.token0) = false := beq_false_of_ne (Ne.symm h0)
            have hb0' : (old.token0 == t) = false := beq_false_of_ne h0
            have hb1 : (t == old.token1) = true := beq_iff_eq.mpr h1.symm
            have hb1' : (old.token1 == t) = true := beq_iff_eq.mpr h1
            simp only [hb0, hb0', hb1, hb1', ↓reduceIte, Bool.false_eq_true] at htk ⊢
            omega
          · have hb0 : (t == old.token0) = false := beq_false_of_ne (Ne.symm h0)
            have hb0' : (old.token0 == t) = false := beq_false_of_ne h0
            have hb1 : (t == old.token1) = false := beq_false_of_ne (Ne.symm h1)
            have hb1' : (old.token1 == t) = false := beq_false_of_ne h1
            simp only [hb0, hb0', hb1, hb1', ↓reduceIte, Bool.false_eq_true] at htk ⊢
            omega
      rw [hclean]
      -- Now match `(t == newT0)` with `(newT0 == t)` and `(t == newT1)` with `(newT1 == t)`
      have hsym0 : (t == newT0) = (newT0 == t) := by
        by_cases h : t = newT0
        · subst h; rfl
        · rw [beq_false_of_ne h, beq_false_of_ne (Ne.symm h)]
      have hsym1 : (t == newT1) = (newT1 == t) := by
        by_cases h : t = newT1
        · subst h; rfl
        · rw [beq_false_of_ne h, beq_false_of_ne (Ne.symm h)]
      rw [hsym0, hsym1]
      omega

/-! ## Part 2: Enumerable Ownership (Swap-and-Pop) Bijectivity -/

/-- Exact model of `V3Vault` enumerable ownership storage:
    `ownedTokens[owner]`, `ownedTokensIndex[tokenId]`, `tokenOwner[tokenId]` (`0` = none). -/
structure OwnershipState where
  ownedTokens : Nat → List Nat
  ownedTokensIndex : Nat → Nat
  tokenOwner : Nat → Nat

/-- Bijective enumerable ownership invariant:
    1. Every owner's list has no duplicate token IDs.
    2. `tokenOwner id = u ≠ 0` iff `id ∈ ownedTokens u`.
    3. For every `id` owned by `u ≠ 0`, `ownedTokens u` has `id` at `ownedTokensIndex id`. -/
def OwnershipInvariant (o : OwnershipState) : Prop :=
  (∀ u, (o.ownedTokens u).Nodup) ∧
  (∀ id u, u ≠ 0 → (o.tokenOwner id = u ↔ id ∈ o.ownedTokens u)) ∧
  (∀ id, o.tokenOwner id ≠ 0 →
    (o.ownedTokens (o.tokenOwner id))[o.ownedTokensIndex id]? = some id)

/-- Mirrors `_addTokenToOwner(to, tokenId)` (V3Vault.sol:1393-1397). -/
def OwnershipState.addToken (o : OwnershipState) (to tokenId : Nat) : OwnershipState :=
  { ownedTokens := fun u => if u == to then o.ownedTokens u ++ [tokenId] else o.ownedTokens u
    ownedTokensIndex := fun id => if id == tokenId then (o.ownedTokens to).length else o.ownedTokensIndex id
    tokenOwner := fun id => if id == tokenId then to else o.tokenOwner id }

/-- Mirrors `_removeTokenFromOwner(from, tokenId)` swap-and-pop (V3Vault.sol:1399-1409). -/
def OwnershipState.removeToken (o : OwnershipState) (from_ tokenId : Nat) : OwnershipState :=
  let arr := o.ownedTokens from_
  let lastIdx := arr.length - 1
  let idx := o.ownedTokensIndex tokenId
  if idx != lastIdx then
    let lastId := arr.getD lastIdx 0
    let arr' := (arr.set idx lastId).dropLast
    { ownedTokens := fun u => if u == from_ then arr' else o.ownedTokens u
      ownedTokensIndex := fun id => if id == lastId then idx else o.ownedTokensIndex id
      tokenOwner := fun id => if id == tokenId then 0 else o.tokenOwner id }
  else
    let arr' := arr.dropLast
    { ownedTokens := fun u => if u == from_ then arr' else o.ownedTokens u
      ownedTokensIndex := o.ownedTokensIndex
      tokenOwner := fun id => if id == tokenId then 0 else o.tokenOwner id }

/-- Composed remove-then-add ownership transfer (`_removeTokenFromOwner` followed by `_addTokenToOwner`). -/
def OwnershipState.transferLoan (o : OwnershipState) (from_ to tokenId : Nat) : OwnershipState :=
  (o.removeToken from_ tokenId).addToken to tokenId

/-- Adding a genuinely unowned token (`tokenOwner tokenId = 0`, `to ≠ 0`) preserves
    `OwnershipInvariant`. -/
theorem addToken_preserves_ownership
    (o : OwnershipState) (to tokenId : Nat)
    (hto : to ≠ 0)
    (hunowned : o.tokenOwner tokenId = 0)
    (hinv : OwnershipInvariant o) :
    OwnershipInvariant (o.addToken to tokenId) := by
  rcases hinv with ⟨hnodup, hiff, hidx⟩
  have hnotmem : ∀ u, u ≠ 0 → tokenId ∉ o.ownedTokens u := by
    intro u hu hmem
    have := (hiff tokenId u hu).mpr hmem
    omega
  refine ⟨?_, ?_, ?_⟩
  · intro u
    dsimp only [OwnershipState.addToken]
    by_cases hu : u = to
    · subst hu
      simp only [beq_self_eq_true, ↓reduceIte]
      rw [List.nodup_append]
      refine ⟨hnodup u, by simp, ?_⟩
      intro x hx y hy hxy
      simp only [List.mem_singleton] at hy
      subst hy; subst hxy
      exact hnotmem u hto hx
    · have hbf : (u == to) = false := beq_false_of_ne hu
      simp only [hbf, Bool.false_eq_true, ↓reduceIte]
      exact hnodup u
  · intro id u hu
    dsimp only [OwnershipState.addToken]
    by_cases hid : id = tokenId
    · subst hid
      simp only [beq_self_eq_true, ↓reduceIte]
      by_cases hut : u = to
      · subst hut
        simp only [beq_self_eq_true, ↓reduceIte, List.mem_append, List.mem_singleton, or_true]
      · have hbf : (u == to) = false := beq_false_of_ne hut
        simp only [hbf, Bool.false_eq_true, ↓reduceIte]
        constructor
        · intro h; exact absurd h.symm hut
        · intro hmem; exact absurd hmem (hnotmem u hu)
    · have hbf_id : (id == tokenId) = false := beq_false_of_ne hid
      simp only [hbf_id, Bool.false_eq_true, ↓reduceIte]
      by_cases hut : u = to
      · subst hut
        simp only [beq_self_eq_true, ↓reduceIte, List.mem_append, List.mem_singleton]
        rw [hiff id u hu]
        constructor
        · intro h; exact Or.inl h
        · intro h; rcases h with h | h
          · exact h
          · exact absurd h hid
      · have hbf_u : (u == to) = false := beq_false_of_ne hut
        simp only [hbf_u, Bool.false_eq_true, ↓reduceIte]
        exact hiff id u hu
  · intro id hne
    dsimp only [OwnershipState.addToken] at hne ⊢
    by_cases hid : id = tokenId
    · subst hid
      simp only [beq_self_eq_true, ↓reduceIte]
      rw [List.getElem?_append_right (Nat.le_refl _)]
      simp
    · have hbf_id : (id == tokenId) = false := beq_false_of_ne hid
      simp only [hbf_id, Bool.false_eq_true, ↓reduceIte] at hne ⊢
      by_cases hu : o.tokenOwner id = to
      · have hbt : (o.tokenOwner id == to) = true := beq_iff_eq.mpr hu
        simp only [hbt, ↓reduceIte]
        have hsome := hidx id hne
        have hlt : o.ownedTokensIndex id < (o.ownedTokens (o.tokenOwner id)).length := by
          cases hopt : (o.ownedTokens (o.tokenOwner id))[o.ownedTokensIndex id]? with
          | none => rw [hopt] at hsome; cases hsome
          | some _ => exact List.getElem?_eq_some_iff.mp hopt |>.1
        rw [List.getElem?_append_left hlt]
        exact hsome
      · have hbf : (o.tokenOwner id == to) = false := beq_false_of_ne hu
        simp only [hbf, Bool.false_eq_true, ↓reduceIte]
        exact hidx id hne

/-! ### Helper Lemmas for Swap-and-Pop (`_removeTokenFromOwner`) -/

private theorem nodup_getElem_inj {α : Type} {l : List α} (hnd : l.Nodup)
    {i j : Nat} (hi : i < l.length) (hj : j < l.length) (heq : l[i] = l[j]) : i = j := by
  induction l generalizing i j with
  | nil => simp at hi
  | cons a tl ih =>
    rw [List.nodup_cons] at hnd
    cases i with
    | zero =>
      cases j with
      | zero => rfl
      | succ j' =>
        exfalso
        simp only [List.getElem_cons_zero, List.getElem_cons_succ] at heq
        exact hnd.1 (heq ▸ List.getElem_mem (by simp at hj; omega))
    | succ i' =>
      cases j with
      | zero =>
        exfalso
        simp only [List.getElem_cons_zero, List.getElem_cons_succ] at heq
        exact hnd.1 (heq.symm ▸ List.getElem_mem (by simp at hi; omega))
      | succ j' =>
        simp only [List.getElem_cons_succ] at heq
        have := ih hnd.2 (by simp at hi; omega) (by simp at hj; omega) heq
        omega

private theorem nodup_of_getElem_inj {α : Type} {l : List α}
    (hinj : ∀ i j (hi : i < l.length) (hj : j < l.length), l[i] = l[j] → i = j) : l.Nodup := by
  induction l with
  | nil => exact List.nodup_nil
  | cons a tl ih =>
    rw [List.nodup_cons]
    constructor
    · intro hmem
      rcases List.mem_iff_getElem.mp hmem with ⟨k, hk, hkv⟩
      have h0 : 0 = k + 1 := hinj 0 (k + 1) (by simp) (by simp; omega) (by simpa using hkv.symm)
      omega
    · apply ih
      intro i j hi hj heq
      have h := hinj (i + 1) (j + 1) (by simp; omega) (by simp; omega) (by simpa using heq)
      omega

private theorem getElem_dropLast_lt {α : Type} (l : List α) {i : Nat} (hi : i < l.dropLast.length) :
    l.dropLast[i] = l[i]'(by rw [List.length_dropLast] at hi; omega) := by
  have h1 := List.getElem?_dropLast (xs := l) (i := i)
  rw [List.length_dropLast] at hi
  simp only [hi, ↓reduceIte] at h1
  rw [List.getElem?_eq_getElem (by rw [List.length_dropLast]; omega),
      List.getElem?_eq_getElem (by omega)] at h1
  exact Option.some.inj h1

private theorem getD_last_eq {l : List Nat} (hlt : l.length - 1 < l.length) :
    l.getD (l.length - 1) 0 = l[l.length - 1] := by
  unfold List.getD
  rw [List.getElem?_eq_getElem hlt]
  rfl

private theorem dropLast_nodup {l : List Nat} (hnd : l.Nodup) : l.dropLast.Nodup := by
  apply nodup_of_getElem_inj
  intro i j hi hj heq
  rw [getElem_dropLast_lt l hi, getElem_dropLast_lt l hj] at heq
  rw [List.length_dropLast] at hi hj
  exact nodup_getElem_inj hnd (by omega) (by omega) heq

private theorem dropLast_mem_iff {l : List Nat} {idx : Nat}
    (hnd : l.Nodup) (hidx : idx < l.length) (hlast : idx = l.length - 1) (x : Nat) :
    x ∈ l.dropLast ↔ x ∈ l ∧ x ≠ l[idx] := by
  constructor
  · intro hmem
    rcases List.mem_iff_getElem.mp hmem with ⟨k, hk, hkv⟩
    rw [getElem_dropLast_lt l hk] at hkv
    rw [List.length_dropLast] at hk
    refine ⟨List.mem_iff_getElem.mpr ⟨k, by omega, hkv⟩, ?_⟩
    intro heq
    have := nodup_getElem_inj hnd (by omega) hidx (hkv.trans heq)
    omega
  · rintro ⟨hmem, hne⟩
    rcases List.mem_iff_getElem.mp hmem with ⟨k, hk, hkv⟩
    have hkne : k ≠ idx := by intro heq; subst heq; exact hne hkv.symm
    have hk_drop : k < l.dropLast.length := by rw [List.length_dropLast]; omega
    refine List.mem_iff_getElem.mpr ⟨k, hk_drop, ?_⟩
    rw [getElem_dropLast_lt l hk_drop]; exact hkv

private theorem dropLast_getElem?_of_lt {l : List Nat} {k : Nat} (hk : k < l.length - 1) :
    l.dropLast[k]? = l[k]? := by
  rw [List.getElem?_dropLast]
  simp [hk]

private theorem swapPop_getElem {l : List Nat} {idx k : Nat}
    (hk : k < ((l.set idx (l.getD (l.length - 1) 0)).dropLast).length) :
    ((l.set idx (l.getD (l.length - 1) 0)).dropLast)[k] =
      if k = idx then l.getD (l.length - 1) 0
      else l[k]'(by rw [List.length_dropLast, List.length_set] at hk; omega) := by
  rw [getElem_dropLast_lt _ hk]
  rw [List.length_dropLast, List.length_set] at hk
  rw [List.getElem_set]
  by_cases hki : idx = k
  · subst hki; simp
  · have hki' : k ≠ idx := Ne.symm hki
    simp [hki, hki']

private theorem swapPop_nodup {l : List Nat} {idx : Nat}
    (hnd : l.Nodup) (hidx : idx < l.length - 1) :
    ((l.set idx (l.getD (l.length - 1) 0)).dropLast).Nodup := by
  have hlast_lt : l.length - 1 < l.length := by omega
  have hlast_eq := getD_last_eq hlast_lt
  apply nodup_of_getElem_inj
  intro i j hi hj heq
  rw [swapPop_getElem hi, swapPop_getElem hj] at heq
  rw [List.length_dropLast, List.length_set] at hi hj
  by_cases hii : i = idx <;> by_cases hji : j = idx
  · omega
  · simp only [hii, hji, ↓reduceIte] at heq
    have := nodup_getElem_inj hnd hlast_lt (by omega) (hlast_eq.symm.trans heq)
    omega
  · simp only [hii, hji, ↓reduceIte] at heq
    have := nodup_getElem_inj hnd (by omega) hlast_lt (heq.trans hlast_eq)
    omega
  · simp only [hii, hji, ↓reduceIte] at heq
    exact nodup_getElem_inj hnd (by omega) (by omega) heq

private theorem swapPop_mem_iff {l : List Nat} {idx : Nat}
    (hnd : l.Nodup) (hidx : idx < l.length - 1) (x : Nat) :
    x ∈ (l.set idx (l.getD (l.length - 1) 0)).dropLast ↔ x ∈ l ∧ x ≠ l[idx]'(by omega) := by
  have hlast_lt : l.length - 1 < l.length := by omega
  have hlast_eq := getD_last_eq hlast_lt
  have hlen : ((l.set idx (l.getD (l.length - 1) 0)).dropLast).length = l.length - 1 := by
    rw [List.length_dropLast, List.length_set]
  constructor
  · intro hmem
    rcases List.mem_iff_getElem.mp hmem with ⟨k, hk, hkv⟩
    rw [swapPop_getElem hk] at hkv
    rw [hlen] at hk
    by_cases hki : k = idx
    · simp only [hki, ↓reduceIte] at hkv
      refine ⟨List.mem_iff_getElem.mpr ⟨l.length - 1, hlast_lt, hlast_eq.symm.trans hkv⟩, ?_⟩
      intro heq
      have := nodup_getElem_inj hnd hlast_lt (by omega) (hlast_eq.symm.trans (hkv.trans heq))
      omega
    · simp only [hki, ↓reduceIte] at hkv
      refine ⟨List.mem_iff_getElem.mpr ⟨k, by omega, hkv⟩, ?_⟩
      intro heq
      have := nodup_getElem_inj hnd (by omega) (by omega) (hkv.trans heq)
      exact hki this
  · rintro ⟨hmem, hne⟩
    rcases List.mem_iff_getElem.mp hmem with ⟨k, hk, hkv⟩
    have hkne : k ≠ idx := by intro heq; subst heq; exact hne hkv.symm
    by_cases hklast : k = l.length - 1
    · subst hklast
      have hidx_len : idx < ((l.set idx (l.getD (l.length - 1) 0)).dropLast).length := by omega
      refine List.mem_iff_getElem.mpr ⟨idx, hidx_len, ?_⟩
      rw [swapPop_getElem hidx_len]
      simp only [↓reduceIte]
      exact hlast_eq.trans hkv
    · have hk_len : k < ((l.set idx (l.getD (l.length - 1) 0)).dropLast).length := by omega
      refine List.mem_iff_getElem.mpr ⟨k, hk_len, ?_⟩
      rw [swapPop_getElem hk_len]
      simp [hkne, hkv]

private theorem swapPop_getElem?_at_idx {l : List Nat} {idx : Nat} (hidx : idx < l.length - 1) :
    ((l.set idx (l.getD (l.length - 1) 0)).dropLast)[idx]? = some (l.getD (l.length - 1) 0) := by
  have hlt : idx < ((l.set idx (l.getD (l.length - 1) 0)).dropLast).length := by
    rw [List.length_dropLast, List.length_set]; omega
  rw [List.getElem?_eq_getElem hlt, swapPop_getElem hlt]
  simp

private theorem swapPop_getElem?_of_ne {l : List Nat} {idx k : Nat}
    (hk : k < l.length - 1) (hne : k ≠ idx) :
    ((l.set idx (l.getD (l.length - 1) 0)).dropLast)[k]? = l[k]? := by
  have hlt : k < ((l.set idx (l.getD (l.length - 1) 0)).dropLast).length := by
    rw [List.length_dropLast, List.length_set]; omega
  rw [List.getElem?_eq_getElem hlt, swapPop_getElem hlt, List.getElem?_eq_getElem (by omega)]
  simp [hne]

/--
  SWAP-AND-POP BIJECTIVITY THEOREM (`V3Vault._removeTokenFromOwner`, V3Vault.sol:1399-1409):
  Removing an owned token (`o.tokenOwner tokenId = from_`, `from_ ≠ 0`) via swap-and-pop
  preserves the complete `OwnershipInvariant` (`Nodup`, exact `tokenOwner ↔ mem` bijection,
  and exact `ownedTokensIndex` inverse for every remaining token — whether removing the first,
  middle, or last element!).
-/
theorem removeToken_preserves_ownership
    (o : OwnershipState) (from_ tokenId : Nat)
    (hfrom : from_ ≠ 0)
    (hown : o.tokenOwner tokenId = from_)
    (hinv : OwnershipInvariant o) :
    OwnershipInvariant (o.removeToken from_ tokenId) := by
  rcases hinv with ⟨hnodup, hiff, hidx⟩
  have htok_ne0 : o.tokenOwner tokenId ≠ 0 := by omega
  have hidx_tok := hidx tokenId htok_ne0
  rw [hown] at hidx_tok
  rcases List.getElem?_eq_some_iff.mp hidx_tok with ⟨hidx_lt, hidx_val⟩
  have hnd_from : (o.ownedTokens from_).Nodup := hnodup from_
  rw [OwnershipState.removeToken.eq_def]
  dsimp only
  by_cases hlast : o.ownedTokensIndex tokenId = (o.ownedTokens from_).length - 1
  · -- Branch 1: removing the last element (simple pop, no swap)
    have hbne_f : (o.ownedTokensIndex tokenId != (o.ownedTokens from_).length - 1) = false := by
      simp [hlast]
    rw [hbne_f, ite_eq_right_iff.mpr (by intro h; exact absurd h Bool.false_ne_true)]
    refine ⟨?_, ?_, ?_⟩
    · intro u
      by_cases hu : u = from_
      · subst hu; simp only [beq_self_eq_true, ↓reduceIte]; exact dropLast_nodup hnd_from
      · have hbf : (u == from_) = false := beq_false_of_ne hu
        simp only [hbf, Bool.false_eq_true, ↓reduceIte]; exact hnodup u
    · intro id u hu
      by_cases hid : id = tokenId
      · subst hid
        simp only [beq_self_eq_true, ↓reduceIte]
        constructor
        · intro h; exact absurd h.symm hu
        · intro hmem
          by_cases huf : u = from_
          · subst huf
            simp only [beq_self_eq_true, ↓reduceIte] at hmem
            have hne := ((dropLast_mem_iff hnd_from hidx_lt hlast id).mp hmem).2
            exact absurd hidx_val.symm hne
          · have hbf : (u == from_) = false := beq_false_of_ne huf
            simp only [hbf, Bool.false_eq_true, ↓reduceIte] at hmem
            have := (hiff id u hu).mpr hmem
            omega
      · have hbf_id : (id == tokenId) = false := beq_false_of_ne hid
        simp only [hbf_id, Bool.false_eq_true, ↓reduceIte]
        by_cases huf : u = from_
        · subst huf
          simp only [beq_self_eq_true, ↓reduceIte]
          rw [dropLast_mem_iff hnd_from hidx_lt hlast id, hidx_val, ← hiff id u hu]
          exact ⟨fun h => ⟨h, hid⟩, fun h => h.1⟩
        · have hbf_u : (u == from_) = false := beq_false_of_ne huf
          simp only [hbf_u, Bool.false_eq_true, ↓reduceIte]
          exact hiff id u hu
    · intro id hne
      by_cases hid : id = tokenId
      · subst hid; simp at hne
      · have hbf_id : (id == tokenId) = false := beq_false_of_ne hid
        simp only [hbf_id, Bool.false_eq_true, ↓reduceIte] at hne ⊢
        by_cases hu : o.tokenOwner id = from_
        · have hbt : (o.tokenOwner id == from_) = true := beq_iff_eq.mpr hu
          simp only [hbt, ↓reduceIte]
          have hsome := hidx id hne
          rw [hu] at hsome
          rcases List.getElem?_eq_some_iff.mp hsome with ⟨hk_lt, _⟩
          have hkne : o.ownedTokensIndex id ≠ o.ownedTokensIndex tokenId := by
            intro heq
            have h1 : some id = some tokenId := by
              rw [← hsome, heq, hidx_tok]
            exact hid (Option.some.inj h1)
          rw [dropLast_getElem?_of_lt (by omega)]
          exact hsome
        · have hbf : (o.tokenOwner id == from_) = false := beq_false_of_ne hu
          simp only [hbf, Bool.false_eq_true, ↓reduceIte]
          exact hidx id hne
  · -- Branch 2: swap-and-pop (`idx < len - 1`)
    have hidx_lt_last : o.ownedTokensIndex tokenId < (o.ownedTokens from_).length - 1 := by omega
    have hlast_lt : (o.ownedTokens from_).length - 1 < (o.ownedTokens from_).length := by omega
    have hbne_t : (o.ownedTokensIndex tokenId != (o.ownedTokens from_).length - 1) = true :=
      bne_iff_ne.mpr hlast
    rw [hbne_t, ite_eq_left_iff.mpr (by intro h; exact absurd rfl h)]
    have hlast_eq : (o.ownedTokens from_).getD ((o.ownedTokens from_).length - 1) 0 =
        (o.ownedTokens from_)[(o.ownedTokens from_).length - 1] := getD_last_eq hlast_lt
    refine ⟨?_, ?_, ?_⟩
    · intro u
      by_cases hu : u = from_
      · subst hu; simp only [beq_self_eq_true, ↓reduceIte]; exact swapPop_nodup hnd_from hidx_lt_last
      · have hbf : (u == from_) = false := beq_false_of_ne hu
        simp only [hbf, Bool.false_eq_true, ↓reduceIte]; exact hnodup u
    · intro id u hu
      by_cases hid : id = tokenId
      · subst hid
        simp only [beq_self_eq_true, ↓reduceIte]
        constructor
        · intro h; exact absurd h.symm hu
        · intro hmem
          by_cases huf : u = from_
          · subst huf
            simp only [beq_self_eq_true, ↓reduceIte] at hmem
            have hne := ((swapPop_mem_iff hnd_from hidx_lt_last id).mp hmem).2
            exact absurd hidx_val.symm hne
          · have hbf : (u == from_) = false := beq_false_of_ne huf
            simp only [hbf, Bool.false_eq_true, ↓reduceIte] at hmem
            have := (hiff id u hu).mpr hmem
            omega
      · have hbf_id : (id == tokenId) = false := beq_false_of_ne hid
        simp only [hbf_id, Bool.false_eq_true, ↓reduceIte]
        by_cases huf : u = from_
        · subst huf
          simp only [beq_self_eq_true, ↓reduceIte]
          rw [swapPop_mem_iff hnd_from hidx_lt_last id, hidx_val, ← hiff id u hu]
          exact ⟨fun h => ⟨h, hid⟩, fun h => h.1⟩
        · have hbf_u : (u == from_) = false := beq_false_of_ne huf
          simp only [hbf_u, Bool.false_eq_true, ↓reduceIte]
          exact hiff id u hu
    · intro id hne
      by_cases hid : id = tokenId
      · subst hid; simp at hne
      · have hbf_id : (id == tokenId) = false := beq_false_of_ne hid
        simp only [hbf_id, Bool.false_eq_true, ↓reduceIte] at hne ⊢
        by_cases hu : o.tokenOwner id = from_
        · have hbt : (o.tokenOwner id == from_) = true := beq_iff_eq.mpr hu
          simp only [hbt, ↓reduceIte]
          by_cases hlastid : id = (o.ownedTokens from_).getD ((o.ownedTokens from_).length - 1) 0
          · have hbl : (id == (o.ownedTokens from_).getD ((o.ownedTokens from_).length - 1) 0) = true :=
              beq_iff_eq.mpr hlastid
            simp only [hbl, ↓reduceIte]
            rw [swapPop_getElem?_at_idx hidx_lt_last, hlastid]
          · have hbf_last : (id == (o.ownedTokens from_).getD ((o.ownedTokens from_).length - 1) 0) = false :=
              beq_false_of_ne hlastid
            simp only [hbf_last, Bool.false_eq_true, ↓reduceIte]
            have hsome := hidx id hne
            rw [hu] at hsome
            rcases List.getElem?_eq_some_iff.mp hsome with ⟨hk_lt, _⟩
            have hkne_idx : o.ownedTokensIndex id ≠ o.ownedTokensIndex tokenId := by
              intro heq
              have h1 : some id = some tokenId := by rw [← hsome, heq, hidx_tok]
              exact hid (Option.some.inj h1)
            have hkne_last : o.ownedTokensIndex id ≠ (o.ownedTokens from_).length - 1 := by
              intro heq
              have h1 : (o.ownedTokens from_)[o.ownedTokensIndex id]? =
                  some ((o.ownedTokens from_).getD ((o.ownedTokens from_).length - 1) 0) := by
                rw [heq, List.getElem?_eq_getElem hlast_lt, hlast_eq]
              have h2 : some id = some ((o.ownedTokens from_).getD ((o.ownedTokens from_).length - 1) 0) :=
                hsome.symm.trans h1
              exact hlastid (Option.some.inj h2)
            rw [swapPop_getElem?_of_ne (by omega) hkne_idx]
            exact hsome
        · have hbf : (o.tokenOwner id == from_) = false := beq_false_of_ne hu
          simp only [hbf, Bool.false_eq_true, ↓reduceIte]
          have hne_last : id ≠ (o.ownedTokens from_).getD ((o.ownedTokens from_).length - 1) 0 := by
            intro heq
            have hmem : id ∈ o.ownedTokens from_ :=
              List.mem_iff_getElem.mpr ⟨(o.ownedTokens from_).length - 1, hlast_lt, hlast_eq.symm.trans heq.symm⟩
            exact hu ((hiff id from_ hfrom).mpr hmem)
          have hbf_last : (id == (o.ownedTokens from_).getD ((o.ownedTokens from_).length - 1) 0) = false :=
            beq_false_of_ne hne_last
          simp only [hbf_last, Bool.false_eq_true, ↓reduceIte]
          exact hidx id hne

/-- `transferLoan` (`removeToken` followed by `addToken` for `to ≠ 0`) preserves `OwnershipInvariant`. -/
theorem transferLoan_preserves_ownership
    (o : OwnershipState) (from_ to tokenId : Nat)
    (hfrom : from_ ≠ 0) (hto : to ≠ 0)
    (hown : o.tokenOwner tokenId = from_)
    (hinv : OwnershipInvariant o) :
    OwnershipInvariant (o.transferLoan from_ to tokenId) := by
  unfold OwnershipState.transferLoan
  have hrem := removeToken_preserves_ownership o from_ tokenId hfrom hown hinv
  have hunowned : (o.removeToken from_ tokenId).tokenOwner tokenId = 0 := by
    rw [OwnershipState.removeToken.eq_def]
    dsimp only
    cases (o.ownedTokensIndex tokenId != (o.ownedTokens from_).length - 1) <;> simp
  exact addToken_preserves_ownership _ to tokenId hto hunowned hrem

end V3Vault
