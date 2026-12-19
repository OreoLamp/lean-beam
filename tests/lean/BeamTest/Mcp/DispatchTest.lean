/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import BeamTest.Case
import BeamTest.Broker.Backend
import BeamTest.Mcp.Client
import BeamTest.Assert
import BeamTest.Fixture
import Beam.Task

open Lean Lean.Json
open BeamTest.Assert
open BeamTest.Fixture

namespace BeamTest.Mcp.DispatchTest

private def requireJsonArray (label : String) : Json → IO (Array Json)
  | Json.arr values => pure values
  | other => throw <| IO.userError s!"{label} is not an array: {other.compress}"

private def expectWorkspaceRootError
    (label rootText expectedMessage : String) : IO Unit := do
  match ← Beam.Lean.Workspace.resolveRoot rootText with
  | .ok root =>
      throw <| IO.userError s!"{label}: invalid workspace root resolved as {root}"
  | .error err =>
      require s!"{label}: workspace error should contain '{expectedMessage}'"
        (err.message.contains expectedMessage)

@[beam_case inprocess "mcp.dispatch.workspace-root"]
def checkWorkspaceRootValidation : IO Unit := withScratchDir fun fixtureRoot => do
  IO.FS.writeFile (fixtureRoot / "lean-toolchain") "fixture-toolchain\n"
  let emptyRoot := fixtureRoot / "empty"
  let fileRoot := fixtureRoot / "not-a-directory"
  let missingRoot := fixtureRoot / "missing"
  IO.FS.createDirAll emptyRoot
  IO.FS.writeFile fileRoot "not a workspace directory\n"
  expectWorkspaceRootError "relative workspace root" "relative/project" "absolute path"
  expectWorkspaceRootError "missing workspace root" missingRoot.toString s!"is missing or inaccessible: {missingRoot}"
  expectWorkspaceRootError "workspace root file" fileRoot.toString "not a directory"
  expectWorkspaceRootError "non-project workspace root" emptyRoot.toString
    "not a Lean/Lake project"

  match ← Beam.Lean.Workspace.resolveRoot fixtureRoot.toString with
  | .error err =>
      throw <| IO.userError s!"scratch Lean project root was rejected: {err.message}"
  | .ok root =>
      require "valid scratch project root should retain its independently known spelling"
        (root == fixtureRoot)

private def withWorkspace (root : System.FilePath) (arguments : Json) : Json :=
  arguments.setObjVal! "workspace" (toJson <| Beam.Workspace.Descriptor.ofRoot root)

private def expectRpcErrorCode (label : String) (expected : Int) (resp : Json) : IO Json := do
  let err ← requireObjVal label "error" resp
  requireJsonInt label "code" expected err
  pure err

/-- The single text block of a tool result, as rendered (`Beam.Mcp.Render`). -/
private def toolText (label : String) (result : Json) : IO String := do
  requireFieldAbsent label "structuredContent" result
  let content ← IO.ofExcept <| (result.getObjValAs? (Array Json) "content").mapError IO.userError
  require s!"{label}: expected single content block" (content.size == 1)
  let some first := content[0]? | throw <| IO.userError s!"{label}: missing content[0]"
  IO.ofExcept <| (first.getObjValAs? String "text").mapError IO.userError

/-- The rendered header: the lines before the first blank line. -/
private def headerLines (text : String) : List String :=
  (text.splitOn "\n").takeWhile (!·.isEmpty)

private def requireHeader (label : String) (text : String) (lines : List String) : IO Unit :=
  for line in lines do
    require s!"{label}: expected header line '{line}' in:\n{text}" ((headerLines text).contains line)

/-- No header line renders `key`. -/
private def requireNoHeader (label : String) (text : String) (key : String) : IO Unit :=
  require s!"{label}: unexpected '{key}' header in:\n{text}"
    (!(headerLines text).any (·.startsWith s!"{key}: "))

private def requireVersionHeader (label : String) (text : String) : IO Unit :=
  require s!"{label}: expected a version header in:\n{text}"
    ((headerLines text).any fun line => line.startsWith "v" && (line.drop 1).toNat?.isSome)

private def expectToolErrorCode (label expectedCode : String) (resp : Json) : IO String := do
  let result ← requireObjVal s!"{label} response" "result" resp
  requireJsonBool s!"{label} result" "isError" true result
  let text ← toolText s!"{label} result" result
  requireHeader s!"{label} error" text [s!"error: {expectedCode}"]
  pure text

private def requireRuntimeActiveResult
    (label : String)
    (expected : Bool)
    (response : Json) : IO Unit := do
  let result ← requireObjVal s!"{label} response" "result" response
  requireJsonBool s!"{label} result" "isError" false result
  let text ← toolText s!"{label} result" result
  requireHeader s!"{label} result" text [s!"runtime_active: {expected}"]

private def requireLegacyRuntimeActive (client : Client) (label : String) (id : Nat) (expected : Bool) :
    IO Unit := do
  requireRuntimeActiveResult label expected <|
    ← client.request label id "tools/call" (some <| Client.toolParams "beam_version")

private def requireModernResultEnvelope (label : String) (result : Json) : IO Unit := do
  requireJsonString label "resultType" "complete" result
  let resultMeta ← requireObjVal label "_meta" result
  let serverInfo ← requireObjVal label "io.modelcontextprotocol/serverInfo" resultMeta
  requireJsonString label "name" Beam.Mcp.serverName serverInfo

