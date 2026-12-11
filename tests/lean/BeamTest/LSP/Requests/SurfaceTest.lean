/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import Beam.LSP.Plugin
import BeamTest.Case
import BeamTest.Fixture
import BeamTest.LSP.Scenario

/-!
The plugin's whole request surface (N19). Every method the product registers
(`Beam.LSP.registrations`, the oracle) rejects a stale document version and an out-of-range
position, or its row here says why it takes no such input. A method registered without a row, or a
row for a method that is not registered, fails `lsp.surface.coverage`.
-/

open Lean BeamTest.LSP.Scenario

namespace BeamTest.LSP.Requests.SurfaceTest

/-- How one method meets one contract: a check that sends a request it must reject, or the reason
the method takes no such input. -/
abbrev Probe := Except String (DocHandle → ScenarioM Unit)

structure Row where
  method : String
  staleVersion : Probe
  outOfRange : Probe

/-- Every probe opens the same document; version 0 precedes the version its open created. -/
private def document : System.FilePath := "tests/scenario/docs/SimpleProof.lean"
private def stale : Nat := 0
private def beyond : Lsp.Position := ⟨99, 0⟩

private def rejects (code : String) (send : DocHandle → ScenarioM ReqHandle) : Probe :=
  .ok fun doc => do expectErrorContains (← send doc) (Json.mkObj [("code", toJson code)])

private def handleScoped : Probe :=
  .error "handle-scoped: the handle, not a document version or position, names its state (D5 F1)"

private def noPosition : Probe := .error "takes no position"

/-- `saveArtifacts` reports a rejected save as a failed completion, which the broker reads as the
save's outcome, rather than as a request error. -/
private def staleSave : Probe := .ok fun doc => do
  let out ← BeamTest.Fixture.createScratchDir
  let req ← sendSaveArtifacts doc {
    expectedVersionOverride? := some stale
    oleanFile := (out / "Stale.olean").toString
    ileanFile := (out / "Stale.ilean").toString
    cFile := (out / "Stale.c").toString
  }
  match ← (awaitResponseAs req : ScenarioM Beam.LSP.Save.SaveArtifactsCompletion) with
  | .failure .contentModified _ => pure ()
  | other => throw <| IO.userError s!"expected a contentModified completion, got {(toJson other).compress}"

def rows : Array Row := #[
  { method := Beam.LSP.RunAt.method
    staleVersion := rejects "contentModified" fun doc =>
      sendRunAt doc { version? := some stale, line := 1, character := 2, text := "exact trivial" }
    outOfRange := rejects "invalidParams" fun doc =>
      sendRunAt doc { line := beyond.line, character := beyond.character, text := "exact trivial" } },
  { method := Beam.LSP.Goals.afterMethod
    staleVersion := rejects "contentModified" fun doc =>
      sendGoals doc { version? := some stale, line := 1, character := 2 }
    outOfRange := rejects "invalidParams" fun doc =>
      sendGoals doc { line := beyond.line, character := beyond.character } },
  { method := Beam.LSP.Goals.prevMethod
    staleVersion := rejects "contentModified" fun doc =>
      sendGoals doc { version? := some stale, line := 1, character := 2, useAfter := false }
    outOfRange := rejects "invalidParams" fun doc =>
      sendGoals doc { line := beyond.line, character := beyond.character, useAfter := false } },
  { method := Beam.LSP.Todo.method
    staleVersion := rejects "contentModified" fun doc =>
      sendTodo doc { version? := some stale, startLine := 0, startCharacter := 0, endLine := 1, endCharacter := 0 }
    outOfRange := rejects "invalidParams" fun doc =>
      sendTodo doc { startLine := 0, startCharacter := 0, endLine := beyond.line, endCharacter := 0 } },
  { method := Beam.LSP.RunAt.runWithMethod, staleVersion := handleScoped, outOfRange := handleScoped },
  { method := Beam.LSP.RunAt.releaseHandleMethod, staleVersion := handleScoped, outOfRange := handleScoped },
  { method := Beam.LSP.Save.saveArtifactsMethod, staleVersion := staleSave, outOfRange := noPosition },
  { method := Beam.LSP.Save.saveReadinessMethod
    staleVersion := rejects "contentModified" fun doc =>
      sendSaveReadiness doc { expectedVersionOverride? := some stale }
    outOfRange := noPosition },
  { method := Beam.LSP.DiagnosticsBarrier.method
    staleVersion := .error "a barrier for at least this version: an older one answers for the current version"
    outOfRange := noPosition },
  { method := Beam.LSP.ImportBasis.captureMethod
    staleVersion := .error "unversioned: ordered by the broker's event sequence"
    outOfRange := noPosition },
  { method := Beam.LSP.ImportBasis.checkMethod
    staleVersion := rejects "contentModified" fun doc => sendImportBasisCheck doc (version? := some stale)
    outOfRange := noPosition },
  { method := Beam.LSP.Search.method
    staleVersion := rejects "contentModified" fun doc =>
      sendSearch doc { version? := some stale, query := "Nat.add_comm" }
    outOfRange := noPosition }
]

/-- The table covers exactly the registered methods. -/
@[beam_case pure "lsp.surface.coverage"]
def coverage : Except String Unit := do
  let registered := Beam.LSP.registrations.map (·.method)
  let covered := rows.map (·.method)
  let missing := registered.filter (!covered.contains ·)
  let unknown := covered.filter (!registered.contains ·)
  unless missing.isEmpty && unknown.isEmpty do
    throw s!"surface rows: missing {missing}, not registered {unknown}"
  unless covered.size == registered.size do
    throw s!"surface rows: {covered.size} rows for {registered.size} registered methods"

/-- Each row's probes, against one live worker. -/
@[beam_case inprocess "lsp.surface.methods" needs "lean-worker"]
def methods : IO Unit := BeamTest.LSP.Scenario.run do
  let doc ← openDoc document
  syncDoc doc
  for row in rows do
    for (contract, probe) in [("stale version", row.staleVersion), ("out-of-range position", row.outOfRange)] do
      if let .ok check := probe then
        try check doc
        catch error => throw <| IO.userError s!"{row.method}, {contract}: {error}"
  closeDoc doc

end BeamTest.LSP.Requests.SurfaceTest
