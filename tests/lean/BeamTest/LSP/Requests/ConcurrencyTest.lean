/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import BeamTest.Case
import BeamTest.Fixture
import BeamTest.Fixtures.TodoFixture
import BeamTest.LSP.Gate
import BeamTest.LSP.Requests.Interference
import BeamTest.LSP.Requests.Support

/-!
The one owner of the plugin's cross-request isolation: requests of every method, in flight together
on several documents while another document is edited and synced, each answer as they do alone.
One document's `runAt` stays held by a `Gate` throughout, so the others must complete while it is
pending, and it must still succeed once released.
-/

open Lean
open BeamTest.LSP
open BeamTest.LSP.Scenario
open BeamTest.LSP.Requests.Interference
open BeamTest.LSP.Requests.Support

namespace BeamTest.LSP.Requests.ConcurrencyTest

private def depA : System.FilePath := "tests/lean/BeamTest/Fixtures/Deps/DepA.lean"

private def requireSaved (label : String) (outDir : System.FilePath) (req : ReqHandle) : ScenarioM Unit := do
  let completion : Beam.LSP.Save.SaveArtifactsCompletion ← awaitResponseAs req
  let .success saved := completion
    | throw <| IO.userError s!"{label}: save failed: {(toJson completion).compress}"
  unless saved.written && saved.version == 1 do
    throw <| IO.userError s!"{label}: expected version 1 written, got {(toJson saved).compress}"
  for ext in ["olean", "ilean", "c"] do
    expectFileExists s!"{label} {ext}" (outDir / s!"DepA.{ext}")

private def checkTodo (label : String) (todos : Beam.LSP.Todo.TodoResult) : ScenarioM Unit := do
  requireTodoKindCount s!"{label} sorries" .sorry 1 todos
  requireTodoKindCount s!"{label} incomplete proofs" .incompleteProof 1 todos
  let incomplete ← requireTodoKind s!"{label} incomplete proof" .incompleteProof todos
  let some proofState := incomplete.proofState?
    | throw <| IO.userError s!"{label}: expected proofState, got {(toJson incomplete).compress}"
  requireSingleGoalTarget label "True" proofState

private def repeated (count : Nat) (send : Nat → ScenarioM α) : ScenarioM (List α) :=
  (List.range count).mapM send

def run (gate : Gate) : ScenarioM Unit := do
  let held ← openDoc (← gate.document)
  let saveDoc ← openDoc depA
  let todoDoc ← openDoc BeamTest.Fixtures.TodoFixture.repoPath
  let goalsDoc ← openDoc "tests/save_olean_project/GoalSmoke.lean"
  let proofDoc ← openDoc "tests/scenario/docs/SimpleProof.lean"
  let cmdDoc ← openDoc "tests/scenario/docs/CommandB.lean"
  let editDoc ← openDoc "tests/scenario/docs/SimpleProofB.lean"
  let depAText ← IO.FS.readFile depA
  let outDir ← mkTmpDir "beam-lsp-concurrency"

  let heldReq ← sendRunAt held { line := Gate.heldLine, character := Gate.heldCharacter, text := "exact trivial" }
  gate.awaitStarted
  let readinessReqs ← repeated 3 fun _ => sendSaveReadiness saveDoc
  let barrierReqs ← repeated 2 fun _ => sendDiagnosticsBarrier saveDoc
  let saveReqs ← repeated 2 fun i => do
    let dir := outDir / s!"artifact-{i}"
    pure (dir, ← sendSaveArtifacts saveDoc {
      expectedVersionOverride? := some 1
      expectedTextHashOverride? := some (hash depAText)
      oleanFile := (dir / "DepA.olean").toString
      ileanFile := (dir / "DepA.ilean").toString
      cFile := (dir / "DepA.c").toString
    })
  let todoReqs ← repeated 3 fun _ => sendTodo todoDoc {
    startLine := BeamTest.Fixtures.TodoFixture.startLine
    startCharacter := BeamTest.Fixtures.TodoFixture.startCharacter
    endLine := BeamTest.Fixtures.TodoFixture.endLine
    endCharacter := BeamTest.Fixtures.TodoFixture.endCharacter
  }
  let goalsPrevReqs ← repeated 3 fun _ => sendGoals goalsDoc { line := 1, character := 2, useAfter := false }
  let goalsAfterReqs ← repeated 3 fun _ => sendGoals goalsDoc { line := 1, character := 2, useAfter := true }
  let proofReqs ← repeated 3 fun _ => sendRunAt proofDoc { line := 1, character := 2, text := "exact trivial" }
  let cmdReqs ← repeated 3 fun _ => sendRunAt cmdDoc { line := 0, character := 2, text := "#check Nat" }

  syncWhitespacePrefixEdit editDoc

  -- Every answer below arrives while `heldReq` is pending: its document cannot finish until release.
  for req in readinessReqs do
    let readiness : Beam.LSP.Save.SaveReadinessResult ← awaitResponseAs req
    unless readiness.saveReady && readiness.saveReadyReason == "ok" &&
        readiness.blockingDiagnostics.isEmpty && readiness.blockingCommandMessages.isEmpty do
      throw <| IO.userError s!"saveReadiness: expected a clean ready file, got {(toJson readiness).compress}"
  for req in barrierReqs do
    let barrier : Beam.LSP.DiagnosticsBarrier.Result ← awaitResponseAs req
    unless barrier.version == 1 && !barrier.hasFatalSnapshot && barrier.saveReadiness.saveReady &&
        barrier.directImports == #["BeamTest.Fixtures.Deps.DepB"] do
      throw <| IO.userError s!"diagnosticsBarrier: unexpected result {(toJson barrier).compress}"
  for (dir, req) in saveReqs do
    requireSaved "saveArtifacts" dir req
  for req in todoReqs do
    checkTodo "todo" (← awaitResponseAs req)
  for req in goalsPrevReqs do
    requireSingleGoalTarget "goals prev" "True" (← awaitResponseAs req)
  for req in goalsAfterReqs do
    let goalsAfter : Beam.LSP.Lib.ProofState ← awaitResponseAs req
    unless goalsAfter.goals.isEmpty do
      throw <| IO.userError s!"goals after: expected a solved state, got {goalsAfter.goals.size} goals"
  for req in proofReqs do
    discard <| requireRunAtResponseSuccess "tactic runAt" req
  for req in cmdReqs do
    discard <| requireRunAtResponseSuccess "command runAt" req

  gate.release
  discard <| requireRunAtResponseSuccess "held runAt after release" heldReq
  for doc in [held, saveDoc, todoDoc, goalsDoc, proofDoc, cmdDoc, editDoc] do
    closeDoc doc

@[beam_case inprocess "lsp.concurrency" needs "lean-worker"]
def case : IO Unit := do
  let gate ← Gate.create
  BeamTest.Fixture.withFixtureCleanup (cleanup := gate.release) <| BeamTest.LSP.Scenario.run (run gate)

end BeamTest.LSP.Requests.ConcurrencyTest