@[beam_case inprocess "mcp.dispatch.modern"]
def checkModernProtocol : IO Unit := withClient {} fun client => do
  let discoverResp ← client.request "modern discover" 100 "server/discover" <|
    some (Json.mkObj [("_meta", Client.modernMeta)])
  let discover ← requireObjVal "modern discover" "result" discoverResp
  requireModernResultEnvelope "modern discover" discover
  requireJsonInt "modern discover" "ttlMs" (Int.ofNat Beam.Mcp.publicCacheTtlMs) discover
  requireJsonString "modern discover" "cacheScope" "public" discover
  let runtime? ← Beam.Mcp.Server.Internal.serverRuntime? client.state
  require "server/discover succeeds without creating a runtime" runtime?.isNone
  match ← client.state.protocolState with
  | .undecided => pure ()
  | other => throw <| IO.userError s!"discover selected a protocol family: {repr other}"

  let listResp ← client.request "metadata-marked modern tools/list" 101 "tools/list" <|
    some (Json.mkObj [("_meta", Client.modernMeta)])
  let listResult ← requireObjVal "modern tools/list" "result" listResp
  requireModernResultEnvelope "modern tools/list" listResult
  requireJsonInt "modern tools/list" "ttlMs" (Int.ofNat Beam.Mcp.publicCacheTtlMs) listResult
  let modernToolsJson ← requireObjVal "modern tools/list" "tools" listResult
  let modernTools ← requireJsonArray "modern tools/list tools" modernToolsJson
  require "modern tools/list has a tool" (!modernTools.isEmpty)
  match ← client.state.protocolState with
  | .modern => pure ()
  | other => throw <| IO.userError s!"metadata-marked tools/list did not select modern state: {repr other}"
  let before := (← client.sent).size
  client.notify "notifications/example-unknown"
  discard <| client.request "modern discover again" 102 "server/discover" <|
    some (Json.mkObj [("_meta", Client.modernMeta)])
  require "unknown notification produces no reply" ((← client.sent).size == before + 1)

@[beam_case inprocess "mcp.dispatch.legacy"]
def checkServerBasics : IO Unit := withClient {} fun client => do
  let invalidInit ← client.request "initialize without params" 1 "initialize"
  discard <| expectRpcErrorCode "initialize without params" (-32602) invalidInit
  match ← client.state.protocolState with
  | .undecided => pure ()
  | other => throw <| IO.userError s!"invalid initialize selected a protocol family: {repr other}"

  let initResp ← client.request "legacy initialize" 2 "initialize" <| some <|
    Client.legacyInitializeParams
  let initResult ← requireObjVal "legacy initialize" "result" initResp
  requireJsonString "legacy initialize" "protocolVersion" Beam.Mcp.legacyProtocolVersion initResult
  let serverInfo ← requireObjVal "legacy initialize" "serverInfo" initResult
  requireJsonString "legacy initialize serverInfo" "name" "lean-beam-mcp" serverInfo
  requireJsonString "legacy initialize serverInfo" "version" Beam.Version.projectVersion serverInfo
  let capabilities ← requireObjVal "legacy initialize" "capabilities" initResult
  discard <| IO.ofExcept (capabilities.getObjVal? "logging" >>= Json.getObj?)
  let toolsCapability ← requireObjVal "legacy initialize capabilities" "tools" capabilities
  requireJsonBool "legacy initialize tools capability" "listChanged" false toolsCapability
  match ← client.state.protocolState with
  | .legacy legacy =>
      require "legacy initialize awaits notifications/initialized"
        (legacy.phase == .awaitingInitialized)
  | other => throw <| IO.userError s!"initialize did not select legacy state: {repr other}"

  -- Dispatch must route tools/list through operation admission, which needs the readiness phase.
  let preReady ← client.request "tools/list before notifications/initialized" 7 "tools/list"
  let preReadyError ← expectRpcErrorCode "tools/list before notifications/initialized" (-32600) preReady
  requireJsonString "tools/list before notifications/initialized" "message"
    "notifications/initialized is required before MCP operation requests" preReadyError

  let before := (← client.sent).size
  client.notify "notifications/initialized"
  match ← client.state.protocolState with
  | .legacy legacy => require "initialized makes legacy ready" (legacy.phase == .ready)
  | other => throw <| IO.userError s!"initialized did not retain legacy state: {repr other}"

  let listResp ← client.request "legacy tools/list" 3 "tools/list"
  require "initialized notification has no response" ((← client.sent).size == before + 1)
  let listResult ← requireObjVal "legacy tools/list" "result" listResp
  let _ ← requireJsonArray "legacy tools/list tools" =<<
    requireObjVal "legacy tools/list" "tools" listResult

  let unknown ← client.request "unknown method" 4 "beam/unknown"
  discard <| expectRpcErrorCode "unknown method" (-32601) unknown
  let invalidParams ← client.request "invalid tools/list params" 5 "tools/list" <|
    some <| Json.mkObj [("unexpected", toJson true)]
  discard <| expectRpcErrorCode "invalid tools/list params" (-32602) invalidParams

  requireLegacyRuntimeActive client "discovery and version lookup must not start a runtime" 6 false

