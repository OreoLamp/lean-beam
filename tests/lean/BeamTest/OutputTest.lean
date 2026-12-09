/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import BeamTest.Case
import Beam.Broker.Errors
import Beam.Broker.Readiness
import Beam.Broker.StaleDirectDeps
import Beam.Output
import BeamTest.Assert

/-! Literal oracles for the shared broker-to-public output boundary. -/

open Lean Lean.Json
open BeamTest.Assert.Pure

namespace BeamTest.OutputTest

private def expectToolOk (label : String) (result : Except Beam.Output.OutputError Json) : Except String Json := do
  match result with
  | .ok value => pure value
  | .error err => throw <| s!"{label}: {err.code}: {err.message}"

private def expectToolError (label expectedCode : String) (result : Except Beam.Output.OutputError Json) :
    Except String Beam.Output.OutputError := do
  match result with
  | .ok json =>
      throw <| s!"{label}: expected error {expectedCode}, got {json.compress}"
  | .error err =>
      if err.code != expectedCode then
        throw <| s!"{label}: expected error {expectedCode}, got {err.code}: {err.message}"
      pure err

def checkRunAtNormalization : Except String Unit := do
  let cases : Array (String × Json × Json) := #[
    ("semantic failure", json% {success: false, messages: [], traces: []},
      json% {success: false}),
    ("open goal", json% {success: true, messages: [], traces: [], proofState: {
        goals: [{userName: "main", hyps: [{names: ["h"], type: "Nat"}], target: "True", goalPrefix: "⊢ "}]
      }}, json% {success: true, proof_state: {goals: ["case main\nh : Nat\n⊢ True"]}}),
    ("continuation", json% {success: true, messages: [], traces: [], handle: {
        workspaceId: "local:/repo", epoch: 3, session: "session", raw: {value: "raw-handle"}
      }}, json% {success: true, next_handle: {
        workspaceId: "local:/repo", epoch: 3, session: "session", raw: {value: "raw-handle"}
      }})
  ]
  for (label, raw, expected) in cases do
    let actual ← expectToolOk label <| Beam.Output.projectResponse (.broker .runAt) (.success raw)
    requireJsonEq label actual expected
  discard <| expectToolError "runAt lacks required success" "invalidResult" <|
    Beam.Output.projectResponse (.broker .runAt) (.success (json% {}))

private def expectedSync : Json := json% {
  path: "Demo.lean", version: 7,
  diagnostics: {counts: {error: 1, warning: 1, total: 2}, items: [{
    path: "Demo.lean", severity: "warning", message: "unused variable",
    range: {start: {line: 2, character: 2}, "end": {line: 2, character: 5}}
  }]},
  readiness: {save_ready: false, reason: "documentErrors", blocking_error_count: 1,
    blocking_messages: [{message: "declaration has errors", save_blocking: true}]}
}

def checkProgress : Except String Unit := do
  let cases : Array (String × Option Beam.Broker.SyncFileProgress × Json) := #[
    ("absent", none, json% {value: [7]}),
    ("incomplete", some {updates := 4, done := false, rangeStartLine? := some 1, rangeEndLine? := some 20},
      json% {value: [7], document_progress: {
        updates: 4, done: false, range_start_line: 1, range_end_line: 20
      }}),
    ("completed", some {updates := 4, done := true, rangeStartLine? := some 1, rangeEndLine? := some 20},
      json% {value: [7]})
  ]
  for (label, progress?, expected) in cases do
    let response := Beam.Broker.Response.successResult (json% [7]) progress?
    let actual ← expectToolOk label <| Beam.Output.projectResponse .opaque response
    requireJsonEq label actual expected

def checkProjectionFailureEvidence : Except String Unit := do
  let partialReceipt := json% {module: "Main", sourceHash: "saved"}
  let cases : Array (String × Beam.Output.Operation × Json) := #[
    ("save", .broker .saveOlean, partialReceipt),
    ("close-save", .closeSave, json% {closed: true, saved: $(partialReceipt)})
  ]
  for (label, operation, receipt) in cases do
    let response := (Beam.Broker.Response.success receipt).withFileProgress {updates := 2, done := true}
    let error ← expectToolError label "invalidResult" <| Beam.Output.projectResponse operation response
    let data ← requireObjVal label "data" error.json
    requireJsonEq label data <| json% {observed_response: $(toJson response)}
    let progress ← requireObjVal label "document_progress" error.json
    requireJsonEq label progress <| json% {updates: 2, done: true}
  let response := Beam.Broker.Response.success (json% {version: 2}) (documentVersion? := some 3)
  let error ← expectToolError "version disagreement" "invalidResult" <|
    Beam.Output.projectResponse .opaque response
  requireJsonEq "version disagreement retains the original response" error.json <| json% {
    code: "invalidResult",
    message: "response document version 3 disagrees with result version 2",
    data: {observed_response: $(toJson response)}
  }

private def sampleSyncResult : Beam.Broker.SyncFileResult := {
  path := "Demo.lean"
  version := 7
  diagnostics := {
    counts := { error := 1, warning := 1 }
    items? := some #[{
      path := "Demo.lean"
      uri := "file:///repo/Demo.lean"
      version? := some 7
      severity? := some .warning
      range := { start := { line := 1, character := 2 }, «end» := { line := 1, character := 5 } }
      message := "unused variable"
    }]
  }
  readiness := {
    saveReady := false
    reason := "documentErrors"
    blockingErrorCount := 1
    blockingMessages := #[{
      message := "declaration has errors"
      saveBlocking := true
    }]
  }
}

