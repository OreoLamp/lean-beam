/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import Init.System.IO

/-!
The fast runner owns selection and reporting. Case modules own their setup and assertions.
Pure checks are functions so registering a case or reading its name does not evaluate it.
-/

namespace BeamTest.FastTest

private inductive Suite where
  | pure
  | runtime
  deriving BEq

private def Suite.name : Suite → String
  | .pure => "pure"
  | .runtime => "runtime"

private structure Case (Check : Type) where
  id : String
  check : Check

private def pureCases : Array (Case (Unit → Except String Unit)) := #[]

private def runtimeCases : Array (Case (IO Unit)) := #[]

private inductive Selection where
  | all
  | suite (suite : Suite)
  | matching (namePrefix : String)

private def Selection.includes (selection : Selection) (suite : Suite) (id : String) : Bool :=
  match selection with
  | .all => true
  | .suite selected => selected == suite
  | .matching namePrefix => namePrefix.isPrefixOf id

private def Selection.description : Selection → String
  | .all => "all suites"
  | .suite selected => s!"suite {selected.name}"
  | .matching namePrefix => s!"prefix {namePrefix.quote}"

private inductive Command where
  | list
  | run (selection : Selection)

private def parseCommand : List String → Except String Command
  | [] => .ok (.run .all)
  | ["--list"] => .ok .list
  | ["--suite", "pure"] => .ok (.run (.suite .pure))
  | ["--suite", "runtime"] => .ok (.run (.suite .runtime))
  | ["--suite", value] => .error s!"unknown suite {value.quote}"
  | ["--filter", ""] => .error "the case prefix must be nonempty"
  | ["--filter", namePrefix] => .ok (.run (.matching namePrefix))
  | args => .error s!"invalid arguments {repr args}"

private def reject (message : String) : IO UInt32 := do
  IO.eprintln message
  IO.eprintln "usage: beam-fast-test [--list | --suite pure|runtime | --filter PREFIX]"
  return 2

private def runCases (stdout : IO.FS.Stream) (suite : Suite) (cases : Array (Case α))
    (execute : α → IO Unit) : IO Unit := do
  for testCase in cases do
    let label := s!"{suite.name} {testCase.id}"
    stdout.putStrLn s!"start {label}"
    -- Retain the case label in captured output even when execution aborts on a Lean panic.
    stdout.flush
    try
      execute testCase.check
    catch error =>
      throw <| IO.userError s!"{label}: {error}"
    stdout.putStrLn s!"pass {label}"

def main (args : List String) : IO UInt32 := do
  match parseCommand args with
  | .error message => reject message
  | .ok command =>
    let selection : Selection := match command with
      | .list => .all
      | .run selection => selection
    let selectedPure := pureCases.filter (fun testCase => selection.includes .pure testCase.id)
    let selectedRuntime := runtimeCases.filter (fun testCase => selection.includes .runtime testCase.id)
    if selectedPure.isEmpty && selectedRuntime.isEmpty then
      return ← reject s!"no test cases selected for {selection.description}"
    let stdout ← IO.getStdout
    match command with
    | .list =>
      for testCase in selectedPure do
        stdout.putStrLn s!"pure {testCase.id}"
      for testCase in selectedRuntime do
        stdout.putStrLn s!"runtime {testCase.id}"
      return 0
    | .run _ =>
      try
        runCases stdout .pure selectedPure (fun check => IO.ofExcept (check ()))
        runCases stdout .runtime selectedRuntime (fun check => check)
        return 0
      catch error =>
        IO.eprintln s!"FAIL {error}"
        return 1

end BeamTest.FastTest

def main := BeamTest.FastTest.main