private def diagnosticLogNotifications (notifications : Array Json) : Array Json :=
  notifications.filter fun notification =>
    (notification.getObjValAs? String "method").toOption == some "notifications/message" &&
      ((notification.getObjVal? "params").toOption.bind fun params =>
        (params.getObjValAs? String "logger").toOption) == some "lean.diagnostic"

private def requireDiagnosticLog
    (notifications : Array Json)
    (level severity path : String) : IO Json := do
  let logs := diagnosticLogNotifications notifications
  let some notification := logs.find? fun notification =>
      match notification.getObjVal? "params" with
      | .error _ => false
      | .ok params =>
          (params.getObjValAs? String "level").toOption == some level &&
          match params.getObjVal? "data" with
          | .error _ => false
          | .ok data =>
              (data.getObjValAs? String "severity").toOption == some severity &&
                (data.getObjValAs? String "path").toOption == some path
    | throw <| IO.userError
        s!"expected {level}/{severity} diagnostic log for {path}, got {(toJson notifications).compress}"
  pure notification

private def expectNoDiagnosticLogs (label : String) (notifications : Array Json) : IO Unit := do
  let logs := diagnosticLogNotifications notifications
  unless logs.isEmpty do
    throw <| IO.userError s!"expected no {label} diagnostic logs, got {(toJson logs).compress}"

private def expectNoDiagnosticLog
    (label : String)
    (notifications : Array Json)
    (severity path : String) : IO Unit := do
  let logs := diagnosticLogNotifications notifications
  let found := logs.any fun notification =>
    match notification.getObjVal? "params" with
    | .error _ => false
    | .ok params =>
        match params.getObjVal? "data" with
        | .error _ => false
        | .ok data =>
            (data.getObjValAs? String "severity").toOption == some severity &&
              (data.getObjValAs? String "path").toOption == some path
  if found then
    throw <| IO.userError
      s!"expected no {label} {severity} diagnostic log for {path}, got {(toJson logs).compress}"

private def mcpOptionsWithPlugin : IO Beam.Mcp.Server.Options := do
  let plugin ← BeamTest.Fixture.pluginPath
  let installation ← IO.currentDir
  pure {
    resolveRuntime := fun _ _ => do return .ok {
      command := "lean", plugin
      daemonBin := ← workerLauncher
      toolchain := "library fixture", identity := ⟨installation, "library fixture"⟩
    }
    admitRuntime := fun _ _ _ => pure (.ok ())
  }

private def callLeanSync
    (client : Client)
    (root : System.FilePath)
    (id : Nat)
    (path : String)
    (diagnostics? : Option Beam.Broker.DiagnosticScope := none) : IO Json := do
  let arguments := withWorkspace root <| Json.mkObj <|
    [("path", toJson path)] ++
    match diagnostics? with
    | some scope => [("diagnostics", toJson scope)]
    | none => []
  client.request s!"lean_sync {path}" id "tools/call" <|
    some <| Client.toolParams "lean_sync" arguments

