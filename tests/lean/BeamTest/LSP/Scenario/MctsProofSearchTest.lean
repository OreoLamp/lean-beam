/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import BeamTest.LSP.Handle.Support
import BeamTest.LSP.Scenario.MctsProofFixture

open Lean
open BeamTest.LSP.Handle
open BeamTest.LSP.Scenario

namespace BeamTest.LSP.Scenario.MctsProofSearchTest

/- Directed lifetime checks for proof-search branches. SearchWorkloadReport owns seeded playouts. -/

private def invalidParamsJson : Json :=
  Json.mkObj [("code", toJson "invalidParams")]

private def contentModifiedJson : Json :=
  Json.mkObj [("code", toJson "contentModified")]

private def awaitOpenProofHandle (label : String) (req : ReqHandle) :
    ScenarioM Beam.LSP.RunAt.Handle := do
  let result : Beam.LSP.RunAt.Result ← awaitResponseAs req
  let handle ← requireStoredHandle label result
  let some proofState := result.proofState?
    | throw <| IO.userError s!"{label}: expected proofState"
  if proofState.goals.isEmpty then
    throw <| IO.userError s!"{label}: expected an unfinished proof"
  pure handle

private def mintBranch (doc : DocHandle) (root : Beam.LSP.RunAt.Handle) :
    ScenarioM Beam.LSP.RunAt.Handle := do
  let req ← runWithHandle doc root { text := "constructor", storeHandle := true }
  let branch ← awaitOpenProofHandle "mint search branch" req
  if branch.value == root.value then
    throw <| IO.userError "expected a search branch with its own handle"
  pure branch

private def expectHandleError (doc : DocHandle) (handle : Beam.LSP.RunAt.Handle)
    (expected : Json) : ScenarioM Unit := do
  let req ← runWithHandle doc handle { text := "skip" }
  expectErrorContains req expected

private def checkReleaseRejectsReuse (doc : DocHandle) (root : Beam.LSP.RunAt.Handle) :
    ScenarioM Unit := do
  let branch ← mintBranch doc root
  releaseHandle doc branch
  expectHandleError doc branch invalidParamsJson

private def checkLinearFailureConsumesBranch (doc : DocHandle) (root : Beam.LSP.RunAt.Handle) :
    ScenarioM Unit := do
  let branch ← mintBranch doc root
  let req ← runWithHandle doc branch {
    text := "exact MissingMctsWitness"
    storeHandle := true
    linear := true
  }
  let result : Beam.LSP.RunAt.Result ← awaitResponseAs req
  if result.success then
    throw <| IO.userError "expected semantic failure from bad search probe"
  if result.proofState?.isNone then
    throw <| IO.userError "failed search probe omitted proofState"
  if result.handle?.isSome then
    throw <| IO.userError "failed search probe returned a successor handle"
  expectHandleError doc branch invalidParamsJson

private def checkEditInvalidatesRootAndBranch (doc : DocHandle) (root : Beam.LSP.RunAt.Handle) :
    ScenarioM Unit := do
  let branch ← mintBranch doc root
  changeDoc doc { line := 0, character := 0, insert := " " }
  syncDoc doc
  expectHandleError doc root contentModifiedJson
  expectHandleError doc branch contentModifiedJson

def main : IO Unit := BeamTest.LSP.Scenario.run do
  for check in [checkReleaseRejectsReuse, checkLinearFailureConsumesBranch,
      checkEditInvalidatesRootAndBranch] do
    let doc ← openDoc MctsProofFixture.path
    let req ← sendRunAt doc MctsProofFixture.rootProbe
    let root ← awaitOpenProofHandle "mint search root" req
    check doc root
    closeDoc doc

end BeamTest.LSP.Scenario.MctsProofSearchTest

def main := BeamTest.LSP.Scenario.MctsProofSearchTest.main
