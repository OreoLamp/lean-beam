/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import BeamTest.Case
import Beam.Broker.SyncResult
import BeamTest.Assert
import Lean

open Lean
open Lean.Lsp
open Beam.Broker
open BeamTest.Assert.Pure

namespace BeamTest.Broker.SyncResultTest

private def lspPos (line character : Nat) : Lsp.Position :=
  { line, character }

private def lspRange (line startCharacter endCharacter : Nat) : Lsp.Range :=
  { start := lspPos line startCharacter, «end» := lspPos line endCharacter }

private def diagnostic
    (line startCharacter endCharacter : Nat)
    (severity? : Option DiagnosticSeverity)
    (message : String) : Diagnostic :=
  let range := lspRange line startCharacter endCharacter
  {
    range
    fullRange? := some range
    severity?
    message
  }

private def blockingEvidence (diagnostic : Diagnostic) : SyncBlockingDiagnostic := {
  range := diagnostic.fullRange
  severity? := diagnostic.severity?
  message := diagnostic.message
  saveBlocking := true
  completionBlocking := false
}

private def commandEvidence (message : String) : SyncBlockingCommandMessage := {
  message
  saveBlocking := true
  completionBlocking := false
}

@[beam_case pure "broker.sync-result.readiness-evidence"]
private def checkCurrentCountsAndReadinessEvidence : Except String Unit := do
  let duplicate := diagnostic 0 0 1 (some .warning) "duplicated warning"
  let added := diagnostic 1 0 1 (some .error) "new error"
  let readiness : SyncSaveReadiness := {
    saveReady := false
    saveReadyReason := "documentErrors"
    blockingDiagnostics := #[blockingEvidence added]
    blockingCommandMessages := #[commandEvidence "new error"]
  }
  let result := mkSyncFileResult "Demo.lean" 3 #[duplicate, duplicate, added] readiness

  require "the result names its path and version" (result.path == "Demo.lean" && result.version == 3)
  require "duplicate diagnostic current counts"
    (result.diagnostics.counts.warning == 2 &&
      result.diagnostics.counts.error == 1 &&
      result.diagnostics.counts.total == 3)
  require "readiness current verdict reflects blocking evidence"
    (result.readiness.blockingErrorCount == 1 &&
      result.readiness.blockingDiagnostics.size == 1 &&
      result.readiness.blockingMessages.size == 1 &&
      !result.readiness.saveReady)

/-- Lean can publish the incomplete-barrier message below error severity. Both inputs share the
raw severity, so counting raw severity, or upgrading every diagnostic, changes the counts. -/
@[beam_case pure "broker.sync-result.effective-severity-counts"]
private def checkEffectiveSeverityCounts : Except String Unit := do
  let barrier := diagnostic 0 0 1 (some .information) "Failed to build module dependencies."
  let control := diagnostic 1 0 1 (some .information) "ordinary information"
  let readiness : SyncSaveReadiness := {
    saveReady := false
    saveReadyReason := "documentErrors"
    blockingDiagnostics := #[blockingEvidence barrier]
  }
  let counts := (mkSyncFileResult "Demo.lean" 5 #[barrier, control] readiness).diagnostics.counts

  require s!"effective severity counts the barrier as an error and keeps the control's bucket, got {repr counts}"
    (counts == { error := 1, information := 1 } && counts.total == 2)

@[beam_case pure "broker.sync-result.diagnostic-readiness-precedence"]
private def checkDiagnosticErrorsDoNotOverrideReadiness : Except String Unit := do
  let interactiveDiagnostic := diagnostic 0 0 1 (some .error) "interactive-only diagnostic"
  let readiness : SyncSaveReadiness := {
    saveReady := true
    saveReadyReason := "ok"
  }
  let result := mkSyncFileResult "Demo.lean" 6 #[interactiveDiagnostic] readiness

  require "diagnostic severity counts report current Lean diagnostics"
    (result.diagnostics.counts.error == 1 &&
      result.diagnostics.counts.total == 1)
  require "diagnostics do not override Lean save-readiness"
    (result.readiness.blockingErrorCount == 0 &&
      result.readiness.saveReady &&
      result.readiness.reason == "ok")
  require "result does not synthesize save-blocking evidence while Lean is ready"
    (result.readiness.blockingDiagnostics.isEmpty &&
      result.readiness.blockingMessages.isEmpty)

end BeamTest.Broker.SyncResultTest