@[beam_case inprocess "mcp.dispatch.runtime-admission" needs "lean-worker"]
def checkRuntimeAdmissionPolicy : IO Unit := withScratchDir fun parent => do
  copySaveProjectFixture (parent / "A")
  copySaveProjectFixture (parent / "B")
  let rootA ← Beam.resolveExistingPath (parent / "A")
  let rootB ← Beam.resolveExistingPath (parent / "B")
  let base ← mcpOptionsWithPlugin
  let counts : Std.Mutex (Nat × Nat) ← Std.Mutex.new (0, 0)
  let rejectA ← Std.Mutex.new false
  let gate ← Std.Mutex.new (none : Option (IO.Promise Unit × IO.Promise Unit))
  let opts : Beam.Mcp.Server.Options := { base with
    resolveRuntime := fun context root => do
      counts.atomically do modify fun (created, admitted) => (created + 1, admitted)
      base.resolveRuntime context root
    admitRuntime := fun _ root recorded => do
      counts.atomically do modify fun (created, admitted) => (created, admitted + 1)
      require "reuse must retain the originally accepted description"
        (recorded.identity.generation == "library fixture")
      if root == rootA then
        let selected ← gate.atomically do
          let selected : Option (IO.Promise Unit × IO.Promise Unit) ← get
          set (none : Option (IO.Promise Unit × IO.Promise Unit))
          pure selected
        if let some (entered, release) := selected then
          entered.resolve ()
          discard <| IO.wait release.result?
        if ← rejectA.atomically get then
          return .error <| Beam.Mcp.RpcError.invalidRequest "fixture admission rejection"
      pure (.ok ())
  }
  withClient opts fun client => do
    client.handshake
    let discovery ← client.request "discovery" 2 "tools/list"
    let discoveryResult ← requireObjVal "discovery" "result" discovery
    let discoveryTools ← requireObjVal "discovery" "tools" discoveryResult
    require "discovery returns tools without admission" (!(← requireJsonArray "discovery tools" discoveryTools).isEmpty)
    require "discovery must neither create nor admit a runtime" ((← counts.atomically get) == (0, 0))
    let syncOk := fun root id => do
      let response ← callLeanSync client root id "SaveSmoke/B.lean"
      let result ← requireObjVal "admission sync" "result" response
      requireJsonBool "admission sync" "isError" false result
    syncOk rootA 3
    syncOk rootB 4
    require "each new workspace resolves once" ((← counts.atomically get) == (2, 0))
    let missingPolicy : Beam.Mcp.Server.Options := {
      opts with admitRuntime := ({} : Beam.Mcp.Server.Options).admitRuntime
    }
    let missing ← callLeanSync { client with opts := missingPolicy } rootA 13 "SaveSmoke/B.lean"
    let missingError ← expectRpcErrorCode "reuse requires an explicit policy" (-32600) missing
    let missingMessage ← IO.ofExcept <| (missingError.getObjValAs? String "message").mapError IO.userError
    require "omitting admission must fail closed" (missingMessage.contains "policy is not configured")
    rejectA.atomically <| set true
    let rejected ← callLeanSync client rootA 5 "SaveSmoke/B.lean"
    discard <| expectRpcErrorCode "rejected A" (-32600) rejected
    syncOk rootB 6
    rejectA.atomically <| set false
    syncOk rootA 7
    require "reuse admits without constructing another runtime" ((← counts.atomically get) == (2, 3))

    let entered : IO.Promise Unit ← IO.Promise.new
    let release : IO.Promise Unit ← IO.Promise.new
    gate.atomically <| set (some (entered, release))
    let stalled ← Beam.dedicatedTask <|
      callLeanSync client rootA 8 "SaveSmoke/B.lean"
    let staleResponse ← try
      let ready ← Beam.waitTaskWithTimeout entered.result? 10000
      require "admission did not rendezvous" ready.isSome
      -- Until it is admitted a call does not hold its workspace, so the idle sweeper may evict it.
      let sweep ← Beam.dedicatedTask <| client.state.evictIdleWorkspaces 1
      let evicted ← awaitTask "eviction during a held admission, which must not hold the runtime lock" sweep
        (unblock := release.resolve ())
      require s!"the sweep evicts both idle workspaces, not {evicted}" (evicted == 2)
      syncOk rootA 10
      release.resolve ()
      IO.ofExcept stalled.get
    finally
      release.resolve ()
      discard <| IO.wait stalled
    let error ← expectRpcErrorCode "recreated workspace rejects old admission" (-32600) staleResponse
    let message ← IO.ofExcept <| (error.getObjValAs? String "message").mapError IO.userError
    require "stale admission must explain replacement" (message.contains "replaced")
    require "eviction and recreation resolve once and never admit the old instance"
      ((← counts.atomically get) == (3, 4))
    let discoveryAfter ← client.request "discovery after recreate" 11 "tools/list"
    let discoveryAfterResult ← requireObjVal "discovery after recreate" "result" discoveryAfter
    let discoveryAfterTools ← requireObjVal "discovery after recreate" "tools" discoveryAfterResult
    require "discovery after recreate returns tools"
      (!(← requireJsonArray "discovery after recreate tools" discoveryAfterTools).isEmpty)
    let dropA ← client.request "drop A" 12 "tools/call" <|
      some <| Client.toolParams "lean_drop_workspace" <| withWorkspace rootA (Json.mkObj [])
    let dropAResult ← requireObjVal "drop A" "result" dropA
    requireJsonBool "drop A" "isError" false dropAResult
    let dropAText ← toolText "drop A" dropAResult
    requireHeader "drop A" dropAText ["dropped: true"]
    require "drop and discovery must not resolve or admit" ((← counts.atomically get) == (3, 4))

@[beam_case inprocess "mcp.dispatch.document-admission"]
def checkDocumentAdmission : IO Unit := withScratchDir fun base => do
  let root := base / "workspace"
  let outside := base / "Other.lean"
  IO.FS.createDirAll root
  IO.FS.writeFile (root / "lean-toolchain") "fixture\n"
  IO.FS.writeFile outside "def outsideFixture := 1\n"
  -- Both paths are children of the absolute owned scratch root; their expected spelling is
  -- known from fixture construction, independently of the product canonicalizer.
  let opts : Beam.Mcp.Server.Options := {
    resolveRuntime := fun _ _ => pure <| .ok {
      command := (root / "must-not-start").toString
      plugin := root / "must-not-load"
      daemonBin := root / "must-not-run-helper"
      toolchain := "admission fixture", identity := ⟨root, "admission fixture"⟩
    }
    admitRuntime := fun _ _ _ => pure (.ok ())
  }
  withClient opts fun client => do
    client.handshake
    let badInput ← client.request
      "malformed tool input" 2 "tools/call" <| some <| Client.toolParams "lean_sync"
        (withWorkspace root (Json.mkObj []))
    discard <| expectToolErrorCode "malformed tool input" "invalidInput" badInput

    let outsideResponse ← client.request
      "canonical out-of-root document" 3 "tools/call" <| some <| Client.toolParams "lean_sync" <|
        withWorkspace root <| Json.mkObj [("path", toJson outside.toString)]
    let outsideError ← expectToolErrorCode "canonical out-of-root document" "invalidParams" outsideResponse
    requireHeader "canonical out-of-root document" outsideError
      [s!"message: document '{outside}' resolves outside workspace root '{root}'; select a workspace containing the document"]

    let some runtime ← Beam.Mcp.Server.Internal.serverRuntime? client.state
      | throw <| IO.userError "expected MCP runtime to inspect the no-backend receipt"
    let statsResp ← runtime.dispatchRequest Beam.Broker.Request.stats
    let statsPayload ← match statsResp with
      | .successResult payload .. => pure payload
      | .errorResult failure => throw <| IO.userError failure.error.message
    let workspaceId := (Beam.Workspace.Descriptor.ofRoot root).cacheKey
    let workspaces ← requireObjVal "document admission stats" "workspaces" statsPayload
    let stats ← requireObjVal "document admission stats" workspaceId workspaces
    let session ← requireObjVal "document admission stats" "session" stats
    requireJsonBool "document admission session" "active" false session
    let metrics ← requireObjVal "document admission stats" "metrics" stats
    require "MCP input rejection starts no backend session"
      ((← IO.ofExcept <| metrics.getObjValAs? Nat "sessionStarts") == 0)

