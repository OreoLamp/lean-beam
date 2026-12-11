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
moves on, so the case releases the gate after cancelling. -/
@[beam_case inprocess "lsp.pending.cancel" needs "lean-worker"]
def cancelPending : IO Unit := withGates 1 fun gates => do
  let gate := gates[0]!
  let held ← openDoc (← gate.document)
  let fast ← openDoc (doc "CommandB")
  let slowReq ← sendHeld held
  let fastReq ← sendCheckNat fast
  gate.awaitStarted
  cancelReq slowReq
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

/-- Cancellation reaches command and tactic execution that polls for it inside `runAt`. -/
@[beam_case inprocess "lsp.pending.cancel-inner-polling" needs "lean-worker"]
def cancelInnerPolling : IO Unit := BeamTest.LSP.Scenario.run do
  let slow ← openDoc (doc "SlowPoll")
  syncDoc slow
  for (line, text) in [(25, "poll_sleep_cmd"), (28, "poll_sleep_tac")] do
    let req ← sendRunAt slow { line, character := 2, text }
    cancelReq req
    expectErrorContains req (code "requestCancelled")
  closeDoc slow

/-- Many in-flight requests across documents settle independently: completed, stale after an edit
or a close, or cancelled. -/
@[beam_case inprocess "lsp.pending.mixed-concurrency" needs "lean-worker"]
def mixedConcurrency : IO Unit := withGates 2 fun gates => do
  let proofA ← openDoc (doc "SimpleProof")
  let proofB ← openDoc (doc "SimpleProofB")
  let heldA ← openDoc (← gates[0]!.document)
  let heldB ← openDoc (← gates[1]!.document)
  let cmdA ← openDoc (doc "CommandA")
  let cmdB ← openDoc (doc "CommandB")
  let proof := fun d => sendRunAt d { line := 1, character := 2, text := "exact trivial" }
  let rA1 ← proof proofA
  let rA2 ← proof proofA
  let rB1 ← proof proofB
  let rS1 ← sendHeld heldA
  let rS2 ← sendHeld heldB
  let rC1 ← sendCheckNat cmdA
  let rC2 ← sendCheckNat cmdB
  changeDoc proofA { line := 0, character := 0, insert := " " }
  syncDoc proofA
  for gate in gates do gate.awaitStarted
  cancelReq rS1
  closeDoc heldB
  expectResponseContains rC1 checkNat
  expectResponseContains rC2 checkNat
  expectErrorContains rA1 (code "contentModified")
  expectErrorContains rA2 (code "contentModified")
  expectResponseContains rB1 solved
  gates[0]!.release
  expectErrorContains rS1 (code "requestCancelled")
  expectErrorContains rS2 (code "contentModified")
  for d in [proofA, proofB, heldA, cmdA, cmdB] do closeDoc d

/-- Blank, whitespace-only and comment lines inside a document still recover a command basis. -/
@[beam_case inprocess "lsp.positions.in-document-boundaries" needs "lean-worker"]
def inDocumentPositions : IO Unit := BeamTest.LSP.Scenario.run do
  let docs ← [("CommandBlankLineDoc", 0), ("CommandWhitespaceLineDoc", 2), ("CommandCommentLineDoc", 0)].mapM
    fun (name, character) => do pure (← openDoc (doc name), character)
  let reqs ← docs.mapM fun (d, character) => sendRunAt d { line := 1, character, text := "#check Nat" }
  for req in reqs do expectResponseContains req checkNat
  for (d, _) in docs do closeDoc d

/-- A line past the end of the document, or a character past the end of a line, is `invalidParams`. -/
@[beam_case inprocess "lsp.positions.out-of-range" needs "lean-worker"]
def outOfRange : IO Unit := BeamTest.LSP.Scenario.run do
  let a ← openDoc (doc "CommandA")
  for (line, character) in [(99, 0), (0, 200)] do
    let req ← sendRunAt a { line, character, text := "#check Nat" }
    expectErrorContains req (code "invalidParams")
  closeDoc a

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
