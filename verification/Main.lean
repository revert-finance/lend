/-
  Main.lean
  Native CLI (`aero-lend-cli`) exposing Aero Lean 4 models for Foundry `vm.ffi` differential fuzzing
  against unmodified `revert-finance/lend` (`aero` @ `2ab73c8`) Solidity bytecode.
-/

import AeroLend

open AeroLend

def padHex64 (n : Nat) : String :=
  let digits := Nat.toDigits 16 n
  let s := String.ofList digits
  let padLen := if s.length < 64 then 64 - s.length else 0
  String.ofList (List.replicate padLen '0') ++ s

def encodeUint256 (n : Nat) : String := padHex64 n

def encodeInt256 (i : Int) : String :=
  if i ≥ 0 then
    padHex64 i.toNat
  else
    padHex64 (UINT256_MOD - ((-i).toNat % UINT256_MOD))

def parseInt! (s : String) : Int :=
  match s.toInt? with
  | some v => v
  | none => 0

def parseNat! (s : String) : Nat :=
  match s.toNat? with
  | some v => v
  | none => 0

def main (args : List String) : IO Unit := do
  match args with
  | ["abi-calc-out-min", swap0Str, amtStr, sqrtPStr, diffStr] =>
    let swap0 := swap0Str == "1"
    let amt := parseNat! amtStr
    let sqrtP := parseNat! sqrtPStr
    let diff := parseNat! diffStr
    match aeroCalculateAmountOutMin swap0 amt sqrtP diff with
    | .ok out =>
      IO.println ("0x" ++ encodeUint256 1 ++ encodeUint256 out)
    | .error _ =>
      IO.println ("0x" ++ encodeUint256 0 ++ encodeUint256 0)

  | ["abi-sum-mul-div", aStr, bStr, cStr, dStr, denStr] =>
    match sumMulDivChecked (parseNat! aStr) (parseNat! bStr) (parseNat! cStr) (parseNat! dStr) (parseNat! denStr) with
    | .ok out =>
      IO.println ("0x" ++ encodeUint256 1 ++ encodeUint256 out)
    | .error _ =>
      IO.println ("0x" ++ encodeUint256 0 ++ encodeUint256 0)

  | ["abi-compound-outcome", availStr, usedStr] =>
    match compoundOutcomeCheck (parseNat! availStr) (parseNat! usedStr) with
    | .ok () => IO.println ("0x" ++ encodeUint256 1)
    | .error _ => IO.println ("0x" ++ encodeUint256 0)

  | ["abi-reserve-liq-aero", rcStr, resStr, tsStr, etsStr, lrStr, dminStr, dmaxStr, dleftStr, rtStr] =>
    let out := handleReserveLiquidationAero {
      reserveCost := parseNat! rcStr
      reserves := parseNat! resStr
      totalSupply := parseNat! tsStr
      effectiveTotalSupply := parseNat! etsStr
      lendExchangeRateX96 := parseNat! lrStr
      dailyDebtIncreaseLimitMin := parseNat! dminStr
      maxDailyDebtIncreaseX32 := parseNat! dmaxStr
      dailyDebtIncreaseLimitLeft := parseNat! dleftStr
      resetToday := rtStr == "1"
    }
    IO.println ("0x" ++ encodeUint256 out.missing ++ encodeUint256 out.newLendExchangeRateX96 ++
      encodeUint256 out.newDailyDebtIncreaseLimitLeft)

  | ["abi-stock-twap-tick", deltaStr, periodStr] =>
    match stockTwapMeanTick (parseInt! deltaStr) (parseNat! periodStr) with
    | .ok t => IO.println ("0x" ++ encodeUint256 1 ++ encodeInt256 t)
    | .error _ => IO.println ("0x" ++ encodeUint256 0 ++ encodeInt256 0)

  | _ =>
    IO.eprintln "Usage: aero-lend-cli <subcommand> <args...>"
    IO.Process.exit 1