@[beam_case inprocess "mcp.dispatch.idempotent-lifecycle" needs "lean-worker"]
def checkIdempotentLifecycleTools : IO Unit := withScratchProject "idempotent-lifecycle" fun root => do
  copySaveProjectFixture root
  let opts ← mcpOptionsWithPlugin
  withClient opts fun client => do
    client.handshake
    let uncachedDrop ← client.request "drop workspace before runtime creation" 10
      "tools/call" <| some <| Client.toolParams "lean_drop_workspace" (withWorkspace root (Json.mkObj []))
    let uncachedResult ← requireObjVal "uncached drop" "result" uncachedDrop
    requireJsonBool "uncached drop" "isError" false uncachedResult
    let uncachedText ← toolText "uncached drop" uncachedResult
    requireHeader "uncached drop" uncachedText ["dropped: false"]
    requireHeader "uncached drop" uncachedText ["reason: notFound"]
    require "uncached drop does not create a runtime"
      (← Beam.Mcp.Server.Internal.serverRuntime? client.state).isNone

    let syncResp ← callLeanSync client root 2 "SaveSmoke/B.lean"
    let syncResult ← requireObjVal "lifecycle lean_sync response" "result" syncResp
    requireJsonBool "lifecycle lean_sync result" "isError" false syncResult
    let canonicalRoot ← Beam.resolveExistingPath root
    let workspaceId := (Beam.Workspace.Descriptor.ofRoot canonicalRoot).cacheKey
    let some runtime ← Beam.Mcp.Server.Internal.serverRuntime? client.state
      | throw <| IO.userError "expected active runtime after sync"
    require "lifecycle runtime tracks synced workspace"
      ((← runtime.workspaceRoot? workspaceId) == some canonicalRoot)

    for (id, label, closed) in #[(4, "first", true), (5, "repeated", false)] do
      let closeResp ← client.request
        s!"{label} lean close" id "tools/call" <| some <| Client.toolParams "lean_close" <|
          withWorkspace root <| Json.mkObj [
            ("path", toJson "SaveSmoke/B.lean")
          ]
      let closeResult ← requireObjVal s!"{label} lean_close response" "result" closeResp
      requireJsonBool s!"{label} lean_close result" "isError" false closeResult
      let closeText ← toolText s!"{label} lean_close result" closeResult
      requireHeader s!"{label} lean_close result" closeText [s!"closed: {closed}"]

    let firstDropResp ← client.request
      "first lean drop workspace" 6 "tools/call" <|
        some <| Client.toolParams "lean_drop_workspace" <| withWorkspace root (Json.mkObj [])
    let firstDropResult ← requireObjVal "first lean_drop_workspace response" "result" firstDropResp
    requireJsonBool "first lean_drop_workspace result" "isError" false firstDropResult
    let firstDropText ← toolText "first lean_drop_workspace result" firstDropResult
    requireHeader "first lean_drop_workspace result" firstDropText ["dropped: true"]
    requireNoHeader "first lean_drop_workspace result" firstDropText "invalidated_handles"
    require "lifecycle runtime removed dropped workspace"
      ((← runtime.workspaceRoot? workspaceId).isNone)

    let repeatedDropResp ← client.request
      "repeated lean drop workspace" 8 "tools/call" <|
        some <| Client.toolParams "lean_drop_workspace" <| withWorkspace root (Json.mkObj [])
    let repeatedDropResult ←
      requireObjVal "repeated lean_drop_workspace response" "result" repeatedDropResp
    requireJsonBool "repeated lean_drop_workspace result" "isError" false repeatedDropResult
    let repeatedDropText ←
      toolText "repeated lean_drop_workspace result" repeatedDropResult
    requireHeader "repeated lean_drop_workspace result" repeatedDropText ["dropped: false"]
    requireNoHeader "repeated lean_drop_workspace result" repeatedDropText "invalidated_handles"
    requireHeader "repeated lean_drop_workspace result" repeatedDropText ["reason: notFound"]

    client.state.closeRuntime
    requireLegacyRuntimeActive client "MCP runtime close should clear ServerState ownership" 9 false

@[beam_case inprocess "mcp.dispatch.diagnostic-logs" needs "lean-worker"
    bug "T1-5 N2" "expected warning/warning diagnostic log for SaveSmoke/B.lean" in windows]
