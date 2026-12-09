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

private def checkFirstSyncResult : Except String Unit := do
  let warning := diagnostic 0 0 1 (some .warning) "warning only"
  let readiness : SyncSaveReadiness := {
    saveReady := true
    saveReadyReason := "ok"
  }
  let result := mkSyncFileResult "Demo.lean" 1 #[warning] readiness

  require "first sync path and version" (result.path == "Demo.lean" && result.version == 1)
  require "first sync records warning count"
    (result.diagnostics.counts.warning == 1 && result.diagnostics.counts.total == 1)
  require "first sync readiness is current verdict"
    (result.readiness.saveReady && result.readiness.reason == "ok")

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

private def checkSaveBlockingEvidenceProjection : Except String Unit := do
  let blockingDiagnostic := diagnostic 0 0 1 (some .error) "save-blocking diagnostic"
  let readiness : SyncSaveReadiness := {
    saveReady := false
    saveReadyReason := "documentErrors"
    blockingDiagnostics := #[blockingEvidence blockingDiagnostic]
    blockingCommandMessages := #[commandEvidence "save-blocking command message"]
  }
  let result := mkSyncFileResult "Demo.lean" 7 #[blockingDiagnostic] readiness

  require "save-blocking evidence appears in readiness result"
    (result.readiness.blockingDiagnostics.size == 1 &&
      result.readiness.blockingDiagnostics[0]?.map (·.saveBlocking) == some true &&
      result.readiness.blockingMessages.size == 1 &&
      result.readiness.blockingMessages[0]?.map (·.saveBlocking) == some true)

def firstSyncProjection : Except String Unit := checkFirstSyncResult

def readinessEvidence : Except String Unit := checkCurrentCountsAndReadinessEvidence

def effectiveSeverityCounts : Except String Unit := checkEffectiveSeverityCounts

def diagnosticReadinessPrecedence : Except String Unit := checkDiagnosticErrorsDoNotOverrideReadiness

def saveBlockingProjection : Except String Unit := checkSaveBlockingEvidenceProjection

def pureCases : Array (Case (Unit → Except String Unit)) := #[
  ⟨"broker.sync-result.first-sync-projection", fun () => firstSyncProjection⟩,
  ⟨"broker.sync-result.readiness-evidence", fun () => readinessEvidence⟩,
  ⟨"broker.sync-result.effective-severity-counts", fun () => effectiveSeverityCounts⟩,
  ⟨"broker.sync-result.diagnostic-readiness-precedence", fun () => diagnosticReadinessPrecedence⟩,
  ⟨"broker.sync-result.save-blocking-projection", fun () => saveBlockingProjection⟩
]

end BeamTest.Broker.SyncResultTest
