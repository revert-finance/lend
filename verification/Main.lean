/-
  Main.lean
  Executable CLI for differential testing the Lean 4 V3Vault model against
  Foundry / Solidity (`src/V3Vault.sol` & `src/InterestRateModel.sol`).
-/

import V3Vault

open V3Vault

def parseNat! (s : String) : Nat :=
  match s.toNat? with
  | some n => n
  | none => panic! s!"invalid Nat: {s}"

private def hexDigit (n : Nat) : Char :=
  match n with
  | 0 => '0' | 1 => '1' | 2 => '2' | 3 => '3'
  | 4 => '4' | 5 => '5' | 6 => '6' | 7 => '7'
  | 8 => '8' | 9 => '9' | 10 => 'a' | 11 => 'b'
  | 12 => 'c' | 13 => 'd' | 14 => 'e' | _ => 'f'

/-- Encode a `Nat` as a 32-byte (64 hex chars) big-endian EVM ABI word. -/
private def natToAbiWord (n : Nat) : String :=
  let rec go (k : Nat) (val : Nat) (acc : List Char) : List Char :=
    match k with
    | 0 => acc
    | k' + 1 => go k' (val / 16) (hexDigit (val % 16) :: acc)
  String.ofList (go 64 n [])

private def abiEncode (words : List Nat) : String :=
  "0x" ++ String.join (words.map natToAbiWord)

def parseInt! (s : String) : Int :=
  match s.toInt? with
  | some i => i
  | none => panic! s!"invalid Int: {s}"

/-- Encode a signed `Int` as a 256-bit two's-complement EVM ABI word. -/
private def intToAbiWord (i : Int) : String :=
  let n : Nat :=
    if i ≥ 0 then i.toNat
    else UINT256_MOD - (-i).toNat
  natToAbiWord n