def checkExplicitResultScope : Except String Unit := do
  let globalRequest := Beam.Broker.Request.stats
  let localRequest := { globalRequest with workspaceId? := some "local:/repo" }
  require "global stats scope comes from request"
    (Beam.Output.Operation.ofRequest globalRequest == .globalStats)
  require "workspace stats scope comes from request"
    (Beam.Output.Operation.ofRequest localRequest == .workspaceStats)
  let rawMetrics := json% {sessionStarts: 1, sessionRestarts: 0, requestCount: 2, successCount: 2,
    errorCount: 0, cancelledCount: 0, workerExitedCount: 0, invalidParamsCount: 0, ops: {}}
  let publicMetrics := json% {session_starts: 1, session_restarts: 0, request_count: 2, success_count: 2,
    error_count: 0, cancelled_count: 0, worker_exited_count: 0, invalid_params_count: 0, ops: {}}
  let workspaceStatsEntry := json% {id: "local:/repo", root: "/repo", session: {active: false}, metrics: $(rawMetrics)}
  let globalStats := json% {
    uptimeMs: 1, workspaces: {"local:/repo": $(workspaceStatsEntry)},
    daemonIdentity: {daemonId: "test", configHash: "config"}
  }
  let localStats := workspaceStatsEntry.setObjVal! "uptimeMs" (toJson (8 : Nat))
  let projected ← expectToolOk "global stats projection" <|
    Beam.Output.projectResponse (Beam.Output.Operation.ofRequest globalRequest) (.success globalStats)
  requireJsonEq "global stats keep the workspace keyed by its id" projected <| json% {
    uptime_ms: 1, daemon_identity: {daemon_id: "test", config_hash: "config"},
    workspaces: {"local:/repo": {id: "local:/repo", root: "/repo", session: {active: false}, metrics: $(publicMetrics)}}
  }
  let workspace ← expectToolOk "workspace stats projection" <|
    Beam.Output.projectResponse (Beam.Output.Operation.ofRequest localRequest) (.success localStats)
  requireJsonEq "workspace stats keep their own uptime without a workspace map" workspace <| json% {
    id: "local:/repo", root: "/repo", uptime_ms: 8, session: {active: false}, metrics: $(publicMetrics)
  }
  discard <| expectToolError "global payload cannot masquerade as workspace stats" "invalidResult" <|
    Beam.Output.projectResult .workspaceStats globalStats
  discard <| expectToolError "workspace payload cannot masquerade as global stats" "invalidResult" <|
    Beam.Output.projectResult .globalStats localStats
  discard <| expectToolError "scoped stats require producer uptime" "invalidResult" <|
    Beam.Output.projectResult .workspaceStats workspaceStatsEntry
  let unexpectedNestedScopeFields := Json.mkObj [
    ("uptimeMs", toJson (1 : Nat)), ("workspaces", Json.mkObj [
      ("local:/repo", workspaceStatsEntry.setObjVal! "uptimeMs" (toJson (1 : Nat)))
    ])
  ]
  discard <| expectToolError "global workspace entries reject scoped-only uptime" "invalidResult" <|
    Beam.Output.projectResult .globalStats unexpectedNestedScopeFields
  let activeStats := localStats.setObjVal! "session" <| Json.mkObj [
    ("active", toJson true), ("epoch", toJson (3 : Nat)), ("openDocCount", toJson (2 : Nat))
  ]
  let activeProjected ← expectToolOk "active workspace stats projection" <|
    Beam.Output.projectResult .workspaceStats activeStats
  let activeSession ← requireObjVal "active workspace stats" "session" activeProjected
  requireJsonEq "active session stats preserve epoch and open documents" activeSession <|
    json% {active: true, epoch: 3, open_doc_count: 2}
  discard <| expectToolError "active session stats require epoch" "invalidResult" <|
    Beam.Output.projectResult .workspaceStats <| localStats.setObjVal! "session" <| Json.mkObj [
      ("active", toJson true), ("openDocCount", toJson (2 : Nat))
    ]
  discard <| expectToolError "active session stats require open document count" "invalidResult" <|
    Beam.Output.projectResult .workspaceStats <| localStats.setObjVal! "session" <| Json.mkObj [
      ("active", toJson true), ("epoch", toJson (3 : Nat))
    ]
  discard <| expectToolError "inactive session stats omit epoch and document count" "invalidResult" <|
    Beam.Output.projectResult .workspaceStats <| localStats.setObjVal! "session" <| Json.mkObj [
      ("active", toJson false), ("epoch", toJson (3 : Nat))
    ]
  let localDocs := Json.mkObj [
    ("root", toJson "/repo"),
    ("session", Json.mkObj [("active", toJson false), ("files", Json.arr #[])])
  ]
  let globalDocs := Json.mkObj [("workspaces", Json.mkObj [("local:/repo", localDocs)])]
  let allDocs ← expectToolOk "global open-doc projection" <|
    Beam.Output.projectResult .globalOpenDocs globalDocs
  requireJsonEq "global open docs retain the workspace map" allDocs globalDocs
  let scopedDocs ← expectToolOk "workspace open-doc projection" <|
    Beam.Output.projectResult .workspaceOpenDocs localDocs
  requireJsonEq "scoped open docs present the workspace directly" scopedDocs localDocs
  discard <| expectToolError "open-doc scope cannot be inferred from payload" "invalidResult" <|
    Beam.Output.projectResult .workspaceOpenDocs globalDocs

private def sampleSaveResult : Beam.Broker.SaveOleanResult := {
  module := "Demo"
  sourceHash := "source-hash"
  olean := "/tmp/Demo.olean"
  ilean := "/tmp/Demo.ilean"
  c := "/tmp/Demo.c"
  trace := "/tmp/Demo.trace"
  sync := sampleSyncResult
}

private def sampleSaveImportsChangedData : Json :=
  (Beam.Broker.syncResultErrorData sampleSyncResult)
    |>.setObjVal! "path" (toJson sampleSyncResult.path)
    |>.setObjVal! "changedImports" (toJson (#[("Old.Dep" : String), "New.Dep"] : Array String))
    |>.setObjVal! "unresolvedImports" (toJson (#[] : Array String))
    |>.setObjVal! "recoveryPlan"
      (toJson (#[Beam.Broker.RecoveryStep.refresh sampleSyncResult.path] : Array Beam.Broker.RecoveryStep))

private def requireProjectionFallback
    (label : String) (data? : Option Json) (raw : Json) : Except String Unit := do
  let some data := data? | throw <| s!"{label}: expected projected error evidence"
  let original ← requireObjVal label "original_data" data
  require s!"{label}: original error data was changed" (original == raw)
  let projectionError ← data.getObjValAs? String "projection_error"
  require s!"{label}: projection error is empty" (!projectionError.isEmpty)
  requireFieldAbsent label "sync" data
  let .obj fields := data | throw <| s!"{label}: fallback is not an object"
  require s!"{label}: fallback contains unexpected fields" (fields.toList.length == 2)

private def requireOpaqueErrorData
    (label : String) (data? : Option Json) (raw : Json) : Except String Unit := do
  let some data := data? | throw <| s!"{label}: expected preserved error data"
  let original ← requireObjVal label "original_data" data
  require s!"{label}: original error data was changed" (original == raw)
  requireFieldAbsent label "projection_error" data
  let .obj fields := data | throw <| s!"{label}: opaque data wrapper is not an object"
  require s!"{label}: opaque wrapper contains unexpected fields" (fields.toList.length == 1)

def checkSaveImportsChangedProjection : Except String Unit := do
  let raw := sampleSaveImportsChangedData
  let failure : Beam.Broker.ResponseFailure := {
    error := { code := "saveImportsChanged", message := "imports changed after sync", data? := some raw }
  }
  let output ← expectToolError "save imports changed projection" "saveImportsChanged" <|
    Beam.Output.projectResponse (.broker .saveOlean) (.errorResult failure)
  let data := output.data?.getD Json.null
  let sync ← requireObjVal "save imports changed" "sync" data
  requireJsonEq "save imports changed embeds a public sync receipt" sync expectedSync
  requireJsonString "save imports changed" "path" sampleSyncResult.path data
  let changedImports ← data.getObjValAs? (Array String) "changed_imports"
  require "changed imports are retained" (changedImports == #["Old.Dep", "New.Dep"])
  let unresolvedImports ← data.getObjValAs? (Array String) "unresolved_imports"
  require "empty unresolved imports are retained" (unresolvedImports.isEmpty)
  let recoveryPlan ← data.getObjValAs? (Array String) "recovery_plan"
  require "recovery plan is retained" (recoveryPlan == #["lean-beam refresh \"Demo.lean\""])
  requireFieldAbsent "save imports changed" "changedImports" data
  requireFieldAbsent "save imports changed" "unresolvedImports" data
  requireFieldAbsent "save imports changed" "recoveryPlan" data
  requireFieldAbsent "save imports changed" "original_data" data

  let malformedRaw := raw.setObjVal! "path" (toJson "Other.lean")
  let malformedFailure : Beam.Broker.ResponseFailure := {
    error := { code := "saveImportsChanged", message := "imports changed", data? := some malformedRaw }
  }
  let malformed ← expectToolError "save imports changed path mismatch" "saveImportsChanged" <|
    Beam.Output.projectResponse (.broker .saveOlean) (.errorResult malformedFailure)
  requireProjectionFallback "save imports changed path mismatch" malformed.data? malformedRaw

def checkErrorProjectionFallbacks : Except String Unit := do
  let malformedVersion := Json.mkObj [
    ("reason", toJson "documentVersionMismatch"), ("expectedVersion", toJson "three"),
    ("acceptedVersion", toJson (4 : Nat))
  ]
  let malformedVersionError ← expectToolError "malformed typed data fallback" "contentModified" <|
    Beam.Output.projectResponse (.broker .syncFile) <|
      Beam.Broker.errorResponseFor .contentModified "stale" (some malformedVersion)
  requireProjectionFallback "malformed typed data" malformedVersionError.data? malformedVersion

  let extraVersion := Json.mkObj [
    ("reason", toJson "documentVersionMismatch"), ("expectedVersion", toJson (3 : Nat)),
    ("acceptedVersion", toJson (4 : Nat)), ("unexpectedField", toJson true)
  ]
  let extraVersionError ← expectToolError "extra typed data field fallback" "contentModified" <|
    Beam.Output.projectResponse (.broker .syncFile) <|
      Beam.Broker.errorResponseFor .contentModified "stale" (some extraVersion)
  requireProjectionFallback "extra typed data field" extraVersionError.data? extraVersion

  let syncWithExtra := (Beam.Broker.syncResultErrorData sampleSyncResult)
    |>.setObjVal! "hintCount" (toJson (2 : Nat))
  let syncExtraError ← expectToolError "sync error with extra field fallback" "invalidParams" <|
    Beam.Output.projectResponse (.broker .saveOlean) <|
      Beam.Broker.errorResponseFor .invalidParams "save rejected" (some syncWithExtra)
  requireProjectionFallback "sync error extra field" syncExtraError.data? syncWithExtra

  let unknownBackendData := Json.mkObj [("backendCamel", Json.mkObj [("nestedCamel", toJson true)])]
  let unknownCodeError ← expectToolError "unknown error data fallback" "externalError" <|
    Beam.Output.projectResponse (.broker .runAt) <|
      Beam.Broker.Response.errorResult {
        error := { code := "externalError", message := "backend failure", data? := some unknownBackendData }
      }
  requireOpaqueErrorData "unknown backend error data" unknownCodeError.data? unknownBackendData

  let nullError ← expectToolError "explicit null error data" "invalidParams" <|
    Beam.Output.projectResponse (.broker .runAt) <|
      Beam.Broker.errorResponseFor .invalidParams "bad params" (some Json.null)
  requireJsonEq "explicit null error data is present" nullError.json
    (json% {code: "invalidParams", message: "bad params", data: null})
  let cancelled ← expectToolError "cancelled operation" "requestCancelled" <|
    Beam.Output.projectResponse (.broker .syncFile) <|
      Beam.Broker.errorResponseFor .requestCancelled "caller cancelled"
  requireJsonEq "cancelled operation omits unavailable data and progress" cancelled.json
    (json% {code: "requestCancelled", message: "caller cancelled"})

def checkTypedErrorDataProjection : Except String Unit := do
  let versionData := Beam.Broker.documentVersionMismatchErrorData 3 4
    (currentVersion? := some 4) (uri? := some "file:///repo/Demo.lean")
  let versionError ← expectToolError "version mismatch projection" "contentModified" <|
    Beam.Output.projectResponse (.broker .syncFile) <|
      Beam.Broker.errorResponseFor .contentModified "stale" (some versionData)
  requireJsonEq "version mismatch keeps distinct versions and URI" versionError.json <| json% {
    code: "contentModified", message: "stale", data: {
      reason: "documentVersionMismatch", expected_version: 3, accepted_version: 4,
      current_version: 4, uri: "file:///repo/Demo.lean"
    }
  }

  let changedData := Json.mkObj [
    ("reason", toJson "documentChanged"), ("uri", toJson "file:///repo/Demo.lean")
  ]
  let changedError ← expectToolError "document changed projection" "contentModified" <|
    Beam.Output.projectResponse (.broker .runAt) <|
      Beam.Broker.errorResponseFor .contentModified "changed" (some changedData)
  let changed ← (changedError.data?.getD Json.null).getObjVal? "reason"
  require "document changed without version stays projectable" (changed == toJson "documentChanged")

  let hashData := Json.mkObj [
    ("expectedHash", toJson (11 : Nat)), ("actualHash", toJson (12 : Nat)),
    ("uri", toJson "file:///repo/Demo.lean")
  ]
  let hashError ← expectToolError "hash mismatch projection" "contentModified" <|
    Beam.Output.projectResponse (.broker .saveOlean) <|
      Beam.Broker.errorResponseFor .contentModified "hash changed" (some hashData)
  let hashProjected := hashError.data?.getD Json.null
  requireJsonInt "hash mismatch" "expected_hash" 11 hashProjected
  requireJsonInt "hash mismatch" "actual_hash" 12 hashProjected
  requireFieldAbsent "hash mismatch" "expectedHash" hashProjected

def checkStaleSyncError : Except String Unit := do
  let raw := json% {
    targetPath: "Demo.lean",
    staleDirectDeps: [{module: "Dep", path: "Dep.lean", needsSave: true},
      {module: "Other", path: "Other.lean", needsSave: false}],
    saveDeps: ["Dep.lean"], completionBlockingDiagnostics: [],
    recoveryPlan: [{action: "save", path: "Dep.lean"}, {action: "refresh", path: "Demo.lean"}]
  }
  let response := Beam.Broker.errorResponseFor .syncBarrierIncomplete "barrier incomplete" (some raw)
    |>.withFileProgress {updates := 2, done := false}
  let error ← expectToolError "stale dependency projection" "syncBarrierIncomplete" <|
    Beam.Output.projectResponse (.broker .syncFile) response
  requireJsonEq "stale dependency error retains progress and ordered actions" error.json <| json% {
    code: "syncBarrierIncomplete", message: "barrier incomplete", document_progress: {updates: 2, done: false},
    data: {
      target_path: "Demo.lean", stale_direct_deps: [{module: "Dep", path: "Dep.lean", needs_save: true},
        {module: "Other", path: "Other.lean", needs_save: false}],
      save_deps: ["Dep.lean"], completion_blocking_diagnostics: [],
      recovery_plan: ["lean-beam save \"Dep.lean\"", "lean-beam refresh \"Demo.lean\""]
    }
  }

/-- CLI recovery commands are POSIX shell text: a path that is not plain must be single-quoted so
the shell interprets none of its characters, with each embedded quote closed and escaped. -/
def checkRecoveryCommandQuoting : Except String Unit := do
  let raw := json% {
    targetPath: "My Dir/$x'y.lean", staleDirectDeps: [], saveDeps: ["Dep-1.lean"],
    completionBlockingDiagnostics: [],
    recoveryPlan: [{action: "save", path: "Dep-1.lean"}, {action: "refresh", path: "My Dir/$x'y.lean"}]
  }
  let error ← expectToolError "quoted recovery projection" "syncBarrierIncomplete" <|
    Beam.Output.projectResponse (.broker .syncFile) <|
      Beam.Broker.errorResponseFor .syncBarrierIncomplete "barrier incomplete" (some raw)
  let data ← requireObjVal "quoted recovery projection" "data" error.json
  requireJsonEq "plain paths stay double-quoted; shell-sensitive paths are single-quoted"
    (← requireObjVal "quoted recovery projection" "recovery_plan" data)
    (json% ["lean-beam save \"Dep-1.lean\"", "lean-beam refresh 'My Dir/$x'\\''y.lean'"])

def checkSyncErrorReceipts : Except String Unit := do
  let setup ← expectToolError "unsupported setup without sync" "saveUnsupportedSetup" <|
    Beam.Output.projectResponse (.broker .saveOlean) <|
      Beam.Broker.errorResponseFor .saveUnsupportedSetup "unsupported save"
        (some (json% {reason: "unsupportedZeroBuildConfiguration", path: "Demo.lean"}))
  requireJsonEq "pre-sync setup failure retains reason and path" setup.json <| json% {
    code: "saveUnsupportedSetup", message: "unsupported save",
    data: {reason: "unsupportedZeroBuildConfiguration", path: "Demo.lean"}
  }
  let syncErrorData := Beam.Broker.syncResultErrorData sampleSyncResult
  let invalidParamsSyncError ← expectToolError "invalidParams sync error projection" "invalidParams" <|
    Beam.Output.projectResponse (.broker .saveOlean) <|
      Beam.Broker.errorResponseFor .invalidParams "save rejected" (some syncErrorData)
  requireJsonEq "save rejection embeds a public sync receipt" invalidParamsSyncError.json <| json% {
    code: "invalidParams", message: "save rejected", data: {sync: $(expectedSync)}
  }

  for reason in ["Lake module uses batch-only moreLeanArgs", "deferredCompilation"] do
    let raw := syncErrorData
      |>.setObjVal! "reason" (toJson reason)
      |>.setObjVal! "path" (toJson "Demo.lean")
    let error ← expectToolError reason "saveUnsupportedSetup" <|
      Beam.Output.projectResponse (.broker .saveOlean) <|
        Beam.Broker.errorResponseFor .saveUnsupportedSetup "unsupported save" (some raw)
    requireJsonEq reason error.json <| json% {
      code: "saveUnsupportedSetup", message: "unsupported save",
      data: {path: "Demo.lean", reason: $(reason), sync: $(expectedSync)}
    }

def checkCommittedSaveError : Except String Unit := do
  let saveData := Json.mkObj [
    ("saved", toJson sampleSaveResult),
    ("originalData", Json.mkObj [("backendCamel", toJson true)])
  ]
  let saveFailure : Beam.Broker.ResponseFailure := {
    error := { code := "rpcNeedsReconnect", message := "close notification failed", data? := some saveData }
  }
  let saveError ← expectToolError "committed save error projection" "rpcNeedsReconnect" <|
    Beam.Output.projectResponse .closeSave (.errorResult saveFailure)
  requireJsonEq "failed close keeps the committed save and opaque original data" saveError.json <| json% {
    code: "rpcNeedsReconnect", message: "close notification failed",
    data: {original_data: {backendCamel: true}, saved: {
      path: "Demo.lean", module: "Demo", version: 7, source_hash: "source-hash",
      olean: "/tmp/Demo.olean", ilean: "/tmp/Demo.ilean", c: "/tmp/Demo.c", trace: "/tmp/Demo.trace",
      sync: $(expectedSync)
    }}
  }

def checkWorkerRecoveryError : Except String Unit := do
  let raw := json% {recovery: {kind: "newBackend"}}
  let exited ← expectToolError "worker exited" "workerExited" <|
    Beam.Output.projectResponse (.broker .syncFile) <|
      Beam.Broker.errorResponseFor .workerExited "worker exited" (some raw)
  requireJsonEq "worker exit retains the new-backend instruction" exited.json <| json% {
    code: "workerExited", message: "worker exited", data: {recovery: {kind: "newBackend"}}
  }
  let workerData := Beam.Broker.workerRecoveryData (.sync "file:///repo/Demo.lean")
    (some <| Json.mkObj [("untrustedCamel", toJson "preserved")])
  let workerFailure : Beam.Broker.ResponseFailure := {
    error := { code := "workerCrashed", message := "worker exited", data? := some workerData }
  }
  let workerError ← expectToolError "worker recovery projection" "workerCrashed" <|
    Beam.Output.projectResponse (.broker .syncFile) (.errorResult workerFailure)
  let workerProjected := workerError.data?.getD Json.null
  let recovery ← requireObjVal "worker recovery" "recovery" workerProjected
  requireJsonString "worker recovery" "kind" "sync" recovery
  requireJsonString "worker recovery" "uri" "file:///repo/Demo.lean" recovery
  let original ← requireObjVal "worker recovery" "original_data" workerProjected
  requireJsonString "worker original data" "untrustedCamel" "preserved" original
  -- V1: a field another kind owns is not silently dropped; the reply keeps it as a projection error.
  let foreign := json% {recovery: {kind: "newBackend", uri: "file:///repo/Demo.lean"}}
  let foreignError ← expectToolError "foreign recovery field" "workerExited" <|
    Beam.Output.projectResponse (.broker .syncFile) <|
      Beam.Broker.errorResponseFor .workerExited "worker exited" (some foreign)
  let foreignData := foreignError.data?.getD Json.null
  discard <| requireObjVal "foreign recovery field" "projection_error" foreignData
  requireJsonEq "foreign recovery field keeps its original data"
    (← requireObjVal "foreign recovery field" "original_data" foreignData) foreign

def checkHelperErrorEvidence : Except String Unit := do
  let operationResponse := Beam.Broker.Response.success <| Json.mkObj [("producerCamel", toJson true)]
  let helperErrorValue : Beam.Broker.Error := {
    code := "internalError"
    message := "helper operation failed"
    data? := some <| Json.mkObj [("backendCamel", toJson "opaque")]
  }
  let cleanupData := Json.mkObj [
    ("reason", toJson "helperCleanupFailed"),
    ("operation", toJson "save"),
    ("operationOutcome", Json.mkObj [
      ("status", toJson "failed"), ("error", toJson helperErrorValue)
    ]),
    ("cleanup", Json.mkObj [("processJob", toJson "process did not exit")]),
    ("operationResponse", toJson operationResponse)
  ]
  let cleanupError ← expectToolError "helper cleanup failure projection" "internalError" <|
    Beam.Output.projectResponse (.broker .saveOlean) <|
      Beam.Broker.errorResponseFor .internalError "cleanup failed" (some cleanupData)
  let cleanupProjected := cleanupError.data?.getD Json.null
  let outcome ← requireObjVal "helper cleanup error" "operation_outcome" cleanupProjected
  let nestedError ← requireObjVal "helper operation outcome" "error" outcome
  require "nested helper error remains opaque typed evidence" (nestedError == toJson helperErrorValue)
  let rawResponse ← requireObjVal "helper cleanup error" "operation_response" cleanupProjected
  require "operation response evidence is preserved" (rawResponse == toJson operationResponse)
  let cleanup ← requireObjVal "helper cleanup error" "cleanup" cleanupProjected
  requireJsonString "helper cleanup" "process_job" "process did not exit" cleanup

  let helperWrapper := Json.mkObj [("helperError", toJson helperErrorValue)]
  let helperWrapperError ← expectToolError "helper error wrapper projection" "internalError" <|
    Beam.Output.projectResponse (.broker .saveOlean) <|
      Beam.Broker.errorResponseFor .internalError "helper failed" (some helperWrapper)
  let helperProjected := helperWrapperError.data?.getD Json.null
  let helperDetail ← requireObjVal "helper error wrapper" "helper_error" helperProjected
  require "helper error remains opaque typed evidence" (helperDetail == toJson helperErrorValue)

def checkOpaqueOperationEvidence : Except String Unit := do
  let opaqueData := Json.mkObj [("backendCamel", Json.mkObj [("nestedCamel", toJson true)])]
  let opaqueError ← expectToolError "unknown backend error data remains opaque" "internalError" <|
    Beam.Output.projectResponse (.broker .runAt) <|
      Beam.Broker.errorResponseFor .internalError "backend failure" (some opaqueData)
  requireOpaqueErrorData "unknown nested backend JSON" opaqueError.data? opaqueData

  let externalData := Beam.Broker.syncResultErrorData sampleSyncResult
  let externalFailure : Beam.Broker.ResponseFailure := {
    error := { code := "externalError", message := "backend-defined error", data? := some externalData }
  }
  let externalError ← expectToolError "unknown error code does not infer a sync wrapper" "externalError" <|
    Beam.Output.projectResponse (.broker .saveOlean) (.errorResult externalFailure)
  requireOpaqueErrorData "unknown code preserves sync-shaped backend data"
    externalError.data? externalData
def checkUnconfirmedDelivery : Except String Unit := do
  let deliveryFailure := Beam.Broker.responseFailureFor .internalError "output frame rejected"
    (some <| toJson ({} : Beam.Broker.UnconfirmedOperationData))
  let deliveryError ← expectToolError "delivery failure" "internalError" <|
    Beam.Output.projectResponse (.broker .runAt) deliveryFailure.toResponse
  requireJsonEq "delivery failure retains uncertainty" deliveryError.json <| json% {
    code: "internalError", message: "output frame rejected", data: {operation_may_have_completed: true}
  }
  for malformed in #[
      (toJson ({} : Beam.Broker.UnconfirmedOperationData)).setObjVal! "operationMayHaveCompleted" (toJson "true"),
      (toJson ({} : Beam.Broker.UnconfirmedOperationData)).setObjVal! "unexpected" (toJson true)
    ] do
    let failure := { deliveryFailure with error := { deliveryFailure.error with data? := some malformed } }
    let error ← expectToolError "malformed delivery outcome" "internalError" <|
      Beam.Output.projectResponse (.broker .runAt) failure.toResponse
    requireProjectionFallback "malformed delivery outcome" error.data? malformed


def checkSyncNormalization : Except String Unit := do
  let normalizedSync ← expectToolOk "normalize sync result" <|
    Beam.Output.projectResponse (.broker .syncFile) (.success (toJson sampleSyncResult))
  requireJsonEq "sync result" normalizedSync expectedSync
  let empty : Beam.Broker.SyncFileResult := {
    path := "Clean.lean", version := 1, diagnostics := {counts := {}},
    readiness := {saveReady := true, reason := "ok"}
  }
  let emptySync ← expectToolOk "empty sync" <|
    Beam.Output.projectResponse (.broker .syncFile) (.success (toJson empty))
  requireJsonEq "empty sync omits default reason, counts and lists" emptySync <|
    json% {path: "Clean.lean", version: 1, readiness: {save_ready: true}}

  let dupRange : Lean.Lsp.Range := { start := { line := 3, character := 0 }, «end» := { line := 3, character := 5 } }
  let dedupSyncResult : Beam.Broker.SyncFileResult := {
    path := "Demo.lean"
    version := 8
    diagnostics := {
      counts := { error := 1, warning := 1 }
      items? := some #[
        { path := "Demo.lean", uri := "file:///repo/Demo.lean", severity? := some .error,
          range := dupRange, message := "type mismatch" },
        { path := "Demo.lean", uri := "file:///repo/Demo.lean", severity? := some .warning,
          range := { start := { line := 5, character := 0 }, «end» := { line := 5, character := 2 } },
          message := "unused variable" }
      ]
    }
    readiness := {
      saveReady := false
      reason := "documentErrors"
      blockingErrorCount := 1
      blockingDiagnostics := #[{ range := dupRange, severity? := some .error, message := "type mismatch" }]
    }
  }
  let dedupSync ← expectToolOk "sync deduplicates blocking diagnostics from items" <|
    Beam.Output.projectResponse (.broker .syncFile) (Beam.Broker.Response.success <| toJson dedupSyncResult)
  let dedupDiag ← requireObjVal "dedup sync" "diagnostics" dedupSync
  let dedupItems ← requireObjVal "dedup sync diagnostics" "items" dedupDiag
  requireJsonEq "sync omits the duplicate and keeps the warning" dedupItems <| json% [{
    path: "Demo.lean", severity: "warning", message: "unused variable",
    range: {start: {line: 6, character: 0}, "end": {line: 6, character: 2}}
  }]

def checkHoverContents : Except String Unit := do
  let raw := json% {contents: {kind: "markdown", value: "```lean\nNat\n```"}}
  let actual ← expectToolOk "hover projection" <|
    Beam.Output.projectResponse (.broker .hover) (.success raw)
  requireJsonEq "hover flattens MarkupContent" actual (json% {contents: "```lean\nNat\n```"})

def checkDefinitionLocation : Except String Unit := do
  let range := json% {start: {line: 3, character: 0}, "end": {line: 3, character: 5}}
  let defProjected ← expectToolOk "definition normalizes file:// URI to workspace-relative path" <|
    Beam.Output.projectResponse (.broker .definition)
      (Beam.Broker.Response.success <| Json.arr #[
        Json.mkObj [
          ("uri", toJson "file:///repo/Sub/Foo.lean"),
          ("range", range)
        ]
      ])
      (some (System.FilePath.mk "/repo"))
  requireJsonEq "definition returns a workspace-relative location" defProjected <| json% {
    locations: [{path: "Sub/Foo.lean", range: {start: {line: 4, character: 0}, "end": {line: 4, character: 5}}}]
  }

def checkSaveReceipt : Except String Unit := do
  let rawSave := Json.mkObj [
    ("path", toJson "Demo.lean"),
    ("module", toJson "Demo"),
    ("version", toJson (7 : Nat)),
    ("sourceHash", toJson "abc"),
    ("olean", toJson "/tmp/Demo.olean"),
    ("ilean", toJson "/tmp/Demo.ilean"),
    ("c", toJson "/tmp/Demo.c"),
    ("trace", toJson "/tmp/Demo.olean.trace"),
    ("oleanServer", toJson "/tmp/Demo.olean.server"),
    ("irSig", toJson "/tmp/Demo.ir.sig"),
    ("sync", toJson sampleSyncResult)
  ]
  let normalizedSave ← expectToolOk "normalize save result" <|
    Beam.Output.projectResponse (.broker .saveOlean) (.success rawSave)
  let expectedSave := json% {
    path: "Demo.lean", module: "Demo", version: 7, source_hash: "abc",
    olean: "/tmp/Demo.olean", ilean: "/tmp/Demo.ilean", c: "/tmp/Demo.c",
    trace: "/tmp/Demo.olean.trace", olean_server: "/tmp/Demo.olean.server", ir_sig: "/tmp/Demo.ir.sig",
    sync: $(expectedSync)
  }
  requireJsonEq "save result" normalizedSave expectedSave

  let normalizedCloseSave ← expectToolOk "normalize close-save result" <|
    Beam.Output.projectResponse .closeSave <| Beam.Broker.Response.success <|
      Json.mkObj [
        ("closed", toJson true),
        ("saved", rawSave)
      ]
  requireJsonEq "close-save embeds the committed receipt" normalizedCloseSave <|
    json% {closed: true, saved: $(expectedSave)}

  let savedCheckpoint ← expectOk "typed committed checkpoint" <|
    fromJson? (α := Beam.Broker.SaveOleanResult) rawSave
  let staleData := toJson ({ saved := savedCheckpoint, currentVersion? := some 7 } :
    Beam.Broker.SaveFinalizationStaleData)
  let stale ← expectToolError "normalize committed stale close" "contentModified" <|
    Beam.Output.projectResponse .closeSave <|
      Beam.Broker.errorResponseFor .contentModified "document reopened" (some staleData)
  let staleDataProjected := stale.data?.getD Json.null
  let staleSaved ← requireObjVal "stale close" "saved" staleDataProjected
  requireJsonString "stale close saved receipt" "source_hash" "abc" staleSaved
  requireJsonInt "stale close" "current_version" 7 staleDataProjected
  requireFieldAbsent "stale close" "currentVersion" staleDataProjected

  discard <| expectToolError "save result with undeclared field" "invalidResult" <|
    Beam.Output.projectResponse (.broker .saveOlean) <| Beam.Broker.Response.success <|
      rawSave.setObjVal! "extra" (toJson true)
  discard <| expectToolError "close-save result with undeclared field" "invalidResult" <|
    Beam.Output.projectResponse .closeSave <| Beam.Broker.Response.success <|
      Json.mkObj [
        ("closed", toJson true),
        ("saved", rawSave),
        ("extra", toJson true)
      ]

def checkTodoNormalization : Except String Unit := do
  let raw := json% {uri: "file:///repo/Demo.lean", version: 1,
    range: {start: {line: 0, character: 0}, "end": {line: 2, character: 10}},
    items: [
      {kind: "incomplete_proof", range: {start: {line: 1, character: 2}, "end": {line: 1, character: 7}},
        runAtPosition: {line: 1, character: 7}, proofState: {goals: []}},
      {kind: "code_action", range: {start: {line: 1, character: 10}, "end": {line: 1, character: 11}},
        runAtPosition: {line: 1, character: 10}, codeAction: {title: "Replace hole with zero", kind: "quickfix"}},
      {kind: "incomplete_proof", range: {start: {line: 2, character: 4}, "end": {line: 2, character: 9}},
        proofState: {goals: []}}
    ]
  }
  let actual ← expectToolOk "todo projection" <| Beam.Output.projectResponse (.broker .todo) (.success raw)
  requireJsonEq "todo preserves the selected position and omits the unavailable position" actual <| json% {
    version: 1, range: {start: {line: 1, character: 0}, "end": {line: 3, character: 10}},
    items: [
      {kind: "incomplete_proof", range: {start: {line: 2, character: 2}, "end": {line: 2, character: 7}},
        run_at_position: {line: 2, character: 7}, proof_state: {goals: []}},
      {kind: "code_action", range: {start: {line: 2, character: 10}, "end": {line: 2, character: 11}},
        run_at_position: {line: 2, character: 10}, code_action: {title: "Replace hole with zero"}},
      {kind: "incomplete_proof", range: {start: {line: 3, character: 4}, "end": {line: 3, character: 9}},
        proof_state: {goals: []}}
    ]
  }

def checkCodeActionResolveNormalization : Except String Unit := do
  let action := json% {title: "Replace hole with zero", kind: "quickfix"}
  let raw := json% {version: 15, codeAction: $(action)}
  let actual ← expectToolOk "code action resolve" <|
    Beam.Output.projectResponse (.broker .codeActionResolve) (.success raw)
  requireJsonEq "resolved code action retains the full LSP object" actual <|
    json% {version: 15, code_action: $(action)}

def checkTodoCodeActions : Except String Unit := do
  let root : System.FilePath := "/tmp/beam-output-test-ws"
  let reqUri := System.Uri.pathToUri (root / "Demo.lean")
  let otherUri := System.Uri.pathToUri (root / "Other.lean")
  let editRange : Lean.Lsp.Range := {
    start := { line := 1, character := 0 }
    «end» := { line := 1, character := 5 }
  }
  let sameFileEdit : Lean.Lsp.WorkspaceEdit := {
    changes? := some (Std.TreeMap.empty.insert reqUri #[{ range := editRange, newText := "rfl" }])
  }
  let crossFileEdit : Lean.Lsp.WorkspaceEdit := {
    changes? := some (Std.TreeMap.empty.insert otherUri #[{ range := editRange, newText := "exact h" }])
    documentChanges? := some #[.create { uri := System.Uri.pathToUri (root / "New.lean") }]
  }
  let rawTodo := Json.mkObj [
    ("uri", toJson reqUri),
    ("version", toJson (3 : Nat)),
    ("range", toJson editRange),
    ("items", Json.arr #[
      Json.mkObj [
        ("kind", toJson Beam.LSP.Todo.TodoKind.codeAction),
        ("range", toJson editRange),
        ("codeAction", toJson ({ title := "Same file", edit? := some sameFileEdit } : Lean.Lsp.CodeAction))
      ],
      Json.mkObj [
        ("kind", toJson Beam.LSP.Todo.TodoKind.codeAction),
        ("range", toJson editRange),
        ("codeAction", toJson ({ title := "Cross file", edit? := some crossFileEdit } : Lean.Lsp.CodeAction))
      ],
      Json.mkObj [
        ("kind", toJson Beam.LSP.Todo.TodoKind.codeAction),
        ("range", toJson editRange),
        ("codeAction", toJson ({ title := "Lazy unresolved", data? := some (Json.mkObj [("id", toJson (1 : Nat))]) } : Lean.Lsp.CodeAction))
      ],
      Json.mkObj [
        ("kind", toJson Beam.LSP.Todo.TodoKind.codeAction),
        ("range", toJson editRange),
        ("codeAction", toJson ({ title := "Resolved no edit" } : Lean.Lsp.CodeAction))
      ]
    ])
  ]
  let projectedTodo ← expectToolOk "project compact code actions" <|
    Beam.Output.projectResponse (.broker .todo) (Beam.Broker.Response.success rawTodo) (some root)
  let items ← projectedTodo.getObjValAs? (Array Json) "items"
  let actions ← items.mapM (requireObjVal "todo item" "code_action")
  let range := json% {start: {line: 2, character: 0}, "end": {line: 2, character: 5}}
  requireJsonEq "code actions preserve edit targets, resource operations, and unresolved state"
    (Json.arr actions) <| json% [
      {title: "Same file", edits: [{range: $(range), new_text: "rfl"}]},
      {title: "Cross file", edits: [{path: "Other.lean", range: $(range), new_text: "exact h"}],
        resource_ops: [{kind: "create", path: "New.lean"}]},
      {title: "Lazy unresolved", resolved: false},
      {title: "Resolved no edit"}
    ]

  -- Edit paths are decided by the result's document URI, not by the caller's path text: an edit
  -- to `Demo.lean` from `Sub/Demo.lean` keeps its path, and a differently escaped URI for the same
  -- document does not.
  let subUri := System.Uri.pathToUri (root / "Sub" / "Demo.lean")
  let escapedReqUri := System.Uri.pathToUri root ++ "/Demo%2Elean"
  let pathTodo (documentUri editUri : String) : Json := Json.mkObj [
    ("uri", toJson documentUri),
    ("version", toJson (3 : Nat)),
    ("range", toJson editRange),
    ("items", Json.arr #[Json.mkObj [
      ("kind", toJson Beam.LSP.Todo.TodoKind.codeAction),
      ("range", toJson editRange),
      ("codeAction", toJson ({
        title := "Edit"
        edit? := some { changes? := some (Std.TreeMap.empty.insert editUri #[{ range := editRange, newText := "rfl" }]) }
      } : Lean.Lsp.CodeAction))
    ]])
  ]
  let firstEdit (label : String) (todo : Json) : Except String Json := do
    let projected ← expectToolOk label <|
      Beam.Output.projectResponse (.broker .todo) (Beam.Broker.Response.success todo) (some root)
    let items ← projected.getObjValAs? (Array Json) "items"
    let #[item] := items | throw s!"{label}: expected one todo item"
    let action ← requireObjVal label "code_action" item
    let edits ← action.getObjValAs? (Array Json) "edits"
    let #[edit] := edits | throw s!"{label}: expected one text edit"
    pure edit
  let sameNameEdit ← firstEdit "same file name in another directory" (pathTodo subUri reqUri)
  requireJsonEq "edit to a same-named file elsewhere keeps its path" sameNameEdit <|
    json% {path: "Demo.lean", range: $(range), new_text: "rfl"}
  let escapedEdit ← firstEdit "escaped spelling of the document URI" (pathTodo reqUri escapedReqUri)
  requireJsonEq "escaped URI for the same document omits path" escapedEdit <|
    json% {range: $(range), new_text: "rfl"}

def checkEmptyHover : Except String Unit := do
  let actual ← expectToolOk "empty hover projection" <|
    Beam.Output.projectResponse (.broker .hover)
      (.success Json.null (documentVersion? := some 4))
  requireJsonEq "empty hover uses explicit null and keeps the response version" actual <|
    json% {contents: null, version: 4}

def checkBlockingDiagnostics : Except String Unit := do
  let editRange : Lsp.Range := {start := {line := 1, character := 0}, «end» := {line := 1, character := 5}}
  let blockingSync : Beam.Broker.SyncFileResult := {
    path := "Demo.lean"
    version := 5
    diagnostics := { counts := { error := 1 } }
    readiness := {
      saveReady := false
      reason := "blockingErrors"
      blockingErrorCount := 1
      blockingDiagnostics := #[{
        range := editRange
        severity? := some .error
        message := "type mismatch"
        saveBlocking := true
        completionBlocking := true
      }]
      blockingMessages := #[{ message := "elaboration failed", saveBlocking := true, completionBlocking := false }]
    }
  }
  let projectedSync ← expectToolOk "blocking sync projection" <|
    Beam.Output.projectResponse (.broker .syncFile) (Beam.Broker.Response.success (toJson blockingSync))
  let readiness ← requireObjVal "blocking sync readiness" "readiness" projectedSync
  requireJsonEq "readiness keeps independent blocking flags and omits false ones" readiness <| json% {
    save_ready: false, reason: "blockingErrors", blocking_error_count: 1,
    blocking_diagnostics: [{range: {start: {line: 2, character: 0}, "end": {line: 2, character: 5}},
      severity: "error", message: "type mismatch", save_blocking: true, completion_blocking: true}],
    blocking_messages: [{message: "elaboration failed", save_blocking: true}]
  }

def checkReferenceReceipts : Except String Unit := do
  let root : System.FilePath := "/repo"
  let early := json% {uri: "file:///repo/Demo.lean",
    range: {start: {line: 1, character: 0}, "end": {line: 1, character: 5}}}
  let late := json% {uri: "file:///repo/Demo.lean",
    range: {start: {line: 9, character: 0}, "end": {line: 9, character: 3}}}
  let external := json% {uri: "file:///repo/Other.lean",
    range: {start: {line: 1, character: 0}, "end": {line: 1, character: 5}}}
  let publicEarly := json% {path: "Demo.lean",
    range: {start: {line: 2, character: 0}, "end": {line: 2, character: 5}}}
  let publicLate := json% {path: "Demo.lean",
    range: {start: {line: 10, character: 0}, "end": {line: 10, character: 3}}}
  let cases : Array (String × Json × Json) := #[
    ("capped", json% {locations: [$(early), $(late)], total: 3, truncated: true},
      json% {locations: [$(publicEarly), $(publicLate)], total: 3, truncated: true}),
    ("full", json% {locations: [$(early), $(late), $(external)], total: 3, truncated: false},
      json% {locations: [$(publicEarly), $(publicLate), {path: "Other.lean", range: {
        start: {line: 2, character: 0}, "end": {line: 2, character: 5}
      }}]})
  ]
  for (label, raw, expected) in cases do
    let actual ← expectToolOk label <| Beam.Output.projectResponse (.broker .references) (.success raw) (some root)
    requireJsonEq label actual expected

def checkDefinitionTargets : Except String Unit := do
  let raw := json% [{
    targetUri: "file:///repo/Other.lean",
    targetRange: {start: {line: 1, character: 0}, "end": {line: 1, character: 5}},
    targetSelectionRange: {start: {line: 3, character: 4}, "end": {line: 3, character: 8}}
  }]
  let actual ← expectToolOk "definition LocationLink" <|
    Beam.Output.projectResponse (.broker .definition) (.success raw) (some "/repo")
  requireJsonEq "definition link uses its target selection with 1-based lines" actual <| json% {
    locations: [{path: "Other.lean", range: {start: {line: 4, character: 4}, "end": {line: 4, character: 8}}}]
  }
  discard <| expectToolError "definition rejects an unknown result shape" "invalidResult" <|
    Beam.Output.projectResponse (.broker .definition) (.success (json% {unexpected: true}))

def checkMultilineGoal : Except String Unit := do
  let raw := json% {goals: [{hyps: [{names: ["h"], type: "∀ x : Nat,\nx = x"}], target: "True", goalPrefix: "⊢ "}]}
  let actual ← expectToolOk "multiline goal" <|
    Beam.Output.projectResponse (.broker .goals) (.success raw)
  requireJsonEq "multiline hypothesis indents continuation lines" actual <|
    json% {goals: ["h : ∀ x : Nat,\n  x = x\n⊢ True"]}

def checkBrokerFailureCodes : Except String Unit := do
  let cases : Array (Beam.Broker.BrokerFailureCode × String) := #[
    (.invalidParams, "invalidParams"), (.requestCancelled, "requestCancelled"),
    (.contentModified, "contentModified"), (.workerExited, "workerExited"),
    (.syncBarrierIncomplete, "syncBarrierIncomplete"), (.saveTraceStale, "saveTraceStale"),
    (.saveImportsChanged, "saveImportsChanged"), (.saveUnsupportedSetup, "saveUnsupportedSetup"),
    (.saveTargetNotModule, "saveTargetNotModule"), (.internalError, "internalError")
  ]
  let allCodes := Beam.Broker.BrokerFailureCode.all
  require "broker failure fixtures cover the declared codes"
    (allCodes.size == cases.size && cases.all (fun (code, _) => allCodes.contains code))
  for (code, publicCode) in cases do
    let response := Beam.Broker.errorResponseFor code "bad position"
    let output ← expectToolError publicCode publicCode <|
      Beam.Output.projectResponse (.broker .runAt) response
    requireJsonEq publicCode output.json <| json% {code: $(publicCode), message: "bad position"}

def checkControlProjectionCatalog : Except String Unit := do
  let serve := json% {executable: "lean-beam",
    arguments: ["--root", "/repo", "--session-dir", "/session", "serve"]}
  let status := json% {executable: "/owning installation/bin/lean-beam",
    arguments: ["--root", "/repo", "--session-dir", "/session", "status"]}
  let recover := json% {
    executable: "/owning installation/bin/lean-beam",
    arguments: ["--root", "/repo", "--session-dir", "/session",
      "recover", "--generation", "generation-7"]
  }
  let stop := json% {
    executable: "/owner/bin/lean-beam",
    arguments: ["--root", "/repo", "--session-dir", "/session", "stop"]
  }
  let argument := json% {field: "text", preview: "short", omittedChars: 5}
  let publicArgument := json% {field: "text", preview: "short", omitted_chars: 5}
  let observed := json% {ok: true, result: {version: 7, backendCamel: true}}
  let cases : Array (String × String × Json × Json) := #[
    -- recoverProjectDaemon emits the user's preview as well as the recorded generation.
    ("recover generation mismatch", "invalidParams", json% {
      argument: {field: "generation", preview: "requested ' generation", omittedChars: 0},
      generation: "recorded ' generation"
    }, json% {argument: {field: "generation", preview: "requested ' generation", omitted_chars: 0},
      generation: "recorded ' generation"}),
    ("input-file internal error", "internalError", json% {argument: $(argument)},
      json% {argument: $(publicArgument)}),
    ("response-write internal error", "internalError", json% {operationResponse: $(observed)},
      json% {operation_response: $(observed)}),
    -- Installation.installationFailure emits these TargetFailureData fields for unavailable
    -- targets; optional remedyCommand is absent when the target supplies no command.
    ("unavailable Lean target", "setupError", json% {
      selectorPath: "/repo/lean-toolchain", selectorText: "leanprover/lean4:v4.35.0",
      leanCommand: "/sdk/bin/lean", installationRoot: "/installation",
      retainedTargets: ["kept-alias", "leanprover/lean4:v4.34.1"]
    }, json% {selector_path: "/repo/lean-toolchain", selector_text: "leanprover/lean4:v4.35.0",
      lean_command: "/sdk/bin/lean", installation_root: "/installation",
      retained_targets: ["kept-alias", "leanprover/lean4:v4.34.1"]}),
    -- registryReadRecoveryFailure is also returned unchanged as setupError for invalid control
    -- descriptors. This direct producer has no optional diagnostics argument on its setup path.
    ("invalid descriptor setup", "setupError", json% {root: "/repo", sessionDir: "/session",
      descriptorPath: "/session/beam-daemon.json", detail: "invalid descriptor",
      recoveryPrecondition: "verify original producers stopped"},
      json% {root: "/repo", session_dir: "/session",
      descriptor_path: "/session/beam-daemon.json", detail: "invalid descriptor",
      recovery_precondition: "verify original producers stopped"}),
    -- RegistryBlocker.cliFailure changes only the code for an invalid descriptor. This path
    -- cannot receive withBrokerErrorContext's diagnostic because invalid blockers have no
    -- generation to match; doctor failure context is attached at the CLI output boundary.
    ("invalid descriptor recovery", "sessionRecoveryRequired", json% {root: "/repo", sessionDir: "/session",
      descriptorPath: "/session/beam-daemon.json", detail: "invalid descriptor",
      recoveryPrecondition: "verify original producers stopped"},
      json% {root: "/repo", session_dir: "/session",
      descriptor_path: "/session/beam-daemon.json", detail: "invalid descriptor",
      recovery_precondition: "verify original producers stopped"}),
    ("configuration mismatch", "setupError", json% {root: "/repo", sessionDir: "/session", generation: "generation-7",
      remedyCommand: $(stop),
      installationRoot: "/owner", recordedConfigHash: "old", requestedConfigHash: "new",
      recoveryPrecondition: "stop original owner"},
      json% {root: "/repo", session_dir: "/session", generation: "generation-7",
      remedy_command: $(stop),
      installation_root: "/owner", recorded_config_hash: "old", requested_config_hash: "new",
      recovery_precondition: "stop original owner"}),
    -- RegistryBlocker.cliFailure emits the generation/diagnostic data for the unusable
    -- generation branch. diagnostics is a string here, supplied conditionally by
    -- withBrokerErrorContext when a pre-submission connect failure observes the same blocker.
    ("unusable generation recovery", "sessionRecoveryRequired", json% {generation: "generation-7", detail: "endpoint unavailable",
      recoveryPrecondition: "verify owner stopped", diagnostics: "daemon status: recovery required",
      remedyCommand: $(recover)}, json% {generation: "generation-7", detail: "endpoint unavailable",
      recovery_precondition: "verify owner stopped", diagnostics: "daemon status: recovery required",
      remedy_command: $(recover)}),
    -- Direct unresponsive-session callers omit optional diagnostics and do not attach a remedy.
    ("unresponsive session", "sessionUnresponsive", json% {generation: "generation-7", detail: "probe timed out",
      root: "/repo", sessionDir: "/session"}, json% {generation: "generation-7",
      detail: "probe timed out", root: "/repo", session_dir: "/session"}),
    ("no live session", "noLiveSession", json% {remedyCommand: $(serve)}, json% {remedy_command: $(serve)}),
    ("shutdown unconfirmed", "sessionShutdownUnconfirmed", json% {
      root: "/repo", sessionDir: "/session", generation: "generation-7",
      diagnostics: "shutdown remains unconfirmed", remedyCommand: $(status), recoveryCommand: $(recover),
      installationRoot: "/owning installation", recoveryPrecondition: "verify owner stopped"
    }, json% {
      root: "/repo", session_dir: "/session", generation: "generation-7",
      diagnostics: "shutdown remains unconfirmed", remedy_command: $(status), recovery_command: $(recover),
      installation_root: "/owning installation",
      recovery_precondition: "verify owner stopped"
    }),
    ("installation mismatch", "sessionInstallationMismatch", json% {root: "/repo", sessionDir: "/session",
      generation: "generation-7", remedyCommand: $(status), installationRoot: "/owning installation",
      currentInstallationRoot: "/current installation", recoveryPrecondition: "verify owner stopped"},
      json% {root: "/repo", session_dir: "/session", generation: "generation-7",
      remedy_command: $(status), installation_root: "/owning installation",
      current_installation_root: "/current installation", recovery_precondition: "verify owner stopped"}),
    ("interrupted unconfirmed delivery", "requestCancelled", json% {operationMayHaveCompleted: true},
      json% {operation_may_have_completed: true}),
    ("unconfirmed broker delivery", "brokerUnavailable", json% {operationMayHaveCompleted: true},
      json% {operation_may_have_completed: true})
  ]
  -- Membership only: a new structured control code needs its own literal row above.
  let covered := cases.map (·.2.1)
  require "control error fixtures cover every structured control code"
    (Beam.Output.controlErrorDataCodes.all covered.contains &&
      covered.all Beam.Output.controlErrorDataCodes.contains)
  for (label, code, raw, expected) in cases do
    let failure : Beam.Broker.ResponseFailure := {
      error := {code, message := "control failure", data? := some raw}
    }
    let output := Beam.Output.OutputError.fromControlFailure failure
    requireJsonEq label output.json <| json% {
      code: $(code), message: "control failure", data: $(expected)
    }

def checkControlProjectionFallbacks : Except String Unit := do
  let nul := String.singleton (Char.ofNat 0)
  let cases : Array (String × String × Json) := #[
    ("shell string", "noLiveSession", json% {remedyCommand: "lean-beam status"}),
    ("extra command field", "noLiveSession",
      json% {remedyCommand: {executable: "lean-beam", arguments: ["status"], shell: true}}),
    ("empty executable", "noLiveSession", json% {remedyCommand: {executable: "", arguments: ["status"]}}),
    ("non-string argument", "noLiveSession", json% {remedyCommand: {executable: "lean-beam", arguments: [7]}}),
    ("NUL argument", "noLiveSession", json% {remedyCommand: {executable: "lean-beam", arguments: [$(nul)]}}),
    ("invalid diagnostic line", "sessionRecoveryRequired", json% {diagnostics: [1]}),
    ("extra argument field", "invalidParams",
      json% {argument: {field: "text", preview: "short", omittedChars: 5, backendExtra: true}}),
    ("invalid preview size", "invalidParams", json% {argument: {field: "text", preview: "short", omittedChars: "five"}}),
    ("unknown field for recognized code", "noLiveSession", json% {
      remedyCommand: {executable: "lean-beam", arguments: ["status"]}, backendFieldCamel: {nestedCamel: true}
    }),
    ("field owned by another code", "noLiveSession",
      json% {recoveryCommand: {executable: "lean-beam", arguments: ["status"]}})
  ]
  for (label, code, raw) in cases do
    let error := Beam.Output.OutputError.fromControlFailure {
      error := {code, message := label, data? := some raw}
    }
    requireProjectionFallback label error.data? raw
  let raw := json% {recoveryCommand: {executable: "lean-beam", arguments: ["status"]},
    installationRoot: "/opaque", backendFieldCamel: {nestedCamel: true}}
  let unknown := Beam.Output.OutputError.fromControlFailure {
    error := {code := "externalError", message := "opaque backend", data? := some raw}
  }
  requireOpaqueErrorData "unknown control code keeps recovery-shaped evidence" unknown.data? raw

private def projectRunAtProfile (label : String) (profile : Json) : Except String Json := do
  let response := Beam.Broker.Response.success <|
    json% {success: false, messages: [], traces: [], profile: $(profile)}
  expectToolOk label <| Beam.Output.projectResponse (.broker .runAt) response

def checkProfileProjection : Except String Unit := do
  -- Parent and child share a normalized thread. Rounding independent durations would
  -- make the child end later than its parent (34.8 vs 34.7 ms).
  let wire := json% {elapsedNs: 35500000, initialThresholdMs: 1, truncated: false, spans: [
    {thread: "7", category: "Kernel", tag: "", startNs: 22747214, stopNs: 34773273,
      label: "typechecking declarations [demo]"},
    {parent: 0, thread: "7", category: "tactic", tag: "simp", startNs: 22762243, stopNs: 34733818,
      label: "simp", range: {start: {line: 0, character: 0}, "end": {line: 0, character: 4}}},
    {parent: 1, thread: "99", category: "Meta.synthInstance", tag: "", startNs: 24500000, stopNs: 24600000,
      label: "CharZero ℚ"}
  ]}
  let actual ← projectRunAtProfile "profiled semantic failure" wire
  requireJsonEq "profiled semantic failure retains exact timing and summary receipts" actual <| json% {
    success: false, profile: {
      elapsed_ms: 35.5, initial_threshold_ms: 1, truncated: false,
      spans: [
        {thread: 0, category: "Kernel", start_ms: 22.7, duration_ms: 12.1},
        {parent: 0, thread: 0, category: "tactic", tag: "simp", start_ms: 22.8, duration_ms: 11.9,
          range: {start: {line: 1, character: 0}, "end": {line: 1, character: 4}}},
        {parent: 1, thread: 1, category: "Meta.synthInstance", start_ms: 24.5, duration_ms: 0.1}
      ],
      summary: {
        top_spans: [{span: 0, category: "Kernel", duration_ms: 12.1, label: "typechecking declarations [demo]",
          inner_span: {span: 1, category: "tactic", duration_ms: 11.9, tag: "simp", label: "simp"}}],
        phase_spans: [{span: 0, category: "Kernel", duration_ms: 12.1, label: "typechecking declarations [demo]"}],
        collapsed_spans: 2, omitted_from_top: 0
      }
    }
  }
  let empty ← projectRunAtProfile "known empty profile" <|
    json% {elapsedNs: 0, initialThresholdMs: 1, truncated: false, spans: []}
  requireJsonEq "known empty evidence is explicit" empty <| json% {
    success: false, profile: {elapsed_ms: 0, initial_threshold_ms: 1, truncated: false, spans: [],
      summary: {top_spans: [], phase_spans: [], collapsed_spans: 0, omitted_from_top: 0}}
  }

  let shortChild ← projectRunAtProfile "retained but undisplayed child" <|
    json% {elapsedNs: 10000000, initialThresholdMs: 1, truncated: false, spans: [
      {thread: "7", category: "outer", tag: "", startNs: 0, stopNs: 10000000},
      {parent: 0, thread: "7", category: "small", tag: "", startNs: 1000000, stopNs: 2000000}
    ]}
  let profile ← requireObjVal "short child" "profile" shortChild
  let summary ← requireObjVal "short child" "summary" profile
  requireJsonEq "a short child counts as collapsed without inventing an inner measurement" summary <| json% {
    top_spans: [{span: 0, category: "outer", duration_ms: 10}],
    phase_spans: [], collapsed_spans: 1, omitted_from_top: 0
  }

def checkProfileTimingBoundaries : Except String Unit := do
  let intervals : Array (Nat × Json × Bool) := #[
    (49_949_999, json% 49.9, false), (49_950_000, json% 50, true)
  ]
  for (interval, expected, truncated) in intervals do
    let label := s!"profile at {interval} ns"
    let actual ← projectRunAtProfile label <| json% {
      elapsedNs: $(interval), initialThresholdMs: 1, truncated: $(truncated), spans: [
        {thread: "7", category: "step", tag: "", startNs: 237, stopNs: $(interval)},
        {parent: 0, thread: "7", category: "step", tag: "", startNs: 374, stopNs: $(interval)}
      ]
    }
    let profile ← requireObjVal label "profile" actual
    let elapsed ← requireObjVal label "elapsed_ms" profile
    requireJsonEq label elapsed expected
    requireJsonBool label "truncated" truncated profile
    let spans ← profile.getObjValAs? (Array Json) "spans"
    requireJsonEq label (Json.arr spans) <| json% [
      {thread: 0, category: "step", start_ms: 0, duration_ms: $(expected)},
      {parent: 0, thread: 0, category: "step", start_ms: 0, duration_ms: $(expected)}
    ]

def checkProfileSummaryReceipts : Except String Unit := do
  let spans := (Array.range 11).map fun i =>
    {thread := 7, category := if i == 10 then "Kernel" else "step", tag := "",
      startNs := i * 5_000_000, stopNs := i * 5_000_000 + 2_000_000,
      label? := some s!"step {i}" : Beam.LSP.RunAt.Profile.Span}
  let actual ← projectRunAtProfile "equal-duration profile" <|
    toJson ({elapsedNs := 55_000_000, spans} : Beam.LSP.RunAt.Profile.Result)
  let profile ← requireObjVal "profile result" "profile" actual
  let summary ← requireObjVal "profile" "summary" profile
  let top ← summary.getObjValAs? (Array Json) "top_spans"
  let indices ← top.mapM (·.getObjValAs? Nat "span")
  let labels ← top.mapM (·.getObjValAs? String "label")
  require "tie retains the first ten observations in trace order"
    (indices == #[0, 1, 2, 3, 4, 5, 6, 7, 8, 9])
  require "top labels stay attached to their own observations"
    (labels == #["step 0", "step 1", "step 2", "step 3", "step 4", "step 5", "step 6", "step 7", "step 8", "step 9"])
  let phases ← requireObjVal "summary" "phase_spans" summary
  requireJsonEq "phase outside top ten remains visible with its own label" phases <|
    json% [{span: 10, category: "Kernel", duration_ms: 2, label: "step 10"}]
  requireJsonInt "only the top list contributes to omissions" "omitted_from_top" 1 summary
  requireJsonInt "independent spans are not collapsed" "collapsed_spans" 0 summary
  requireJsonBool "top selection alone does not truncate evidence" "truncated" false profile

def checkProfileLabelOmission : Except String Unit := do
  let clipped := ("".pushn 'λ' 159) ++ "…"
  let labelCases : Array (String × Option String × Option String × Option String) := #[
    ("equal", some "grind", some "grind", none),
    ("equal clipped previews", some clipped, some clipped, none),
    ("different", some "simp", some "grind", some "grind"),
    ("missing outer", none, some "grind", some "grind"),
    ("missing inner", some "grind", none, none),
    ("both absent", none, none, none)
  ]
  for (label, outerLabel?, innerLabel?, expectedInnerLabel?) in labelCases do
    let spans : Array Beam.LSP.RunAt.Profile.Span := #[
      {thread := 0, category := "Elab.step", tag := "Lean.Parser.Tactic.tacticSeq",
        startNs := 0, stopNs := 100_000_000, label? := outerLabel?},
      {thread := 0, parent? := some 0, category := "Elab.step", tag := "Lean.Parser.Tactic.grind",
        startNs := 10_000_000, stopNs := 70_000_000, label? := innerLabel?},
      {thread := 0, category := "Kernel", tag := "", startNs := 100_000_000, stopNs := 130_000_000,
        label? := some "grind"}
    ]
    let actual ← projectRunAtProfile label <|
      toJson ({elapsedNs := 130_000_000, spans} : Beam.LSP.RunAt.Profile.Result)
    let profile ← requireObjVal label "profile" actual
    let summary ← requireObjVal label "summary" profile
    let top ← summary.getObjValAs? (Array Json) "top_spans"
    let some outer := top[0]? | throw s!"{label}: missing top span"
    require s!"{label}: outer label stays as supplied"
      ((outer.getObjVal? "label").toOption == outerLabel?.map Json.str)
    let inner ← requireObjVal label "inner_span" outer
    let measurement := json% {span: 1, category: "Elab.step", tag: "Lean.Parser.Tactic.grind", duration_ms: 60}
    let expected := match expectedInnerLabel? with
      | none => measurement
      | some text => measurement.setObjVal! "label" (toJson text)
    requireJsonEq s!"{label}: inner measurement survives label elision" inner expected

def checkTenthsFormatting : Except String Unit := do
  for (ticks, expected) in [(0, "0"), (5, "0.5"), (10, "1"), (123, "12.3"), (1000, "100")] do
    require s!"tenths {ticks}: expected {expected}" (Beam.Output.formatTenthsMs ticks == expected)

def pureCases : Array (Case (Unit → Except String Unit)) := #[
  ⟨"output.run-at", fun () => checkRunAtNormalization⟩,
  ⟨"output.progress", fun () => checkProgress⟩,
  ⟨"output.failure-evidence", fun () => checkProjectionFailureEvidence⟩,
  ⟨"output.scope", fun () => checkExplicitResultScope⟩,
  ⟨"output.sync", fun () => checkSyncNormalization⟩,
  ⟨"output.save-receipt", fun () => checkSaveReceipt⟩,
  ⟨"output.blocking-diagnostics", fun () => checkBlockingDiagnostics⟩,
  ⟨"output.hover", fun () => checkHoverContents⟩,
  ⟨"output.empty-hover", fun () => checkEmptyHover⟩,
  ⟨"output.definition-location", fun () => checkDefinitionLocation⟩,
  ⟨"output.definition-targets", fun () => checkDefinitionTargets⟩,
  ⟨"output.references", fun () => checkReferenceReceipts⟩,
  ⟨"output.multiline-goal", fun () => checkMultilineGoal⟩,
  ⟨"output.todo", fun () => checkTodoNormalization⟩,
  ⟨"output.code-action-resolve", fun () => checkCodeActionResolveNormalization⟩,
  ⟨"output.todo-code-actions", fun () => checkTodoCodeActions⟩,
  ⟨"output.broker-failure-codes", fun () => checkBrokerFailureCodes⟩,
  ⟨"output.save-imports-changed", fun () => checkSaveImportsChangedProjection⟩,
  ⟨"output.error-fallbacks", fun () => checkErrorProjectionFallbacks⟩,
  ⟨"output.document-change-errors", fun () => checkTypedErrorDataProjection⟩,
  ⟨"output.stale-sync-error", fun () => checkStaleSyncError⟩,
  ⟨"output.recovery-command-quoting", fun () => checkRecoveryCommandQuoting⟩,
  ⟨"output.sync-error-receipts", fun () => checkSyncErrorReceipts⟩,
  ⟨"output.committed-save-error", fun () => checkCommittedSaveError⟩,
  ⟨"output.worker-recovery-error", fun () => checkWorkerRecoveryError⟩,
  ⟨"output.helper-error-evidence", fun () => checkHelperErrorEvidence⟩,
  ⟨"output.opaque-operation-evidence", fun () => checkOpaqueOperationEvidence⟩,
  ⟨"output.unconfirmed-delivery", fun () => checkUnconfirmedDelivery⟩,
  ⟨"output.control-errors", fun () => checkControlProjectionCatalog⟩,
  ⟨"output.control-fallbacks", fun () => checkControlProjectionFallbacks⟩,
  ⟨"output.profile", fun () => checkProfileProjection⟩,
  ⟨"output.profile-timing", fun () => checkProfileTimingBoundaries⟩,
  ⟨"output.profile-summary", fun () => checkProfileSummaryReceipts⟩,
  ⟨"output.profile-labels", fun () => checkProfileLabelOmission⟩,
  ⟨"output.tenths", fun () => checkTenthsFormatting⟩
]

end BeamTest.OutputTest
