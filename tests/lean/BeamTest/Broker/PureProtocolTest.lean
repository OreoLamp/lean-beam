/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import BeamTest.Case
import Beam.Broker.Errors
import Beam.Broker.Lean
import Beam.Broker.Protocol
import Beam.Broker.Readiness
import Beam.Broker.StaleDirectDeps
import Beam.Cli.LeanOperation
import Beam.Daemon.Startup
import Beam.JsonPretty
import BeamTest.Assert

open Lean
open Lean.Lsp
open Beam.Broker
open BeamTest.Assert.Pure

/-! Broker response codecs, daemon handshakes, and readiness policy without a running daemon. -/

namespace BeamTest.Broker.PureProtocolTest

private def expectDecodeFailure (α : Type) [FromJson α] (label : String) (json : Json) :
    Except String Unit := do
  match fromJson? (α := α) json with
  | .ok _ => throw s!"{label}: expected decode failure"
  | .error _ => pure ()

private def decodeResponse (label : String) (json : Json) : Except String Response :=
  (fromJson? json).mapError (fun err => s!"{label}: failed to decode response: {err}")

private def lspPos (line character : Nat) : Lsp.Position := { line, character }

private def lspRange (line character endCharacter : Nat) : Lsp.Range :=
  { start := lspPos line character, «end» := lspPos line endCharacter }

private def diagnostic (severity : DiagnosticSeverity) (message : String) : Diagnostic :=
  let range := lspRange 0 0 1
  { range, fullRange? := some range, severity? := some severity, message }

private def syncResultFor
    (version : Nat) (saveReady : Bool := true) (reason : String := "ok")
    (blockingErrorCount : Nat := 0) (warningCount : Nat := 0) : SyncFileResult := {
  path := "Demo.lean"
  version
  diagnostics := { counts := { error := 0, warning := warningCount, information := 0, hint := 0, unknown := 0 } }
  readiness := {
    saveReady
    reason
    blockingErrorCount
    blockingDiagnostics := #[]
    blockingMessages := #[]
  }
}

private def syncDiagnosticCountsJson : Json := Json.mkObj [
  ("error", toJson (0 : Nat)), ("warning", toJson (0 : Nat)),
  ("information", toJson (0 : Nat)), ("hint", toJson (0 : Nat)),
  ("unknown", toJson (0 : Nat)), ("total", toJson (0 : Nat))]