def checkDiagnosticLogForwarding : IO Unit := withScratchProject "diagnostic-log" fun root => do
  copySaveProjectFixture root
  let opts ← mcpOptionsWithPlugin
  withClient opts fun client => do
    let seen ← IO.mkRef 0
    -- What the server has sent since the last call of `recent`.
    let recent : IO (Array Json) := do
      let notifications ← client.notifications
      pure <| notifications.extract (← seen.modifyGet fun start => (start, notifications.size))
    client.handshake

    let warningLevel ← client.request
      "set warning log level" 1 "logging/setLevel" <| some <| Json.mkObj [
        ("level", toJson "warning")
      ]
    discard <| requireObjVal "set warning log level" "result" warningLevel

    writeSaveWarningFile root "-- mcp diagnostic log default"
    let defaultSyncResp ← callLeanSync client root 2 "SaveSmoke/B.lean"
    let defaultSyncResult ← requireObjVal "default lean_sync response" "result" defaultSyncResp
    requireJsonBool "default lean_sync result" "isError" false defaultSyncResult
    let defaultText ← toolText "default lean_sync result" defaultSyncResult
    requireNoHeader "default lean_sync omits echoed workspace" defaultText "workspace"
    requireNoHeader "default lean_sync omits done progress" defaultText "progress"
    require "default lean_sync diagnostics omits [diagnostics] section"
      (!defaultText.contains "[diagnostics]")
    expectNoDiagnosticLog
      "default lean_sync with omitted diagnostics at warning log level"
      (← recent)
      "warning"
      "SaveSmoke/B.lean"

    discard recent
    writeSaveWarningFile root "-- mcp diagnostic log full"
    let syncResp ← callLeanSync client root 3 "SaveSmoke/B.lean"
      (diagnostics? := some .all)
    let syncResult ← requireObjVal "lean_sync response" "result" syncResp
    requireJsonBool "lean_sync result" "isError" false syncResult
    let syncText ← toolText "lean_sync result" syncResult
    require s!"expected lean_sync diagnostics=all to include warning diagnostics, got {syncText}"
      (syncText.contains "[diagnostics]" && syncText.contains ": warning")
    let warningLog ← requireDiagnosticLog (← recent) "warning" "warning" "SaveSmoke/B.lean"
    let params ← requireObjVal "warning log notification" "params" warningLog
    let data ← requireObjVal "warning log params" "data" params
    discard <| requireObjVal "warning log data" "range" data
    requireFieldAbsent "warning log data omits uri" "uri" data
    requireFieldAbsent "warning log data omits false completion_blocking" "completion_blocking" data
    requireFieldAbsent "warning log data omits save_blocking" "save_blocking" data
    let message ← IO.ofExcept <| data.getObjValAs? String "message"
    require "warning log should preserve diagnostic message" (!message.isEmpty)

    let errorLevel ← client.request "set error log level" 4
      "logging/setLevel" <| some <| Json.mkObj [
        ("level", toJson "error")
      ]
    discard <| requireObjVal "set error log level" "result" errorLevel
    discard recent
    writeSaveWarningFile root "-- mcp warning suppressed"
    let suppressedResp ← callLeanSync client root 5 "SaveSmoke/B.lean"
      (diagnostics? := some .all)
    let suppressedResult ← requireObjVal "suppressed lean_sync response" "result" suppressedResp
    requireJsonBool "suppressed lean_sync result" "isError" false suppressedResult
    let suppressedText ← toolText "suppressed lean_sync result" suppressedResult
    require "error log level leaves diagnostics=all in the tool result"
      (suppressedText.contains "[diagnostics]" && suppressedText.contains ": warning")
    expectNoDiagnosticLogs "warning-only after error log level" (← recent)

    let refreshResp ← client.request "lean sync refresh" 41
      "tools/call" <| some <| Client.toolParams "lean_sync" <|
        withWorkspace root <| Json.mkObj [
          ("path", toJson "SaveSmoke/B.lean"),
          ("refresh", toJson true),
          ("diagnostics", toJson "all")
        ]
    let refreshResult ← requireObjVal "lean_sync refresh response" "result" refreshResp
    requireJsonBool "lean_sync refresh result" "isError" false refreshResult
    let refreshText ← toolText "lean_sync refresh result" refreshResult
    requireVersionHeader "lean_sync refresh result" refreshText
    requireHeader "lean_sync refresh save_ready" refreshText ["save_ready: true"]
    requireNoHeader "lean_sync refresh omits echoed workspace" refreshText "workspace"

    let saveResp ← client.request "lean save" 42
      "tools/call" <| some <| Client.toolParams "lean_save" <|
        withWorkspace root <| Json.mkObj [
          ("path", toJson "SaveSmoke/B.lean")
        ]
    let saveResult ← requireObjVal "lean_save response" "result" saveResp
    requireJsonBool "lean_save result" "isError" false saveResult
    let savedText ← toolText "lean_save result" saveResult
    requireVersionHeader "lean_save result" savedText
    requireHeader "lean_save result save_ready" savedText ["save_ready: true"]
    requireNoHeader "lean_save omits echoed workspace" savedText "workspace"
    let closeResp ← client.request "lean close" 43
      "tools/call" <| some <| Client.toolParams "lean_close" <|
        withWorkspace root <| Json.mkObj [
          ("path", toJson "SaveSmoke/B.lean")
        ]
    let closeResult ← requireObjVal "lean_close response" "result" closeResp
    requireJsonBool "lean_close result" "isError" false closeResult
    let closeText ← toolText "lean_close result" closeResult
    requireHeader "lean_close result" closeText ["closed: true"]

    discard recent
    IO.FS.writeFile (root / "SaveSmoke" / "B.lean") "def bVal : Nat := \"broken\"\n"
    let errorResp ← callLeanSync client root 6 "SaveSmoke/B.lean"
    let errorResult ← requireObjVal "error lean_sync response" "result" errorResp
    requireJsonBool "error lean_sync result" "isError" false errorResult
    let errorLog ← requireDiagnosticLog (← recent) "error" "error" "SaveSmoke/B.lean"
    let errorParams ← requireObjVal "error log notification" "params" errorLog
    let errorData ← requireObjVal "error log params" "data" errorParams
    requireFieldAbsent "error log data omits false completion_blocking" "completion_blocking" errorData
    requireFieldAbsent "error log data" "save_blocking" errorData

