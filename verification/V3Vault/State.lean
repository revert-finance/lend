/-
  V3Vault/State.lean
  Executable state-transition model of Revert Lend's V3Vault.sol core accounting:
    - accrueInterest (_updateGlobalInterest)
    - deposit / mint (_deposit)
    - withdraw / redeem (_withdraw)
    - borrow
    - repay (_repay)
    - liquidate
    - withdrawReserves
-/

import V3Vault.Math

namespace V3Vault

structure VaultState where
  irm : InterestRateParams
  balance : Nat                     -- IERC20(asset).balanceOf(address(this))
  totalSupply : Nat                 -- ERC20 totalSupply of lender shares
  debtSharesTotal : Nat             -- sum of all loan debtShares
  loans : List (Nat × Nat)          -- (tokenId, debtShares)
  lastDebtExchangeRateX96 : Nat     -- initialized to Q96
  lastLendExchangeRateX96 : Nat     -- initialized to Q96
  lastExchangeRateUpdate : Nat      -- timestamp (0 before first update)
  reserveFactorX32 : Nat            -- <= Q32
  reserveProtectionFactorX32 : Nat  -- >= MIN_RESERVE_PROTECTION_FACTOR_X32
  globalLendLimit : Nat
  globalDebtLimit : Nat
  minLoanSize : Nat
  deriving Repr

inductive VaultError where
  | globalLendLimit
  | globalDebtLimit
  | minLoanSize
  | insufficientLiquidity
  | noSharesRepayed
  | collateralFail
  | notLiquidatable
  | zeroExchangeRate
  | reserveLiqError (e : ReserveLiqError)
  | liqMathError (e : CheckedLiqError)
  deriving Repr, DecidableEq

def VaultState.getLoanDebtShares (s : VaultState) (tokenId : Nat) : Nat :=
  match s.loans.find? (fun p => p.1 == tokenId) with
  | some (_, shares) => shares
  | none => 0

def VaultState.setLoanDebtShares (s : VaultState) (tokenId shares : Nat) : List (Nat × Nat) :=
  let filtered := s.loans.filter (fun p => p.1 != tokenId)
  if shares == 0 then filtered else (tokenId, shares) :: filtered

def VaultState.sumLoanShares (s : VaultState) : Nat :=
  s.loans.foldl (fun acc p => acc + p.2) 0

/-- Mirrors `V3Vault._updateGlobalInterest`. -/
def VaultState.accrue (s : VaultState) (now : Nat) : VaultState :=
  if now > s.lastExchangeRateUpdate then
    let (newDebt, newLend) :=
      calculateGlobalInterest s.irm s.balance s.debtSharesTotal
        s.lastDebtExchangeRateX96 s.lastLendExchangeRateX96
        s.reserveFactorX32 s.lastExchangeRateUpdate now
    { s with
      lastDebtExchangeRateX96 := newDebt
      lastLendExchangeRateX96 := newLend
      lastExchangeRateUpdate := now }
  else
    s