private def syncReadinessJson (saveReady : Bool := true) : Json := Json.mkObj [
  ("saveReady", toJson saveReady),
  ("reason", toJson (if saveReady then "ok" else "documentErrors")),
  ("blockingErrorCount", toJson (if saveReady then 0 else 1 : Nat)),
  ("blockingDiagnostics", toJson (#[] : Array SyncBlockingDiagnostic)),
  ("blockingMessages", toJson (#[] : Array SyncBlockingCommandMessage))]

private def syncFileResultJson (version : Nat) (readiness : Json) : Json := Json.mkObj [
  ("path", toJson "Demo.lean"), ("version", toJson version),
  ("diagnostics", Json.mkObj [("counts", syncDiagnosticCountsJson)]),
  ("readiness", readiness)]

def exactErrorAssertions : Except String Unit := do
  let wrong : Response := .errorResult {
    error := { code := "-32602", message := "fixture" }
  }
  for code in #["contentModified", "requestCancelled", "workerExited", "invalidParams"] do
    let response : Response := .errorResult { error := { code, message := "fixture" } }
    discard <| requireErrorCode s!"error assertion accepts {code}" code response
    match requireErrorCode "error assertion" code wrong with
    | .ok _ => throw s!"error assertion accepted -32602 when expecting {code}"
    | .error _ => pure ()

def daemonReadiness : Except String Unit := do
  let identity : DaemonIdentity := { daemonId := "ready-generation", configHash := "ready-config" }
  let expected := json% {schemaVersion: 1, port: 43123, identity: {
    daemonId: "ready-generation", configHash: "ready-config"
  }}
  let literal := expected.compress
  let ready := Beam.Daemon.StartupReady.ofEndpoint (.tcp 43123) identity
  require "readiness encoder matches authored wire receipt" (ready.encodeLine == literal)
  match Beam.Daemon.StartupReady.decodeLine identity literal with
  | .ok (.tcp port) => require "readiness decoder accepts authored line" (port.toNat == 43123)
  | _ => throw "readiness decoder rejected authored line"
  let wrongIdentity : DaemonIdentity := { daemonId := "other-generation", configHash := identity.configHash }
  let wrong := Beam.Daemon.StartupReady.decodeLine wrongIdentity literal
  let .error wrongError := wrong | throw "readiness accepted another generation"
  require "readiness rejects another generation"
    (wrongError == "Beam daemon readiness identity does not match the spawned generation")
  let unsupported := (expected.setObjVal! "schemaVersion" (toJson (2 : Nat))).compress
  let .error unsupportedError := Beam.Daemon.StartupReady.decodeLine identity unsupported
    | throw "readiness accepted unsupported schema"
  require "readiness rejects unsupported schema"
    (unsupportedError == "unsupported Beam daemon readiness schema 2")
  for (port, message) in [(0, "Beam daemon readiness port 0 is outside 1-65535"),
      (65536, "Beam daemon readiness port 65536 is outside 1-65535")] do
    let invalidPort := (expected.setObjVal! "port" (toJson port)).compress
    let .error portError := Beam.Daemon.StartupReady.decodeLine identity invalidPort
      | throw s!"readiness accepted invalid port {port}"
    require s!"readiness rejects port {port}" (portError == message)
  let edge := (expected.setObjVal! "port" (toJson (65535 : Nat))).compress
  let endpoint ← expectOk "maximum valid readiness port" (Beam.Daemon.StartupReady.decodeLine identity edge)
  let .tcp port := endpoint
  require "readiness preserves port 65535" (port == 65535)
  expectDecodeFailure Beam.Daemon.StartupReady "readiness requires schema version"
    (json% {port: 43123, identity: {daemonId: "ready-generation", configHash: "ready-config"}})

def serverHello : Except String Unit := do
  let identity : DaemonIdentity := { daemonId := "hello-generation", configHash := "hello-config" }
  let literal := json% {schemaVersion: 1, identity: {
    daemonId: "hello-generation", configHash: "hello-config"
  }}
  let wire := literal.compress
  requireJsonEq "server greeting encoder matches authored receipt"
    (toJson (ServerHello.current identity)) literal
  match ServerHello.decode identity wire with
  | .ok () => pure ()
  | .error err => throw s!"server greeting rejected authored JSON: {err}"
  let wrong : DaemonIdentity := { daemonId := "other-generation", configHash := identity.configHash }
  let .error wrongError := ServerHello.decode wrong wire | throw "server greeting accepted another generation"
  require "server greeting rejects another generation"
    (wrongError == "Beam daemon greeting identity does not match the selected session")
  let unsupported := (literal.setObjVal! "schemaVersion" (toJson (2 : Nat))).compress
  let .error error := ServerHello.decode identity unsupported
    | throw "server greeting accepted unsupported schema"
  require "server greeting rejects unsupported schema" (error == "unsupported Beam daemon greeting schema 2")

def responseShapeAndDecode : Except String Unit := do
  let successJson := toJson <| Response.success (json% {value: 1})
  requireJsonBool "success response" "ok" true successJson
  requireFieldPresent "success response" "result" successJson
  requireFieldAbsent "success response" "error" successJson
  let errorJson := toJson <| errorResponseFor .invalidParams "bad request"
  requireJsonBool "error response" "ok" false errorJson
  requireFieldPresent "error response" "error" errorJson
  requireFieldAbsent "error response" "result" errorJson
  requireFieldAbsent "semantic success response" "clientRequestId" successJson
  let success ← decodeResponse "success" <| json% {ok: true, result: {value: 1}}
  let payload ← requireResponseResult "authored success" success
  requireJsonEq "success response decoder retains payload" payload (json% {value: 1})
  let error ← decodeResponse "error" <| json% {ok: false, error: {code: "invalidParams", message: "bad request"}}
  discard <| requireError "authored error response" "invalidParams" "bad request" error
  let versionedWire := json% {ok: true, result: {ok: true}, documentVersion: 42}
  let versionedResponse := (Response.success (json% {ok: true})).withDocumentVersion 42
  requireJsonEq "response encoder retains document version" (toJson versionedResponse) versionedWire
  let versioned ← decodeResponse "response document version" versionedWire
  require "response documentVersion preserved" (versioned.documentVersion? == some 42)
  expectDecodeFailure Response "missing ok success" (json% {result: {value: 1}})
  expectDecodeFailure Response "missing ok error" (json% {error: {code: "invalidParams", message: "bad request"}})
  expectDecodeFailure Response "error with result" (json% {ok: false, result: null, error: {code: "invalidParams", message: "bad request"}})
  expectDecodeFailure Response "ok with error" (json% {ok: true, error: {code: "invalidParams", message: "bad request"}})
  expectDecodeFailure Response "ok=false without error" (json% {ok: false})
  expectDecodeFailure Response "ok=true without result" (json% {ok: true})
  expectDecodeFailure Response "response with undeclared field" (json% {ok: true, result: {}, extra: true})

def streamMessageCodec : Except String Unit := do
  let response := Response.success (json% {value: 1})
  let authoredResponse := json% {kind: "response", payload: {ok: true, result: {value: 1}}}
  requireJsonEq "response stream encoder matches authored receipt"
    (toJson <| StreamMessage.response none response) authoredResponse
  let valid ← expectOk "authored response stream" <| fromJson? (α := StreamMessage) authoredResponse
  match valid with
  | .response none _ => pure ()
  | other => throw s!"authored response stream decoded as {(toJson other).compress}"
  let correlated := json% {kind: "response", clientRequestId: "req-response", payload: {
    ok: true, result: {value: 1}
  }}
  requireJsonEq "correlated response stream encoder uses outer ID"
    (toJson <| StreamMessage.response (some "req-response") response) correlated
  let correlatedDecoded ← expectOk "authored correlated response" (fromJson? (α := StreamMessage) correlated)
  match correlatedDecoded with
  | .response (some "req-response") response =>
      let payload ← requireResponseResult "correlated response" response
      requireJsonEq "correlated response retains payload" payload (json% {value: 1})
  | _ => throw "correlated response lost its outer ID or response variant"
  let progress : SyncFileProgress := { updates := 2, done := false }
  let progressWire := json% {kind: "fileProgress", clientRequestId: "req-1", payload: {updates: 2, done: false}}
  requireJsonEq "progress stream encoder matches authored receipt"
    (toJson <| StreamMessage.fileProgress (some "req-1") progress) progressWire
  let decodedProgress ← expectOk "progress stream decode" <| fromJson? (α := StreamMessage) progressWire
  match decodedProgress with
  | .fileProgress (some id) decoded =>
      require "progress retains request ID and payload" (id == "req-1" && decoded.updates == 2 && !decoded.done)
  | other => throw s!"progress stream decoded as {(toJson other).compress}"
  let diag : StreamDiagnostic := {
    path := "Demo.lean", uri := "file:///repo/Demo.lean", version? := some 3,
    severity? := some .warning, range := lspRange 0 0 1, message := "unused variable"
  }
  let diagWire := json% {kind: "diagnostic", clientRequestId: "req-2", payload: {
    path: "Demo.lean", uri: "file:///repo/Demo.lean", version: 3, severity: 2,
    range: {start: {line: 0, character: 0}, "end": {line: 0, character: 1}},
    message: "unused variable", completionBlocking: false
  }}
  requireJsonEq "diagnostic stream encoder matches authored receipt"
    (toJson <| StreamMessage.diagnostic (some "req-2") diag) diagWire
  let decodedDiagnostic ← expectOk "diagnostic stream decode" <| fromJson? (α := StreamMessage) diagWire
  match decodedDiagnostic with
  | .diagnostic (some id) decoded =>
      require "diagnostic stream retains correlation and payload"
        (id == "req-2" && decoded.path == "Demo.lean" && decoded.uri == "file:///repo/Demo.lean" &&
          decoded.version? == some 3 && decoded.severity? == some .warning &&
          decoded.range == lspRange 0 0 1 && decoded.message == "unused variable")
  | other => throw s!"diagnostic stream decoded as {(toJson other).compress}"
  for (label, malformed) in [
    ("missing payload", json% {kind: "response"}),
    ("wrong payload", json% {kind: "fileProgress", payload: {ok: true, result: {}}}),
    ("legacy response field", json% {kind: "response", response: {ok: true, result: {}}}),
    ("legacy progress field", json% {kind: "fileProgress", fileProgress: {updates: 2, done: false}}),
    ("legacy diagnostic field", json% {kind: "diagnostic", diagnostic: $(toJson diag)}),
    ("nested request ID", json% {kind: "response", payload: {clientRequestId: "req-response", ok: true, result: {}}, clientRequestId: "req-response"}),
    ("undeclared field", json% {kind: "fileProgress", payload: {updates: 2, done: false}, extra: true})] do
      expectDecodeFailure StreamMessage s!"stream rejects {label}" malformed

def saveResultCodec : Except String Unit := do
  let saveResult : SaveOleanResult := {
    module := "Demo", sourceHash := "9a9bdc9950870951",
    olean := "/tmp/Demo.olean", ilean := "/tmp/Demo.ilean", c := "/tmp/Demo.c",
    trace := "/tmp/Demo.olean.trace", oleanServer? := some "/tmp/Demo.olean.server",
    irSig? := some "/tmp/Demo.ir.sig", sync := syncResultFor 7
  }
  let wire := json% {
    module: "Demo", sourceHash: "9a9bdc9950870951", path: "Demo.lean", version: 7,
    olean: "/tmp/Demo.olean", ilean: "/tmp/Demo.ilean", c: "/tmp/Demo.c",
    trace: "/tmp/Demo.olean.trace", oleanServer: "/tmp/Demo.olean.server",
    irSig: "/tmp/Demo.ir.sig", sync: {
      path: "Demo.lean", version: 7,
      diagnostics: {counts: {error: 0, warning: 0, information: 0, hint: 0, unknown: 0, total: 0}},
      readiness: {saveReady: true, reason: "ok", blockingErrorCount: 0,
        blockingDiagnostics: [], blockingMessages: []}
    }
  }
  requireJsonEq "save result encoder matches authored receipt" (toJson saveResult) wire
  let decoded ← expectOk "save result decode" <| fromJson? (α := SaveOleanResult) wire
  require "save result preserves artifacts and derives path/version from sync"
    (decoded.sourceHash == saveResult.sourceHash && decoded.irSig? == saveResult.irSig? &&
      decoded.path == "Demo.lean" && decoded.version == 7 && decoded.sync.version == 7)
  let closeWire := json% {closed: true, saved: $(wire)}
  let closeSaveResult : CloseSaveResult := { saved := saveResult }
  requireJsonEq "close-save encoder matches authored receipt" (toJson closeSaveResult) closeWire
  let closed ← expectOk "close-save decode" <| fromJson? (α := CloseSaveResult) closeWire
  require "close-save preserves closure and nested save" (closed.closed && closed.saved.module == "Demo")
  let staleJson := toJson ({ saved := saveResult, currentVersion? := some 7 } : SaveFinalizationStaleData)
  requireJsonString "same-version stale close reason" "reason" "savedDocumentChanged" staleJson
  requireJsonBool "stale close did not close replacement" "closed" false staleJson
  requireJsonInt "stale close retains public version" "currentVersion" 7 staleJson
  let retained ← expectOk "stale close retains saved payload" <| staleJson.getObjValAs? SaveOleanResult "saved"
  require "stale close preserves committed source evidence" (retained.sourceHash == saveResult.sourceHash)
  requireFieldAbsent "absent current document omits version" "currentVersion"
    (toJson ({ saved := saveResult } : SaveFinalizationStaleData))
  for originalData in [json% {detail: "original typed data"}, json% "opaque data", Json.null] do
    let failed := toJson ({ saved := saveResult, originalData? := some originalData } : SaveFinalizationFailureData)
    requireFieldAbsent "ambiguous delivery failure" "closed" failed
    let retainedData ← requireObjVal "post-save failure" "originalData" failed
    require "post-save failure preserves original data" (retainedData.compress == originalData.compress)
  let .obj wireFields := wire | throw "authored save fixture is not an object"
  expectDecodeFailure SaveOleanResult "save result missing required artifact" (.obj (wireFields.erase "olean"))
  expectDecodeFailure SaveOleanResult "save result path mismatch" <| wire.setObjVal! "path" (toJson "Other.lean")
  expectDecodeFailure SaveOleanResult "save result version mismatch" <| wire.setObjVal! "version" (toJson (8 : Nat))
  expectDecodeFailure CloseSaveResult "malformed nested save" <|
    closeWire.setObjVal! "saved" (wire.setObjVal! "extra" (toJson true))
  expectDecodeFailure CloseSaveResult "close-save reports false" <| closeWire.setObjVal! "closed" (toJson false)

private def fieldsAppearInOrder (text : String) : List String → Bool
  | [] => true
  | field :: rest =>
      match text.splitOn field with
      | [] | [_] => false
      | _ :: suffix => fieldsAppearInOrder (String.intercalate field suffix) rest

def orderedJsonPretty : Except String Unit := do
  let resp : Response := (Response.success <| toJson <| syncResultFor 3).withFileProgress {
    updates := 2, done := true, rangeEndLine? := some 1
  }
  let json := toJson resp
  let rendered := Beam.orderedJsonPretty json
  let expected := String.intercalate "\n" [
    "{", "  \"ok\": true,", "  \"result\": {", "    \"path\": \"Demo.lean\",",
    "    \"version\": 3,", "    \"diagnostics\": {", "      \"counts\": {",
    "        \"error\": 0,", "        \"warning\": 0,", "        \"information\": 0,",
    "        \"hint\": 0,", "        \"unknown\": 0,", "        \"total\": 0", "      }",
    "    },", "    \"readiness\": {", "      \"saveReady\": true,",
    "      \"reason\": \"ok\",", "      \"blockingErrorCount\": 0,",
    "      \"blockingDiagnostics\": [],", "      \"blockingMessages\": []", "    }",
    "  },", "  \"fileProgress\": {", "    \"done\": true,", "    \"updates\": 2,",
    "    \"rangeEndLine\": 1", "  }", "}"
  ]
  require "ordered JSON pretty output matches exact receipt" (rendered == expected)
  let parsed ← expectOk "ordered JSON pretty parse" (Json.parse rendered)
  require "ordered JSON pretty output round-trips" (parsed.compress == json.compress)
  let progress ← requireObjVal "pretty output" "fileProgress" json
  requireFieldAbsent "pretty progress" "line" progress
  requireFieldAbsent "pretty progress" "totalLines" progress
  requireJsonInt "pretty progress" "rangeEndLine" 1 progress
  let runAtJson := json% {ok: true, result: {
    success: true, messages: [], next_handle: {session: "session"}, document_progress: {done: true}
  }}
  for text in #[Beam.orderedJsonCompact runAtJson, Beam.orderedJsonPretty runAtJson] do
    require "run-at result precedes next handle and document progress"
      (fieldsAppearInOrder text ["\"success\"", "\"messages\"", "\"next_handle\"", "\"document_progress\""])

def syncFileResultCodec : Except String Unit := do
  let valid := syncFileResultJson 7 (syncReadinessJson true)
  discard <| (fromJson? (α := SyncFileResult) valid).mapError id
  expectDecodeFailure SyncDiagnosticCounts "diagnostic total differs from severity sum"
    (syncDiagnosticCountsJson.setObjVal! "total" (toJson (1 : Nat)))
  for field in #["saveReady", "errorCount", "warningCount", "saveReadyReason", "blockingDiagnostics",
      "blockingCommandMessages", "stateErrorCount", "stateCommandErrorCount"] do
    expectDecodeFailure SyncFileResult s!"sync result removed top-level field {field}"
      (valid.setObjVal! field Json.null)
  let incomplete := json% {
    reason: "ok", blockingErrorCount: 0, blockingDiagnostics: [], blockingMessages: []
  }
  expectDecodeFailure SyncFileResult "sync result missing saveReady" (syncFileResultJson 7 incomplete)

def failureResponseConversions : Except String Unit := do
  for code in BrokerFailureCode.all do
    require s!"broker failure code {code.name} round-trips" (BrokerFailureCode.ofName? code.name == some code)
  require "unknown broker failure code remains unknown" (BrokerFailureCode.ofName? "not-a-broker-failure" |>.isNone)
  let data := json% {uri: "file:///A.lean"}
  let failure : BrokerFailure := { code := .contentModified, message := "file changed", data? := some data }
  let err ← requireError "broker failure response" "contentModified" "file changed" failure.toResponse
  let some actual := err.data? | throw "broker failure response omitted error data"
  require "broker failure response preserves data" (actual.compress == data.compress)
  let progress : SyncFileProgress := { updates := 3, done := false, rangeEndLine? := some 17 }
  let responseFailure : ResponseFailure := {
    error := { code := "backendSpecific", message := "backend failed", data? := some data },
    fileProgress? := some progress
  }
  match responseFailure.toResponse with
  | .successResult .. => throw "response failure converted to success"
  | .errorResult failure =>
      require "response failure preserves backend code and progress"
        (failure.error.code == "backendSpecific" && failure.fileProgress? == some progress)

def lakeHelperOutputCodec : Except String Unit := do
  let required := ["oleanPath", "ileanPath", "cPath", "tracePath"]
  let optional := ["oleanServerPath", "oleanPrivatePath", "irPath", "irSigPath", "bcPath"]
  let root := if System.Platform.isWindows then "C:\\fixture\\" else "/fixture/"
  let path := fun field => root ++ field ++ " spaces λ \"quote\" \\slash"
  let metadata := json% {depHash: "retained"}
  for includeOptional in [false, true] do
    let fields := required ++ if includeOptional then optional else []
    let literal := Json.mkObj <| fields.map (fun field => (field, toJson (path field))) ++ [
      ("traceMetadata", metadata), ("moduleName", toJson ("Saved" : String))]
    let optionPath (field : String) : Option System.FilePath :=
      if includeOptional then some (System.FilePath.mk (path field)) else none
    let expected : LeanSaveSpec := {
      oleanPath := path "oleanPath", ileanPath := path "ileanPath",
      cPath := path "cPath", tracePath := path "tracePath",
      oleanServerPath? := optionPath "oleanServerPath", oleanPrivatePath? := optionPath "oleanPrivatePath",
      irPath? := optionPath "irPath", irSigPath? := optionPath "irSigPath", bcPath? := optionPath "bcPath",
      moduleName := "Saved", traceMetadata := metadata
    }
    requireJsonEq "helper spec encoder preserves the authored native paths" (toJson expected) literal
    let decoded : LeanSaveSpec ← expectOk "authored helper spec" (fromJson? literal)
    require "helper spec decoder keeps required fields"
      (decoded.oleanPath == expected.oleanPath && decoded.ileanPath == expected.ileanPath &&
        decoded.cPath == expected.cPath && decoded.tracePath == expected.tracePath &&
        decoded.moduleName == "Saved" && decoded.traceMetadata == metadata)
    require "helper spec decoder keeps optional fields"
      (decoded.oleanServerPath? == expected.oleanServerPath? &&
        decoded.oleanPrivatePath? == expected.oleanPrivatePath? &&
        decoded.irPath? == expected.irPath? && decoded.irSigPath? == expected.irSigPath? &&
        decoded.bcPath? == expected.bcPath?)
    let .obj entries := literal | throw "authored helper spec must be an object"
    for field in required do
      expectDecodeFailure LeanSaveSpec s!"helper spec requires {field}" (.obj (entries.erase field))
    expectDecodeFailure LeanSaveSpec "helper spec optional path needs a string"
      (literal.setObjVal! "oleanServerPath" (toJson true))

def versionMismatchErrorData : Except String Unit := do
  let data := Beam.Broker.documentVersionMismatchErrorData 1 2
    (currentVersion? := some 2) (uri? := some "file:///A.lean")
  requireJsonString "version mismatch" "reason" "documentVersionMismatch" data
  requireJsonInt "version mismatch" "expectedVersion" 1 data
  requireJsonInt "version mismatch" "acceptedVersion" 2 data
  requireJsonInt "version mismatch" "currentVersion" 2 data
  requireJsonString "version mismatch" "uri" "file:///A.lean" data

def readinessBoundary : Except String Unit := do
  let uri := "file:///workspace/SaveSmoke/A.lean"
  let clean := decideSyncBarrier uri 7 (some { updates := 1, done := true }) none false #[]
  require "clean readiness barrier completes and preserves prior progress"
    (!clean.incomplete && clean.fileProgress? == some { updates := 1, done := true })
  let fatalBusy := decideSyncBarrier uri 7 none (some { updates := 2, done := false }) true #[]
  require "fatal snapshot leaves busy barrier incomplete with explanation"
    (fatalBusy.incomplete && fatalBusy.message?.any (·.contains "Lean diagnostics barrier did not complete"))
  let completed := decideSyncBarrier uri 7 none (some { updates := 2, done := false }) false #[]
  require "accepted completed snapshot overrides delayed progress notification"
    (!completed.incomplete && completed.fileProgress? == some { updates := 2, done := true })
  let fatal := decideSyncBarrier uri 7 none (some { updates := 2, done := true }) true #[]
  require "fatal snapshot cannot be completed by progress" fatal.incomplete
  let incompleteDiagnostic := diagnostic .information "Failed to build module dependencies."
  let diagnosticBarrier := decideSyncBarrier uri 7 none
    (some { updates := 4, done := true }) false #[incompleteDiagnostic]
  require "stale dependency diagnostic forces an incomplete barrier and unfinished progress"
    (diagnosticBarrier.incomplete && diagnosticBarrier.fileProgress? == some { updates := 4, done := false })
  let hints : Array StaleDirectDepHint := #[
    { module := "SaveSmoke.B", path := "SaveSmoke/B.lean", needsSave := true },
    { module := "SaveSmoke.C", path := "SaveSmoke/C.lean", needsSave := false },
    { module := "SaveSmoke.D", path := "SaveSmoke/D.lean", needsSave := true }]
  let response := syncBarrierIncompleteFailure uri 7 "SaveSmoke/A.lean" hints
    #[incompleteDiagnostic] diagnosticBarrier.fileProgress?
  let message :=
    "Lean diagnostics barrier did not complete for file:///workspace/SaveSmoke/A.lean at version 7. " ++
    "Follow recovery_plan in order; stop if a step fails. After refresh succeeds, inspect its " ++
    "diagnostics and save readiness before continuing. If a save is unsupported or the barrier remains " ++
    "incomplete, stop retrying and inspect upstream diagnostics and configuration. " ++
    "If you run lake build instead, first stop the CLI owner or drop the MCP workspace and confirm " ++
    "cleanup; rebuild only after cleanup completes, then start a fresh session or workspace."
  let err ← requireError "incomplete sync response" "syncBarrierIncomplete" message response.toResponse
  require "readiness error response preserves progress metadata"
    (response.fileProgress? == diagnosticBarrier.fileProgress?)
  let data ← requireErrorData "incomplete sync response" err
  requireJsonString "incomplete sync data" "targetPath" "SaveSmoke/A.lean" data
  let saveDeps ← requireObjVal "incomplete sync data" "saveDeps" data
  let saveDeps ← expectOk "save dependency paths" (fromJson? (α := Array String) saveDeps)
  require "incomplete sync includes unsaved dependencies only, in order"
    (saveDeps == #["SaveSmoke/B.lean", "SaveSmoke/D.lean"])
  let blocking ← requireObjVal "incomplete sync data" "completionBlockingDiagnostics" data
  let blocking ← expectOk "completion blocking diagnostics" (fromJson? (α := Array SyncBlockingDiagnostic) blocking)
  require "incomplete sync preserves blocking diagnostic" <|
    blocking.any (fun item => item.completionBlocking && item.message.contains "Failed to build module dependencies.")
  let plan ← requireObjVal "incomplete sync data" "recoveryPlan" data
  let plan ← expectOk "incomplete sync recovery plan" (fromJson? (α := Array RecoveryStep) plan)
  require "recovery plan saves unsaved deps before refreshing target" (plan == #[
    .save "SaveSmoke/B.lean", .save "SaveSmoke/D.lean", .refresh "SaveSmoke/A.lean"])
  for (label, extra) in #[("no hints", #[]), ("saved dependency", #[hints[1]!])] do
    let data := staleSyncErrorData "SaveSmoke/A.lean" extra
    let json ← requireObjVal label "recoveryPlan" data
    let plan ← expectOk s!"{label} recovery plan" (fromJson? (α := Array RecoveryStep) json)
    require s!"{label} recovery plan refreshes only the target" (plan == #[.refresh "SaveSmoke/A.lean"])
  let success := syncFileSuccessResponse
    (syncResultFor 9 (saveReady := false) (reason := "documentErrors") (blockingErrorCount := 1))
    (some { updates := 5, done := true })
  require "successful sync can report not save-ready and retain progress" (success.ok && success.fileProgress? == some { updates := 5, done := true })
  let payload ← requireResponseResult "successful sync" success
  requireJsonInt "successful sync payload" "version" 9 payload
  requireJsonString "successful sync payload" "path" "Demo.lean" payload
  for field in #["warningCount", "stateErrorCount", "stateCommandErrorCount", "blockingDiagnostics",
      "blockingCommandMessages", "saveReady", "saveReadyReason"] do
    requireFieldAbsent "successful sync payload" field payload
  let decoded ← expectOk "successful sync payload" (fromJson? (α := SyncFileResult) payload)
  require "successful sync nests readiness and keeps blocking evidence separate from diagnostic counts"
    (!decoded.readiness.saveReady && decoded.readiness.blockingErrorCount == 1 && decoded.diagnostics.counts.error == 0)
  let stable := syncFileSuccessResponse
    (syncResultFor 10 (saveReady := false) (reason := "documentErrors")
      (blockingErrorCount := 1) (warningCount := 5)) none
  let stablePayload ← requireResponseResult "stable count sync" stable
  for field in #["errorCount", "warningCount", "stateErrorCount", "stateCommandErrorCount",
      "blockingDiagnostics", "blockingCommandMessages"] do
    requireFieldAbsent "stable count sync payload" field stablePayload
  let interactive := syncFileSuccessResponse (syncResultFor 11) none
  let interactivePayload ← requireResponseResult "interactive sync" interactive
  for field in #["errorCount", "stateErrorCount", "stateCommandErrorCount", "blockingDiagnostics",
      "blockingCommandMessages", "saveReady", "saveReadyReason"] do
    requireFieldAbsent "interactive sync payload" field interactivePayload
  let interactiveDecoded ← expectOk "interactive sync decode" (fromJson? (α := SyncFileResult) interactivePayload)
  require "interactive sync retains nested save readiness" interactiveDecoded.readiness.saveReady

def recoveryStepCodec : Except String Unit := do
  for (step, wire) in [
      (RecoveryStep.save "Dep.lean", json% {action: "save", path: "Dep.lean"}),
      (.refresh "My Dir/A.lean", json% {action: "refresh", path: "My Dir/A.lean"})] do
    requireJsonEq s!"recovery step {repr step} matches authored wire" (toJson step) wire
    let decoded ← expectOk "authored recovery step" (fromJson? (α := RecoveryStep) wire)
    require "authored recovery step decodes to expected action" (decoded == step)
  expectDecodeFailure RecoveryStep "recovery rejects undeclared field" (json% {action: "save", path: "A.lean", extra: true})
  expectDecodeFailure RecoveryStep "recovery rejects unknown action" (json% {action: "build", path: "A.lean"})
  expectDecodeFailure RecoveryStep "recovery requires path" (json% {action: "save"})

def staleDirectDepHints : Except String Unit := do
  let imports := #["SaveSmoke.B"]
  let unsavedHistory : DocumentState.ModuleHistories := Std.TreeMap.empty.insert "SaveSmoke.B" ({
    path := "SaveSmoke/B.lean", lastSyncEventSeq := 9, lastSaveEventSeq := 2,
    lastRawSourceHash? := some 11, lastTextChangeEventSeq := 9
  } : ModuleHistory)
  let unsaved := collectStaleDirectDepHints imports 7 unsavedHistory
  let some hint := unsaved[0]? | throw "expected unsaved stale direct dependency hint"
  require "unsaved stale dependency needs save and retains module/path"
    (hint.needsSave && hint.module == "SaveSmoke.B" && hint.path == "SaveSmoke/B.lean")
  let savedHistory : DocumentState.ModuleHistories := Std.TreeMap.empty.insert "SaveSmoke.B" ({
    path := "SaveSmoke/B.lean", lastSyncEventSeq := 9, lastSaveEventSeq := 10,
    lastRawSourceHash? := some 11, lastTextChangeEventSeq := 9
  } : ModuleHistory)
  let saved := collectStaleDirectDepHints imports 7 savedHistory
  let some savedHint := saved[0]? | throw "expected saved stale direct dependency hint"
  require "saved stale dependency does not need save" (!savedHint.needsSave)
  let noopHistory : DocumentState.ModuleHistories := Std.TreeMap.empty.insert "SaveSmoke.B" ({
    path := "SaveSmoke/B.lean", lastSyncEventSeq := 10, lastSaveEventSeq := 2,
    lastRawSourceHash? := some 11, lastTextChangeEventSeq := 4
  } : ModuleHistory)
  require "no-op dependency sync after target creates no stale hint"
    (collectStaleDirectDepHints imports 7 noopHistory).isEmpty

def pureCases : Array (Case (Unit → Except String Unit)) := #[
  ⟨"assert.error-code", fun () => exactErrorAssertions⟩,
  ⟨"broker.daemon-readiness-wire", fun () => daemonReadiness⟩,
  ⟨"broker.server-hello-wire", fun () => serverHello⟩,
  ⟨"broker.response-wire", fun () => responseShapeAndDecode⟩,
  ⟨"broker.stream-message-wire", fun () => streamMessageCodec⟩,
  ⟨"broker.save-result-wire", fun () => saveResultCodec⟩,
  ⟨"json.ordered-pretty", fun () => orderedJsonPretty⟩,
  ⟨"broker.sync-file-result-wire", fun () => syncFileResultCodec⟩,
  ⟨"broker.failure-conversions", fun () => failureResponseConversions⟩,
  ⟨"broker.lake-helper-output-wire", fun () => lakeHelperOutputCodec⟩,
  ⟨"broker.version-mismatch-data", fun () => versionMismatchErrorData⟩,
  ⟨"broker.sync-readiness", fun () => readinessBoundary⟩,
  ⟨"broker.recovery-step-wire", fun () => recoveryStepCodec⟩,
  ⟨"broker.stale-direct-dependency-hints", fun () => staleDirectDepHints⟩
]

end BeamTest.Broker.PureProtocolTest