/-- A scratch workspace whose runtime is `backend`, served to an initialized client. -/
private def withMemoryServer (name : String) (backend : BeamTest.Broker.Backend)
    (act : Client → System.FilePath → IO Unit)
    (statusDelayMs : Nat := 2000) : IO Unit := withScratchDir fun base => do
  let root := base / name
  IO.FS.createDirAll root
  IO.FS.writeFile (root / "lean-toolchain") "in-memory\n"
  IO.FS.writeFile (root / "Doc.lean") "-- the backend reports this document's diagnostics\n"
  let opts : Beam.Mcp.Server.Options := {
    resolveRuntime := fun _ _ => pure (.ok (BeamTest.Broker.Backend.description root))
    admitRuntime := fun _ _ _ => pure (.ok ())
    backend := { launch := backend.launch }
    statusDelayMs
  }
  withClient opts fun client => do
    client.handshake
    act client root

private def syncParams (root : System.FilePath) (arguments : List (String × Json) := [])
    (progressToken? : Option Json := none) : Json :=
  Client.toolParams "lean_sync"
    (withWorkspace root <| Json.mkObj ([("path", toJson "Doc.lean")] ++ arguments))
    (progressToken?.map fun token => Json.mkObj [("progressToken", token)])

private def withMethod (method : String) (notifications : Array Json) : Array Json :=
  notifications.filter (·.getObjValD "method" == toJson method)

/-- `compact` is presentation only. Dispatch must carry each call's choice to the renderer, and the
choice must not outlive its call. All three calls read the same accepted version. An in-memory
backend reports one multi-line diagnostic; exact rendering is `mcp.render.*`'s. -/
@[beam_case inprocess "mcp.dispatch.compact"]
def checkCompactDispatch : IO Unit := do
  let backend ← BeamTest.Broker.Backend.new (diagnostics := #[{
    range := ⟨⟨0, 0⟩, ⟨0, 6⟩⟩, severity? := some .information, message := "first\n\nsecond\n  third" }])
  withMemoryServer "compact-dispatch" backend fun client root => do
    let header := "v1\nsave_ready: true\ncounts: 1 info\n\n[diagnostics]\n1:0-1:6: information\n"
    let full := header ++ "  first\n\n  second\n    third"
    let elided := header ++ "  first (2 more lines)"
    for (id, compact?, expected) in [(2, some true, elided), (3, none, full), (4, some false, full)] do
      let label := s!"lean_sync compact={compact?}"
      let arguments := [("diagnostics", toJson "all")] ++ (compact?.map fun c => [("compact", toJson c)]).getD []
      let response ← client.request label id "tools/call" <|
        some <| syncParams root arguments
      let result ← requireObjVal s!"{label} response" "result" response
      requireJsonBool label "isError" false result
      let text ← toolText label result
      require s!"{label}:\n--- actual ---\n{text}\n--- expected ---\n{expected}\n---" (text == expected)

/-- Progress notifications belong to the call that asked for them: none without a token, and none
for `beam_version`, which has nothing to report; with one, each carries it with increasing `progress`. Their order against the response is the output
writer's (`mcp.output.notification-budgets`). -/
@[beam_case inprocess "mcp.dispatch.progress"]
def checkProgressDispatch : IO Unit := do
  withMemoryServer "progress" (← BeamTest.Broker.Backend.new) fun client root => do
    let sync (id : Nat) (token? : Option Json) := do
      let response ← client.request s!"sync {id}" id "tools/call" <|
        some <| syncParams root (progressToken? := token?)
      let result ← requireObjVal s!"sync {id} response" "result" response
      requireJsonBool s!"sync {id}" "isError" false result
    sync 2 none
    let versionCall := Client.toolParams "beam_version" (meta? := some (Json.mkObj [("progressToken", toJson "v")]))
    discard <| client.request "beam_version" 5 "tools/call" (some versionCall)
    let untokened := withMethod "notifications/progress" (← client.notifications)
    require s!"no progress was due: {untokened.map (·.compress)}" untokened.isEmpty
    sync 3 (some (toJson "sync-progress"))
    let progress := withMethod "notifications/progress" (← client.notifications)
    require "a call with a token got no progress" (!progress.isEmpty)
    let params := progress.map (·.getObjValD "params")
    require s!"progress names another token: {progress.map (·.compress)}"
      (params.all (·.getObjValD "progressToken" == toJson "sync-progress"))
    let values := params.filterMap fun p => (p.getObjValAs? Nat "progress").toOption
    require s!"progress values are not increasing: {progress.map (·.compress)}"
      (values.size == params.size && (values.zip (values.extract 1 values.size)).all fun (a, b) => a < b)