def main (args : List String) : IO Unit := do
  match args with
  | ["abi-oracle-diff", priceS, verifyS, maxDiffS] =>
      let ok : Nat :=
        match requireMaxDifference (parseNat! priceS) (parseNat! verifyS) (parseNat! maxDiffS) with
        | .ok () => 1
        | .error _ => 0
      IO.print (abiEncode [ok])
  | ["abi-oracle-tick", deltaS, twapS] =>
      let tick := solidityTwapTick (parseInt! deltaS) (parseNat! twapS)
      IO.print ("0x" ++ intToAbiWord tick)
  | ["abi-autorange-basetick", tickS, spacingS] =>
      let bt := autoRangeBaseTick (parseInt! tickS) (parseInt! spacingS)
      IO.print ("0x" ++ intToAbiWord bt)
  | ["abi-autocompound-math", amtS, rewS, compS] =>
      let amt := parseNat! amtS
      let rew := parseNat! rewS
      let comp := parseNat! compS
      let maxAdd := calcMaxAddAmount amt rew
      let fee := calcCompoundedFee comp rew
      IO.print (abiEncode [maxAdd, fee])
  | ["abi-validate-swap", swap0S, amtInS, sqrtPS, maxDiffS] =>
      let swap0 := parseNat! swap0S != 0
      let res := validateSwapChecked swap0 (parseNat! amtInS) (parseNat! sqrtPS) (parseNat! maxDiffS)
      match res with
      | .ok out => IO.print (abiEncode [1, out])
      | .error _ => IO.print (abiEncode [0, 0])
  | ["abi-feed-combinator", dec1S, r1S, a1S, s1S, u1S, air1S, r2S, a2S, s2S, u2S, air2S] =>
      let f1 : FeedRound := ⟨parseNat! r1S, parseInt! a1S, parseNat! s1S, parseNat! u1S, parseNat! air1S⟩
      let f2 : FeedRound := ⟨parseNat! r2S, parseInt! a2S, parseNat! s2S, parseNat! u2S, parseNat! air2S⟩
      let r := combineChainlinkFeeds (parseNat! dec1S) f1 f2
      IO.print ("0x" ++ natToAbiWord r.roundId ++ intToAbiWord r.answer ++
                natToAbiWord r.startedAt ++ natToAbiWord r.updatedAt ++ natToAbiWord r.answeredInRound)
  | ["liq", debtS, fvS, cvS] =>
      let r := calculateLiquidation (parseNat! debtS) (parseNat! fvS) (parseNat! cvS)
      IO.println s!"{r.liquidationValue} {r.liquidatorCost} {r.reserveCost}"
  | ["abi-liq", debtS, fvS, cvS] =>
      let r := calculateLiquidation (parseNat! debtS) (parseNat! fvS) (parseNat! cvS)
      IO.print (abiEncode [r.liquidationValue, r.liquidatorCost, r.reserveCost])
  | ["irm", baseYrS, multYrS, jumpYrS, kinkS, cashS, debtS] =>
      let irm : InterestRateParams := {
        baseRatePerSecondX64 := parseNat! baseYrS / YEAR_SECS
        multiplierPerSecondX64 := parseNat! multYrS / YEAR_SECS
        jumpMultiplierPerSecondX64 := parseNat! jumpYrS / YEAR_SECS
        kinkX64 := parseNat! kinkS
      }
      let (br, sr) := getRatesPerSecondX64 irm (parseNat! cashS) (parseNat! debtS)
      IO.println s!"{br} {sr}"
  | ["abi-irm", baseYrS, multYrS, jumpYrS, kinkS, cashS, debtS] =>
      let irm : InterestRateParams := {
        baseRatePerSecondX64 := parseNat! baseYrS / YEAR_SECS
        multiplierPerSecondX64 := parseNat! multYrS / YEAR_SECS
        jumpMultiplierPerSecondX64 := parseNat! jumpYrS / YEAR_SECS
        kinkX64 := parseNat! kinkS
      }
      let (br, sr) := getRatesPerSecondX64 irm (parseNat! cashS) (parseNat! debtS)
      IO.print (abiEncode [br, sr])
  | ["conv", amountS, rateS] =>
      let a := parseNat! amountS
      let r := parseNat! rateS
      IO.println s!"{convertToSharesDown a r} {convertToSharesUp a r} {convertToAssetsDown a r} {convertToAssetsUp a r}"
  | ["abi-conv", amountS, rateS] =>
      let a := parseNat! amountS
      let r := parseNat! rateS
      IO.print (abiEncode [convertToSharesDown a r, convertToSharesUp a r,
                           convertToAssetsDown a r, convertToAssetsUp a r])
  | ["accrue", baseYrS, multYrS, jumpYrS, kinkS, balS, dshS, odrS, olrS, rfS, lastS, nowS] =>
      let irm : InterestRateParams := {
        baseRatePerSecondX64 := parseNat! baseYrS / YEAR_SECS
        multiplierPerSecondX64 := parseNat! multYrS / YEAR_SECS
        jumpMultiplierPerSecondX64 := parseNat! jumpYrS / YEAR_SECS
        kinkX64 := parseNat! kinkS
      }
      let (ndr, nlr) := calculateGlobalInterest irm
        (parseNat! balS) (parseNat! dshS) (parseNat! odrS) (parseNat! olrS)
        (parseNat! rfS) (parseNat! lastS) (parseNat! nowS)
      IO.println s!"{ndr} {nlr}"
  | ["abi-accrue", baseYrS, multYrS, jumpYrS, kinkS, balS, dshS, odrS, olrS, rfS, lastS, nowS] =>
      let irm : InterestRateParams := {
        baseRatePerSecondX64 := parseNat! baseYrS / YEAR_SECS
        multiplierPerSecondX64 := parseNat! multYrS / YEAR_SECS
        jumpMultiplierPerSecondX64 := parseNat! jumpYrS / YEAR_SECS
        kinkX64 := parseNat! kinkS
      }
      let (ndr, nlr) := calculateGlobalInterest irm
        (parseNat! balS) (parseNat! dshS) (parseNat! odrS) (parseNat! olrS)
        (parseNat! rfS) (parseNat! lastS) (parseNat! nowS)
      IO.print (abiEncode [ndr, nlr])
  | _ =>
      IO.eprintln "Usage: v3vault-cli <liq|abi-liq|irm|abi-irm|conv|abi-conv|accrue|abi-accrue> ..."
      IO.Process.exit 1