/-- Mirrors `V3Vault._deposit` (ignoring daily limit & permit2). -/
def VaultState.deposit (s : VaultState) (now amount : Nat) (isShare : Bool)
    : Except VaultError (VaultState × Nat × Nat) :=
  let s := s.accrue now
  if s.lastLendExchangeRateX96 == 0 then .error .zeroExchangeRate
  else
    let assets := if isShare then convertToAssetsUp amount s.lastLendExchangeRateX96 else amount
    let shares := if isShare then amount else convertToSharesDown amount s.lastLendExchangeRateX96
    let newTotalAssets := convertToAssetsUp (s.totalSupply + shares) s.lastLendExchangeRateX96
    if newTotalAssets > s.globalLendLimit then .error .globalLendLimit
    else
      let s' := { s with
        balance := s.balance + assets
        totalSupply := s.totalSupply + shares }
      .ok (s', assets, shares)

/-- Mirrors `V3Vault._withdraw` (with caller's share balance `ownerBalance`). -/
def VaultState.withdraw (s : VaultState) (now amount ownerBalance : Nat) (isShare : Bool)
    : Except VaultError (VaultState × Nat × Nat) :=
  let s := s.accrue now
  if s.lastLendExchangeRateX96 == 0 then .error .zeroExchangeRate
  else
    let assets0 := if isShare then convertToAssetsDown amount s.lastLendExchangeRateX96 else amount
    let shares0 := if isShare then amount else convertToSharesUp amount s.lastLendExchangeRateX96
    let assets := if shares0 > ownerBalance then convertToAssetsDown ownerBalance s.lastLendExchangeRateX96 else assets0
    let shares := if shares0 > ownerBalance then ownerBalance else shares0
    if s.balance < assets then .error .insufficientLiquidity
    else
      let s' := { s with
        balance := s.balance - assets
        totalSupply := s.totalSupply - shares }
      .ok (s', assets, shares)

/-- Mirrors `V3Vault.borrow` (for a loan with oracle value `fullValue` and `cfX32`). -/
def VaultState.borrow (s : VaultState) (now tokenId assets fullValue cfX32 : Nat)
    : Except VaultError (VaultState × Nat) :=
  let s := s.accrue now
  if s.lastDebtExchangeRateX96 == 0 then .error .zeroExchangeRate
  else
    let shares := convertToSharesUp assets s.lastDebtExchangeRateX96
    let prevShares := s.getLoanDebtShares tokenId
    let loanDebtShares := prevShares + shares
    let newDebtSharesTotal := s.debtSharesTotal + shares
    if newDebtSharesTotal > convertToSharesDown s.globalDebtLimit s.lastDebtExchangeRateX96 then
      .error .globalDebtLimit
    else
      let debt := convertToAssetsUp loanDebtShares s.lastDebtExchangeRateX96
      if debt < s.minLoanSize then .error .minLoanSize
      else if !isLoanHealthy debt fullValue cfX32 true then .error .collateralFail
      else if s.balance < assets then .error .insufficientLiquidity
      else
        let s' := { s with
          balance := s.balance - assets
          debtSharesTotal := newDebtSharesTotal
          loans := s.setLoanDebtShares tokenId loanDebtShares }
        .ok (s', shares)

/-- Mirrors `V3Vault._repay`. -/
def VaultState.repay (s : VaultState) (now tokenId amount : Nat) (isShare : Bool)
    : Except VaultError (VaultState × Nat × Nat) :=
  let s := s.accrue now
  if s.lastDebtExchangeRateX96 == 0 then .error .zeroExchangeRate
  else
    let currentShares := s.getLoanDebtShares tokenId
    let assets0 := if isShare then convertToAssetsUp amount s.lastDebtExchangeRateX96 else amount
    let shares0 := if isShare then amount else convertToSharesDown amount s.lastDebtExchangeRateX96
    if shares0 == 0 then .error .noSharesRepayed
    else
      let assets := if shares0 > currentShares then convertToAssetsUp currentShares s.lastDebtExchangeRateX96 else assets0
      let shares := if shares0 > currentShares then currentShares else shares0
      let loanDebtShares := currentShares - shares
      if currentShares != shares && convertToAssetsUp loanDebtShares s.lastDebtExchangeRateX96 < s.minLoanSize then
        .error .minLoanSize
      else
        let s' := { s with
          balance := s.balance + assets
          debtSharesTotal := s.debtSharesTotal - shares
          loans := s.setLoanDebtShares tokenId loanDebtShares }
        .ok (s', assets, shares)

/-- Mirrors `V3Vault.withdrawReserves`. -/
def VaultState.withdrawReserves (s : VaultState) (now amount : Nat)
    : Except VaultError VaultState :=
  let s := s.accrue now
  let protectedReserves :=
    convertToAssetsUp s.totalSupply s.lastLendExchangeRateX96 * s.reserveProtectionFactorX32 / Q32
  let reserves :=
    getReserves s.balance s.debtSharesTotal s.totalSupply
      s.lastDebtExchangeRateX96 s.lastLendExchangeRateX96
  let unprotected := if reserves > protectedReserves then reserves - protectedReserves else 0
  let available := min s.balance unprotected
  if amount > available then .error .insufficientLiquidity
  else .ok { s with balance := s.balance - amount }

/-- Helper for the reserve/bad-debt settlement leg of `V3Vault.liquidate`. -/
def VaultState.applyReserveLiquidation
    (s : VaultState) (tokenId debtShares : Nat) (liq : LiquidationResult)
    : Except VaultError (VaultState × LiquidationResult × Nat) :=
  if liq.reserveCost != 0 then
    match handleReserveLiquidationChecked liq.reserveCost s.balance s.debtSharesTotal
            s.totalSupply s.lastDebtExchangeRateX96 s.lastLendExchangeRateX96 with
    | .error e => .error (.reserveLiqError e)
    | .ok res =>
      .ok ({ s with
        balance := s.balance + liq.liquidatorCost
        debtSharesTotal := s.debtSharesTotal - debtShares
        loans := s.setLoanDebtShares tokenId 0
        lastLendExchangeRateX96 := res.newLendRateX96 }, liq, res.missing)
  else
    .ok ({ s with
      balance := s.balance + liq.liquidatorCost
      debtSharesTotal := s.debtSharesTotal - debtShares
      loans := s.setLoanDebtShares tokenId 0 }, liq, 0)

/-- Mirrors `V3Vault.liquidate`. -/
def VaultState.liquidate (s : VaultState) (now tokenId fullValue cfX32 : Nat)
    : Except VaultError (VaultState × LiquidationResult × Nat) :=
  let s := s.accrue now
  let debtShares := s.getLoanDebtShares tokenId
  let debt := convertToAssetsUp debtShares s.lastDebtExchangeRateX96
  if isLoanHealthy debt fullValue cfX32 false then .error .notLiquidatable
  else
    let collateralValue := calcCollateralValue fullValue cfX32
    match calculateLiquidationChecked debt fullValue collateralValue with
    | .error e => .error (.liqMathError e)
    | .ok liq => s.applyReserveLiquidation tokenId debtShares liq

end V3Vault