/-- A call without a progress token that is still running after the status delay gets exactly one
`beam.status` notice, naming the call; finishing does not add another. -/
@[beam_case inprocess "mcp.dispatch.status-notice"]
def checkStatusNotice : IO Unit := do
  let hold ← IO.Promise.new
  let backend ← BeamTest.Broker.Backend.new (barrierHold := some hold)
  withMemoryServer "status" backend (statusDelayMs := 0) fun client root => do
    let notices : IO (Array Json) := do
      return (withMethod "notifications/message" (← client.notifications)).filter
        fun n => (n.getObjValD "params").getObjValD "logger" == toJson "beam.status"
    let call ← Beam.dedicatedTask <|
      client.request "held sync" 2 "tools/call" <|
        some <| syncParams root
    try
      let deadline := (← IO.monoMsNow) + 20000
      while (← notices).isEmpty do
        require "a held call got no status notice" ((← IO.monoMsNow) < deadline)
        IO.sleep 10
    finally
      hold.resolve ()
    let response ← IO.ofExcept call.get
    requireJsonBool "held sync" "isError" false (← requireObjVal "held sync response" "result" response)
    let sentNotices ← notices
    require s!"expected one status notice: {sentNotices.map (·.compress)}" (sentNotices.size == 1)
    let status := sentNotices[0]! |>.getObjValD "params" |>.getObjValD "data"
    require s!"the notice names the running call: {status.compress}"
      (status.getObjValD "requestId" == toJson 2 && status.getObjValD "tool" == toJson "lean_sync" &&
        status.getObjValD "state" == toJson "running")

@[beam_case inprocess "mcp.dispatch.eviction" needs "lean-worker"]
def checkEvictionPolicy : IO Unit := do
  -- One scratch owns both independent projects, so no partial acquisition can leak A.
  withScratchDir fun base => do
    let rootA := base / "evict-a"
    let rootB := base / "evict-b"
    copySaveProjectFixture rootA
    copySaveProjectFixture rootB
    let baseOpts ← mcpOptionsWithPlugin
    let opts : Beam.Mcp.Server.Options := {
      baseOpts with
      eviction := {
        workspaceIdleTimeoutSec := 0
        maxWorkspaces := 1
        maxOpenDocs := 1
      }
    }
    withClient opts fun client => do
  
      client.handshake
      -- 1. Open-doc LRU cap (maxOpenDocs = 1): syncing A then B in rootA evicts A.
      let syncA ← callLeanSync client rootA 10 "SaveSmoke/A.lean"
      requireJsonBool "evict test sync A" "isError" false (← requireObjVal "syncA" "result" syncA)
      let syncB ← callLeanSync client rootA 11 "SaveSmoke/B.lean"
      requireJsonBool "evict test sync B" "isError" false (← requireObjVal "syncB" "result" syncB)

      let closeA ← client.request "close evicted A" 12
        "tools/call" <| some <| Client.toolParams "lean_close" <|
          withWorkspace rootA <| Json.mkObj [("path", toJson "SaveSmoke/A.lean")]
      let closeAText ← toolText "close evicted A" (← requireObjVal "closeA" "result" closeA)
      requireHeader "A was already LRU-evicted by maxOpenDocs=1" closeAText ["closed: false"]

      let closeB ← client.request "close live B" 13
        "tools/call" <| some <| Client.toolParams "lean_close" <|
          withWorkspace rootA <| Json.mkObj [("path", toJson "SaveSmoke/B.lean")]
      let closeBText ← toolText "close live B" (← requireObjVal "closeB" "result" closeB)
      requireHeader "B remained open under maxOpenDocs=1" closeBText ["closed: true"]

      -- 2. Workspace LRU cap (maxWorkspaces = 1): syncing rootB evicts idle rootA.
      let syncRootB ← callLeanSync client rootB 14 "SaveSmoke/A.lean"
      requireJsonBool "evict test sync rootB" "isError" false (← requireObjVal "syncRootB" "result" syncRootB)

      let dropA ← client.request "drop evicted rootA" 15
        "tools/call" <| some <| Client.toolParams "lean_drop_workspace" <| withWorkspace rootA (Json.mkObj [])
      let dropAText ← toolText "drop evicted rootA" (← requireObjVal "dropA" "result" dropA)
      requireHeader "rootA was already LRU-evicted by maxWorkspaces=1" dropAText ["dropped: false"]

      -- 3. Idle workspace TTL sweeper evicts idle rootB.
      let evictedCount ← client.state.evictIdleWorkspaces 1
      require s!"idle sweeper should evict rootB (evicted={evictedCount})" (evictedCount == 1)

      let dropB ← client.request "drop idle-evicted rootB" 16
        "tools/call" <| some <| Client.toolParams "lean_drop_workspace" <| withWorkspace rootB (Json.mkObj [])
      let dropBText ← toolText "drop idle-evicted rootB" (← requireObjVal "dropB" "result" dropB)
      requireHeader "rootB was already evicted by idle sweeper" dropBText ["dropped: false"]

end BeamTest.Mcp.DispatchTest
