/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import BeamTest.Case
import BeamTest.LSP.Requests.Support

open Lean
open BeamTest.LSP.Scenario
open BeamTest.LSP.Requests.Support

namespace BeamTest.LSP.Requests.Goals.BasicTest

private def invalidParamsJson : Json :=
  Json.mkObj [("code", toJson "invalidParams")]

private def goalFixture : String :=
  "tests/save_olean_project/GoalSmoke.lean"

private structure GoalsSuccessRow where
  label : String
  position : Lean.Lsp.Position
  useAfter : Bool
  expectedTargets : Array String

private def requireGoalTargets (label : String) (expected : Array String)
    (goals : Beam.LSP.Lib.ProofState) : ScenarioM Unit := do
  let actual := goals.goals.map (·.target)
  unless actual == expected do
    throw <| IO.userError s!"{label}: expected targets {expected}, got {(toJson goals).compress}"

private def checkGoalsTargets (doc : DocHandle) (row : GoalsSuccessRow) : ScenarioM Unit := do
  let req ← sendGoals doc {
    line := row.position.line
    character := row.position.character
    useAfter := row.useAfter
  }
  let goals : Beam.LSP.Lib.ProofState ← awaitResponseAs req
  requireGoalTargets row.label row.expectedTargets goals

private def runGoalsSuccess (row : GoalsSuccessRow) : ScenarioM Unit := do
  let doc ← openDoc goalFixture
  checkGoalsTargets doc row
  closeDoc doc

private def goalsPrevRow : GoalsSuccessRow := {
  label := "goals prev"
  position := ⟨1, 2⟩
  useAfter := false
  expectedTargets := #["True"]
}

private def goalsAfterRow : GoalsSuccessRow := {
  label := "goals after"
  position := ⟨1, 2⟩
  useAfter := true
  expectedTargets := #[]
}

def checkGoalsPrev : ScenarioM Unit := runGoalsSuccess goalsPrevRow

def checkGoalsAfter : ScenarioM Unit := runGoalsSuccess goalsAfterRow

private structure InvalidRequestRow where
  position : Lean.Lsp.Position
  useAfter : Bool

private def runInvalidRequest (row : InvalidRequestRow) : ScenarioM Unit := do
  let doc ← openDoc goalFixture
  let req ← sendGoals doc {
    line := row.position.line
    character := row.position.character
    useAfter := row.useAfter
  }
  expectErrorContains req invalidParamsJson
  closeDoc doc

private def invalidPositionRow (useAfter : Bool) : InvalidRequestRow := {
  position := ⟨99, 0⟩
  useAfter
}

private def invalidCharacterRow (useAfter : Bool) : InvalidRequestRow := {
  position := ⟨1, 200⟩
  useAfter
}

def checkGoalsPrevInvalidPosition : ScenarioM Unit :=
  runInvalidRequest (invalidPositionRow false)

def checkGoalsPrevInvalidCharacter : ScenarioM Unit :=
  runInvalidRequest (invalidCharacterRow false)

def checkGoalsAfterInvalidPosition : ScenarioM Unit :=
  runInvalidRequest (invalidPositionRow true)

def checkGoalsAfterInvalidCharacter : ScenarioM Unit :=
  runInvalidRequest (invalidCharacterRow true)

private def runStaleVersion (useAfter : Bool) : ScenarioM Unit := do
  let doc ← openDoc goalFixture
  let req ← sendGoals doc {
    version? := some 0
    line := 1
    character := 2
    useAfter
  }
  expectContentModified req
  closeDoc doc

def checkGoalsPrevStaleVersion : ScenarioM Unit :=
  runStaleVersion false

def checkGoalsAfterStaleVersion : ScenarioM Unit :=
  runStaleVersion true

def checkGoalsTermPlaceholdersAndLineHint : ScenarioM Unit := do
  let doc ← openDoc "tests/scenario/docs/RunAtPlaceholders.lean"
  syncDoc doc

  let rows : Array GoalsSuccessRow := #[
    ⟨"goals term sorry before", ⟨0, 65⟩, false, #["q"]⟩,
    ⟨"goals term sorry after", ⟨0, 65⟩, true, #["q"]⟩,
    ⟨"goals term hole", ⟨2, 50⟩, false, #["Nat"]⟩,
    ⟨"goals nested sorry", ⟨7, 31⟩, false, #["0 < n"]⟩
  ]
  for row in rows do
    checkGoalsTargets doc row

  let noGoalOutcome ← awaitReq (← sendGoals doc { line := 0, character := 0, useAfter := false })
  unless noGoalOutcome.errorCode? == some "invalidParams" &&
      noGoalOutcome.errorMessage.contains "theorem termSorry" do
    throw <| IO.userError
      s!"goals non-goal line hint: unexpected outcome code={repr noGoalOutcome.errorCode?} msg={noGoalOutcome.errorMessage}"

  closeDoc doc

def run : ScenarioM Unit := do
  checkGoalsPrev
  checkGoalsAfter
  checkGoalsPrevInvalidPosition
  checkGoalsPrevInvalidCharacter
  checkGoalsAfterInvalidPosition
  checkGoalsAfterInvalidCharacter
  checkGoalsPrevStaleVersion
  checkGoalsAfterStaleVersion
  checkGoalsTermPlaceholdersAndLineHint

/-- One Lean server with the Beam plugin runs this family. -/
@[beam_case inprocess "lsp.goals" needs "lean-worker"]
def case : IO Unit := BeamTest.LSP.Scenario.run run

end BeamTest.LSP.Requests.Goals.BasicTest
