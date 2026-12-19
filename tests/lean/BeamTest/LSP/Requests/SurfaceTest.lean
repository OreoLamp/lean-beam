/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import Beam.LSP.Plugin
import BeamTest.Case
import BeamTest.LSP.Scenario

/-!
The plugin's whole request surface (N19). Every method the product registers
(`Beam.LSP.registrations`, the oracle) rejects a document version that is not current and an
out-of-range position, or its row here says why it takes no such input. A method registered without a row, or a
row for a method that is not registered, fails `lsp.surface.coverage`.
-/

open Lean BeamTest.LSP.Scenario

namespace BeamTest.LSP.Requests.SurfaceTest

/-- How one method meets one contract: a check that sends a request with the given input, which it
must reject, or the reason the method takes no such input. -/
abbrev Probe (input : Type) := Except String (input → DocHandle → ScenarioM Unit)

structure Row where
  method : String
  wrongVersion : Probe Nat
  outOfRange : Probe Lsp.Position

/-- The document every probe names. Its open creates version 1. -/
private def document : System.FilePath := "tests/scenario/docs/SimpleProof.lean"
private def wrongVersions : List Nat := [0, 7]
/-- Past the last line, and past the end of a line. -/
private def outOfRangePositions : List Lsp.Position := [⟨99, 0⟩, ⟨1, 200⟩]

private def rejects (code : String) (send : input → DocHandle → ScenarioM ReqHandle) : Probe input :=
  .ok fun input doc => do expectErrorContains (← send input doc) (Json.mkObj [("code", toJson code)])

private def handleScoped : Probe input :=
  .error "handle-scoped: the handle, not a document version or position, names its state (D5 F1)"

private def noPosition : Probe input := .error "takes no position"

/-- `saveArtifacts` reports a rejected save as a failed completion, which the broker reads as the
save's outcome, rather than as a request error. -/
private def wrongVersionSave : Probe Nat := .ok fun version doc => do
  let out ← scratchDir
  let req ← sendSaveArtifacts doc {
    expectedVersionOverride? := some version
    oleanFile := (out / "Stale.olean").toString
    ileanFile := (out / "Stale.ilean").toString
    cFile := (out / "Stale.c").toString
  }
  match ← (awaitResponseAs req : ScenarioM Beam.LSP.Save.SaveArtifactsCompletion) with
  | .failure .contentModified _ => pure ()
  | other => throw <| IO.userError s!"expected a contentModified completion, got {(toJson other).compress}"

def rows : Array Row := #[
  { method := Beam.LSP.RunAt.method
    wrongVersion := rejects "contentModified" fun version doc =>
      sendRunAt doc { version? := some version, line := 1, character := 2, text := "exact trivial" }
    outOfRange := rejects "invalidParams" fun position doc =>
      sendRunAt doc { line := position.line, character := position.character, text := "exact trivial" } },
  { method := Beam.LSP.Goals.afterMethod
    wrongVersion := rejects "contentModified" fun version doc =>
      sendGoals doc { version? := some version, line := 1, character := 2 }
    outOfRange := rejects "invalidParams" fun position doc =>
      sendGoals doc { line := position.line, character := position.character } },
  { method := Beam.LSP.Goals.prevMethod
    wrongVersion := rejects "contentModified" fun version doc =>
      sendGoals doc { version? := some version, line := 1, character := 2, useAfter := false }
    outOfRange := rejects "invalidParams" fun position doc =>
      sendGoals doc { line := position.line, character := position.character, useAfter := false } },
  { method := Beam.LSP.Todo.method
    wrongVersion := rejects "contentModified" fun version doc =>
      sendTodo doc { version? := some version, startLine := 0, startCharacter := 0, endLine := 1, endCharacter := 0 }
    outOfRange := rejects "invalidParams" fun position doc =>
      sendTodo doc { startLine := 0, startCharacter := 0, endLine := position.line, endCharacter := position.character } },
  { method := Beam.LSP.RunAt.runWithMethod, wrongVersion := handleScoped, outOfRange := handleScoped },
  { method := Beam.LSP.RunAt.releaseHandleMethod, wrongVersion := handleScoped, outOfRange := handleScoped },
  { method := Beam.LSP.Save.saveArtifactsMethod, wrongVersion := wrongVersionSave, outOfRange := noPosition },
  { method := Beam.LSP.Save.saveReadinessMethod
    wrongVersion := rejects "contentModified" fun version doc =>
      sendSaveReadiness doc { expectedVersionOverride? := some version }
    outOfRange := noPosition },
  { method := Beam.LSP.DiagnosticsBarrier.method
    wrongVersion := .error "a barrier for at least this version: an older one answers for the current version"
    outOfRange := noPosition },
  { method := Beam.LSP.ImportBasis.captureMethod
    wrongVersion := .error "unversioned: ordered by the broker's event sequence"
    outOfRange := noPosition },
  { method := Beam.LSP.ImportBasis.checkMethod
    wrongVersion := rejects "contentModified" fun version doc => sendImportBasisCheck doc (version? := some version)
    outOfRange := noPosition },
  { method := Beam.LSP.Search.method
    wrongVersion := rejects "contentModified" fun version doc =>
      sendSearch doc { version? := some version, query := "Nat.add_comm" }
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
    if let .ok check := row.wrongVersion then
      for version in wrongVersions do
        try check version doc
        catch error => throw <| IO.userError s!"{row.method}, version {version}: {error}"
    if let .ok check := row.outOfRange then
      for position in outOfRangePositions do
        try check position doc
        catch error => throw <| IO.userError s!"{row.method}, position {repr position}: {error}"
  closeDoc doc

end BeamTest.LSP.Requests.SurfaceTest
