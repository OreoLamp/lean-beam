/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import BeamTest.Case
import BeamTest.Fixture
import BeamTest.LSP.Gate
import BeamTest.LSP.Scenario

/-!
`runAt` requests that are pending while their document elaborates, and what cancellation, edits and
closes do to them. A held document (`Gate`) keeps a request pending for exactly as long as the case
says, instead of a `sleep` that a slow host could outrun.
-/

open Lean
open BeamTest.LSP.Scenario

namespace BeamTest.LSP.Scenario.PendingTest

private def doc (name : String) : System.FilePath :=
  "tests/scenario/docs" / s!"{name}.lean"

private def code (name : String) : Json := Json.mkObj [("code", toJson name)]

private def checkNat : Json := json% {success: true, messages: [{text: "Nat : Type", severity: "information"}]}

private def solved : Json := json% {success: true, proofState: {goals: []}}

/-- Run `act` with fresh gates, releasing them on every path so no worker stays held. -/
private def withGates (count : Nat) (act : Array Gate → ScenarioM Unit) : IO Unit := do
  let gates ← (List.range count).toArray.mapM fun _ => Gate.create
  BeamTest.Fixture.withFixtureCleanup (cleanup := gates.forM Gate.release) <|
    BeamTest.LSP.Scenario.run (act gates)

/-- `runAt` on the held proof: pending until the gate releases. -/
private def sendHeld (held : DocHandle) : ScenarioM ReqHandle :=
  sendRunAt held { line := Gate.heldLine, character := Gate.heldCharacter, text := "exact trivial" }

private def sendCheckNat (cmd : DocHandle) : ScenarioM ReqHandle :=
  sendRunAt cmd { line := 0, character := 2, text := "#check Nat" }

/-- Cancelling a pending request answers `requestCancelled`, not its result; a request on another
document is unaffected. Cancellation is cooperative: the held request answers once its elaboration
moves on, so the case releases the gate once the worker has handled the cancel. -/
@[beam_case inprocess "lsp.pending.cancel" needs "lean-worker"]
def cancelPending : IO Unit := withGates 1 fun gates => do
  let gate := gates[0]!
  let held ← openDoc (← gate.document)
  let fast ← openDoc (doc "CommandB")
  let slowReq ← sendHeld held
  let fastReq ← sendCheckNat fast
  gate.awaitStarted
  cancelReq slowReq
  awaitHandled held
  expectResponseContains fastReq checkNat
  gate.release
  expectErrorContains slowReq (code "requestCancelled")
  closeDoc held
  closeDoc fast

/-- Closing a document makes its pending request stale (`contentModified`). -/
@[beam_case inprocess "lsp.pending.close" needs "lean-worker"]
def closePending : IO Unit := withGates 1 fun gates => do
  let gate := gates[0]!
  let held ← openDoc (← gate.document)
  let fast ← openDoc (doc "CommandB")
  let slowReq ← sendHeld held
  let fastReq ← sendCheckNat fast
  gate.awaitStarted
  closeDoc held
  expectResponseContains fastReq checkNat
  expectErrorContains slowReq (code "contentModified")
  closeDoc fast

/-- Editing one document leaves a pending request on another to complete normally. -/
@[beam_case inprocess "lsp.pending.edit-other-document" needs "lean-worker"]
def editOtherDocWhilePending : IO Unit := withGates 1 fun gates => do
  let gate := gates[0]!
  let held ← openDoc (← gate.document)
  let fast ← openDoc (doc "CommandB")
  let slowReq ← sendHeld held
  gate.awaitStarted
  changeDoc fast { line := 0, character := 22, insert := " " }
  syncDoc fast
  let fastReq ← sendCheckNat fast
  expectResponseContains fastReq checkNat
  gate.release
  expectResponseContains slowReq solved
  closeDoc held
  closeDoc fast

/-- Editing a document while its `runAt` is pending stales the request: once the held elaboration
moves on, the request answers `contentModified`, not a result for the old text. -/
@[beam_case inprocess "lsp.pending.change" needs "lean-worker"]
def changePending : IO Unit := withGates 1 fun gates => do
  let gate := gates[0]!
  let held ← openDoc (← gate.document)
  let req ← sendHeld held
  gate.awaitStarted
  changeDoc held { line := Gate.bodyLine, character := 0, insert := " " }
  -- The edited version holds again, so the worker has taken the edit before the release.
  gate.awaitStarted (count := 2) (timeoutMs := 20000)
  gate.release
  expectErrorContains req (code "contentModified")
  closeDoc held

/-- The `Gate.pollDocument` loops a case can start with `runAt`: at a command, in a tactic block, and
in the proof of a new declaration, which Lean elaborates in its own task. -/
private def pollLoops : List (Nat × String) :=
  [(Gate.pollCommandLine, "poll_cmd"), (Gate.pollTacticLine, "poll_tac"),
    (Gate.pollCommandLine, "example : True := by poll_tac")]

