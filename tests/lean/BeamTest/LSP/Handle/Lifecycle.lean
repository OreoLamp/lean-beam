/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import BeamTest.LSP.Handle.Support

open Lean
open BeamTest.LSP.Scenario

namespace BeamTest.LSP.Handle.Lifecycle

/- Edit and close/reopen invalidate old handles while fresh continuations remain usable. -/

private def contentModifiedJson : Json :=
  Json.mkObj [("code", toJson "contentModified")]

private def expectStaleHandleTwice
    (doc : DocHandle)
    (handle : Beam.LSP.RunAt.Handle)
    (text : String) : ScenarioM Unit := do
  let reqA ← runWithHandle doc handle { text }
  expectErrorContains reqA contentModifiedJson
  let reqB ← runWithHandle doc handle { text }
  expectErrorContains reqB contentModifiedJson

def checkEditInvalidation : ScenarioM Unit := do
  let cmd ← openDoc "tests/scenario/docs/CommandA.lean"
  let mintReq ← sendRunAt cmd {
    line := 0
    character := 2
    text := "def tempLifecycle : Nat := 1"
    storeHandle := true
  }
  let mint : Beam.LSP.RunAt.Result ← awaitResponseAs mintReq
  let handle ← requireStoredHandle "before edit" mint

  changeDoc cmd { line := 0, character := 23, insert := " " }
  syncDoc cmd

  let freshReq ← sendRunAt cmd {
    line := 0
    character := 2
    text := "def tempLifecycleAfterEdit : Nat := 2"
    storeHandle := true
  }
  let fresh : Beam.LSP.RunAt.Result ← awaitResponseAs freshReq
  let freshHandle ← requireStoredHandle "after edit" fresh

  expectStaleHandleTwice cmd handle "#check tempLifecycle"
  let continued ← runWithHandle cmd freshHandle { text := "#check tempLifecycleAfterEdit" }
  expectResponseContains continued <| Json.mkObj [("success", toJson true)]
  closeDoc cmd

def checkCloseInvalidation : ScenarioM Unit := do
  let branch ← openDoc "tests/scenario/docs/BranchProof.lean"
  let mintReq ← sendRunAt branch {
    line := 0
    character := 27
    text := "constructor"
    storeHandle := true
  }
  let mint : Beam.LSP.RunAt.Result ← awaitResponseAs mintReq
  let handle ← requireStoredHandle "before close" mint
  closeDoc branch

  let branch2 ← openDoc "tests/scenario/docs/BranchProof.lean"
  let freshReq ← sendRunAt branch2 {
    line := 0
    character := 27
    text := "constructor"
    storeHandle := true
  }
  let fresh : Beam.LSP.RunAt.Result ← awaitResponseAs freshReq
  let freshHandle ← requireStoredHandle "after reopen" fresh

  expectStaleHandleTwice branch2 handle "exact trivial"
  let continued ← runWithHandle branch2 freshHandle { text := "all_goals exact trivial" }
  expectResponseContains continued <| Json.mkObj [
    ("success", toJson true),
    ("proofState", Json.mkObj [("goals", Json.arr #[])])
  ]
  closeDoc branch2

def run : ScenarioM Unit := do
  checkEditInvalidation
  checkCloseInvalidation

end BeamTest.LSP.Handle.Lifecycle