/-- Cancellation reaches command and tactic execution that polls for it inside `runAt`, profiled or
not: each loop has started (its receipt) before the case cancels, and only cancellation ends it. The
next probe at the same place is unaffected. -/
@[beam_case inprocess "lsp.pending.cancel-inner-polling" needs "lean-worker"]
def cancelInnerPolling : IO Unit := withGates 1 fun gates => do
  let gate := gates[0]!
  let poll ← openDoc (← gate.pollDocument)
  syncDoc poll
  let mut started := 0
  for profile in [false, true] do
    for (line, text) in pollLoops do
      let req ← sendRunAt poll { line, character := 2, text, profile }
      started := started + 1
      gate.awaitStarted (count := started)
      cancelReq req
      expectErrorContains req (code "requestCancelled")
      let next := if line == Gate.pollTacticLine then "trivial" else "example : True := by trivial"
      expectResponseContains (← sendRunAt poll { line, character := 2, text := next, profile })
        (json% {success: true})
  closeDoc poll

/-- An edit ends a running probe and makes it stale, profiled or not. The loop has started before the
edit, and nothing else ends it. -/
@[beam_case inprocess "lsp.pending.change-inner-polling" needs "lean-worker"]
def changeInnerPolling : IO Unit := withGates 1 fun gates => do
  let gate := gates[0]!
  let poll ← openDoc (← gate.pollDocument)
  syncDoc poll
  let mut started := 0
  for profile in [false, true] do
    let req ← sendRunAt poll { line := Gate.pollTacticLine, character := 2, text := "poll_tac", profile }
    started := started + 1
    gate.awaitStarted (count := started)
    changeDoc poll { line := Gate.pollCommandLine, character := 0, insert := " " }
    expectErrorContains req (code "contentModified")
  closeDoc poll

/-- Many in-flight requests across documents settle independently: completed, stale after an edit
or a close, or cancelled. Each stale or cancelled request is held (`Gate`), so none can finish
before the edit, close or cancel that decides it. -/
@[beam_case inprocess "lsp.pending.mixed-concurrency" needs "lean-worker"]
def mixedConcurrency : IO Unit := withGates 3 fun gates => do
  let (cancelGate, closeGate, editGate) := (gates[0]!, gates[1]!, gates[2]!)
  let proof ← openDoc (doc "SimpleProofB")
  let cancelled ← openDoc (← cancelGate.document)
  let closed ← openDoc (← closeGate.document)
  let edited ← openDoc (← editGate.document)
  let cmdA ← openDoc (doc "CommandA")
  let cmdB ← openDoc (doc "CommandB")
  let rE1 ← sendHeld edited
  let rE2 ← sendHeld edited
  let rP ← sendRunAt proof { line := 1, character := 2, text := "exact trivial" }
  let rCancel ← sendHeld cancelled
  let rClose ← sendHeld closed
  let rC1 ← sendCheckNat cmdA
  let rC2 ← sendCheckNat cmdB
  for gate in gates do gate.awaitStarted
  changeDoc edited { line := Gate.bodyLine, character := 0, insert := " " }
  editGate.awaitStarted (count := 2) (timeoutMs := 20000)
  cancelReq rCancel
  awaitHandled cancelled
  closeDoc closed
  expectResponseContains rC1 checkNat
  expectResponseContains rC2 checkNat
  expectResponseContains rP solved
  editGate.release
  expectErrorContains rE1 (code "contentModified")
  expectErrorContains rE2 (code "contentModified")
  cancelGate.release
  expectErrorContains rCancel (code "requestCancelled")
  expectErrorContains rClose (code "contentModified")
  for d in [proof, cancelled, edited, cmdA, cmdB] do closeDoc d

/-- Blank, whitespace-only and comment lines inside a document still recover a command basis. -/
@[beam_case inprocess "lsp.positions.in-document-boundaries" needs "lean-worker"]
def inDocumentPositions : IO Unit := BeamTest.LSP.Scenario.run do
  let docs ← [("CommandBlankLineDoc", 0), ("CommandWhitespaceLineDoc", 2), ("CommandCommentLineDoc", 0)].mapM
    fun (name, character) => do pure (← openDoc (doc name), character)
  let reqs ← docs.mapM fun (d, character) => sendRunAt d { line := 1, character, text := "#check Nat" }
  for req in reqs do expectResponseContains req checkNat
  for (d, _) in docs do closeDoc d

/-- Two documents answer concurrently, with a sync barrier on one between them. -/
@[beam_case inprocess "lsp.pending.two-documents-sync" needs "lean-worker"]
def twoDocsSync : IO Unit := BeamTest.LSP.Scenario.run do
  let a ← openDoc (doc "CommandA")
  let b ← openDoc (doc "CommandB")
  let ra ← sendCheckNat a
  let rb ← sendCheckNat b
  syncDoc a
  expectResponseContains rb checkNat
  expectResponseContains ra checkNat
  closeDoc a
  closeDoc b

end BeamTest.LSP.Scenario.PendingTest
