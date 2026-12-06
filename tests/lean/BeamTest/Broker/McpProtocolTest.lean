/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import Beam.Mcp.Server
import Beam.Mcp.Options
import Beam.Mcp.Stdio
import BeamTest.Broker.McpDropFailureTest
import BeamTest.Broker.McpOutputTest
import BeamTest.Broker.McpRuntimeLifetimeTest
import BeamTest.Broker.JsonAssert
import BeamTest.Broker.TestUtil
import BeamTest.TestHarness

open Lean Lean.Json
open BeamTest.Broker.JsonAssert
open BeamTest.Broker.TestUtil

namespace BeamTest.Broker.McpProtocolTest

private def checkJsonHelpers : IO Unit := do
  require "strip LF" (Beam.Mcp.Stdio.stripLineEnding "json\n" == "json")
  require "strip CRLF" (Beam.Mcp.Stdio.stripLineEnding "json\r\n" == "json")
  require "strip CR" (Beam.Mcp.Stdio.stripLineEnding "json\r" == "json")
  require "leave interior CR" (Beam.Mcp.Stdio.stripLineEnding "j\rson" == "j\rson")

  let withField := Json.mkObj [("name", toJson "fixture")]
  let decodedName ← expectOk "optional string field" <|
    Beam.Mcp.optionalField? (α := String) withField "name"
  require "optional string field decoded" (decodedName == some "fixture")

  let missingName ← expectOk "missing optional string field" <|
    Beam.Mcp.optionalField? (α := String) withField "missing"
  require "missing optional string field decodes as none" missingName.isNone

  discard <| expectOk "closed object fields" <|
    Beam.Mcp.requireOnlyFields "fixture" #["name"] withField
  match Beam.Mcp.requireOnlyFields "fixture" #["name"] <|
      Json.mkObj [("name", toJson "fixture"), ("extra", toJson true)] with
  | .ok _ => throw <| IO.userError "closed object accepted an undeclared field"
  | .error err =>
      require "closed object error identifies its undeclared field"
        (err.contains "undeclared fields" && err.contains "extra")

  match Beam.Mcp.optionalField? (α := String) (Json.mkObj [("name", toJson (1 : Nat))]) "name" with
  | .ok value =>
      throw <| IO.userError s!"invalid optional field decoded unexpectedly: {repr value}"
  | .error err =>
      require "invalid optional field names the field" (err.contains "name")

private def checkIncoming : IO Unit := do
  let reqJson := Json.mkObj [
    ("jsonrpc", toJson "2.0"),
    ("id", toJson (1 : Nat)),
    ("method", toJson "tools/list")
  ]
  match ← expectOk "decode request" <| Beam.Mcp.Incoming.fromJson? reqJson with
  | .request req =>
      require "decoded request method" (req.method == "tools/list")
  | .notification _ =>
      throw <| IO.userError "request decoded as notification"

  let notificationJson := Json.mkObj [
    ("jsonrpc", toJson "2.0"),
    ("method", toJson "notifications/initialized")
  ]
  match ← expectOk "decode notification" <| Beam.Mcp.Incoming.fromJson? notificationJson with
  | .notification notification =>
      require "decoded notification method" (notification.method == "notifications/initialized")
  | .request _ =>
      throw <| IO.userError "notification decoded as request"

  match Beam.Mcp.Incoming.fromJson? <| Json.mkObj [
    ("jsonrpc", toJson "2.0"),
    ("id", Json.null),
    ("method", toJson "tools/list")
  ] with
  | .ok _ =>
      throw <| IO.userError "null request id decoded successfully"
  | .error _ =>
      pure ()

  match Beam.Mcp.Incoming.fromJson? <| Json.mkObj [
      ("jsonrpc", toJson "2.0"),
      ("id", toJson "unsolicited-response"),
      ("result", Json.mkObj [("ok", toJson true)])
    ] with
  | .ok _ => throw <| IO.userError "unsolicited client response decoded successfully"
  | .error err =>
      require "client response rejection explains the accepted message kinds"
        (err.contains "request or notification")

  let stringId ← expectOk "decode string request id" <|
    Beam.Mcp.RequestId.fromJson? (toJson "1")
  let numberId ← expectOk "decode numeric request id" <|
    Beam.Mcp.RequestId.fromJson? (toJson (1 : Nat))
  let wholeDecimalId ← expectOk "decode integral decimal request id" <|
    Beam.Mcp.RequestId.fromJson? (Json.num { mantissa := 10, exponent := 1 })
  let zeroId ← expectOk "decode zero request id with a large decimal exponent" <|
    Beam.Mcp.RequestId.fromJson? (Json.num { mantissa := 0, exponent := 100000 })
  require "string and numeric request ids are distinct" (stringId != numberId)
  require "integral numeric request ids are canonical" (wholeDecimalId == numberId)
  require "integral numeric request ids retain their wire spelling"
    (wholeDecimalId.json == Json.num { mantissa := 10, exponent := 1 })
  require "zero request ids are canonical" (zeroId == (← expectOk "decode plain zero request id" <|
    Beam.Mcp.RequestId.fromJson? (toJson (0 : Nat))))
  let envelopeId? := Beam.Mcp.RequestId.fromEnvelope? <| Json.mkObj [
    ("id", Json.num { mantissa := 10, exponent := 1 }),
    ("unexpected", toJson true)
  ]
  require "request ids can be recovered from otherwise invalid envelopes"
    (envelopeId?.map Beam.Mcp.RequestId.json ==
      some (Json.num { mantissa := 10, exponent := 1 }))
  require "invalid envelope request ids are not recovered"
    ((Beam.Mcp.RequestId.fromEnvelope? <| Json.mkObj [("id", Json.null)]).isNone)
  require "missing envelope request ids are not recovered"
    ((Beam.Mcp.RequestId.fromEnvelope? <| Json.mkObj [("jsonrpc", toJson "2.0")]).isNone)
  let keyed :=
    ({} : Std.TreeMap Beam.Mcp.RequestId String)
      |>.insert stringId "string"
      |>.insert numberId "number"
      |>.insert wholeDecimalId "canonical number"
  require "request id map preserves string key" (keyed.get? stringId == some "string")
  require "request id map canonicalizes equivalent numeric keys"
    (keyed.get? numberId == some "canonical number")

  match Beam.Mcp.RequestId.fromJson? (Json.num { mantissa := 15, exponent := 1 }) with
  | .ok id =>
      throw <| IO.userError s!"fractional request id decoded unexpectedly: {id.json.compress}"
  | .error err =>
      require "fractional request id error should require an integer" (err.contains "integer")

  let cancelled ← expectOk "decode cancellation params" <|
    Beam.Mcp.parseCancelledParams <| some <| Json.mkObj [
      ("requestId", toJson "slow-request"),
      ("reason", toJson "client no longer needs the result"),
      ("_meta", Json.mkObj [("traceId", toJson "cancel-trace")])
    ]
  require "cancellation request id" (cancelled.requestId == .string "slow-request")
  require "cancellation reason" (cancelled.reason? == some "client no longer needs the result")

  for invalidResponse in #[
      Json.mkObj [
        ("jsonrpc", toJson "2.0"),
        ("id", toJson "invalid-response")
      ],
      Json.mkObj [
        ("jsonrpc", toJson "2.0"),
        ("id", toJson "invalid-response"),
        ("result", Json.mkObj []),
        ("error", Json.mkObj [])
      ]
    ] do
    match Beam.Mcp.Incoming.fromJson? invalidResponse with
    | .ok _ => throw <| IO.userError s!"invalid response decoded: {invalidResponse.compress}"
    | .error _ => pure ()

  for (label, ambiguous) in #[
      ("request with response result", Json.mkObj [
        ("jsonrpc", toJson "2.0"),
        ("id", toJson "mixed-request"),
        ("method", toJson "tools/list"),
        ("result", Json.mkObj [])
      ]),
      ("notification with response error", Json.mkObj [
        ("jsonrpc", toJson "2.0"),
        ("method", toJson "notifications/initialized"),
        ("error", Json.mkObj [])
      ]),
      ("response with request method", Json.mkObj [
        ("jsonrpc", toJson "2.0"),
        ("id", toJson "mixed-response"),
        ("method", toJson "tools/list"),
        ("result", Json.mkObj [])
      ]),
      ("request with undeclared envelope field", Json.mkObj [
        ("jsonrpc", toJson "2.0"),
        ("id", toJson "extra-request"),
        ("method", toJson "tools/list"),
        ("unexpected", toJson true)
      ])
    ] do
    match Beam.Mcp.Incoming.fromJson? ambiguous with
    | .ok _ => throw <| IO.userError s!"{label} decoded unexpectedly: {ambiguous.compress}"
    | .error err =>
        require s!"{label} should report a closed JSON-RPC envelope"
          (err.contains "undeclared fields")

  match Beam.Mcp.parseCancelledParams <| some <| Json.mkObj [
      ("requestId", toJson "slow-request"),
      ("workspace", Json.mkObj [])
    ] with
  | .ok _ => throw <| IO.userError "cancellation params accepted an unrelated workspace"
  | .error err => require "cancellation rejects undeclared fields" (err.contains "workspace")

private def checkVersionIdentityJson : IO Unit := do
  let current := Beam.Version.Identity.asJson {
    name := "identity-fixture"
    runtimeCurrent? := some true
  }
  requireJsonBool "runtime identity json" "runtime_current" true current
  let source := Beam.Version.Identity.asJson { name := "source-fixture" }
  requireFieldAbsent "source identity json" "runtime_current" source
  let invalid := Beam.Version.Identity.asJson {
    name := "invalid-installed-fixture"
    runtimeError? := some "invalid install manifest"
  }
  requireJsonString "invalid runtime identity json" "runtime_error" "invalid install manifest" invalid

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

private def checkWorkspaceRootValidation : IO Unit := withScratchDir fun fixtureRoot => do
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

private def expectResponse (label : String) (value : Option Json) : IO Json := do
  match value with
  | some json => pure json
  | none => throw <| IO.userError s!"{label}: expected JSON-RPC response"

private def rpcRequest (id : Nat) (method : String) (params? : Option Json := none) : Json :=
  Json.mkObj <|
    [
      ("jsonrpc", toJson "2.0"),
      ("id", toJson id),
      ("method", toJson method)
    ] ++
    match params? with
    | some params => [("params", params)]
    | none => []

private def rpcNotification (method : String) (params? : Option Json := none) : Json :=
  Json.mkObj <|
    [
      ("jsonrpc", toJson "2.0"),
      ("method", toJson method)
    ] ++
    match params? with
    | some params => [("params", params)]
    | none => []

private def withWorkspace (root : System.FilePath) (arguments : Json) : Json :=
  arguments.setObjVal! "workspace" (toJson <| Beam.Workspace.Descriptor.ofRoot root)

private def toolCallParams (name : String) (arguments : Json := Json.mkObj []) : Json :=
  Json.mkObj [
    ("name", toJson name),
    ("arguments", arguments)
  ]

private def toolCallParamsWithProgress
    (name : String)
    (progressToken : Json)
    (arguments : Json := Json.mkObj []) : Json :=
  Json.mkObj [
    ("name", toJson name),
    ("arguments", arguments),
    ("_meta", Json.mkObj [
      ("progressToken", progressToken)
    ])
  ]

private def checkProgressProtocol : IO Unit := do
  let stringToken := Json.str "sync-token"
  let stringParams ← expectOk "decode string progressToken" <|
    Beam.Mcp.parseCallToolParams <| some <|
      toolCallParamsWithProgress "lean_sync" stringToken <|
        Json.mkObj [("path", toJson "Demo.lean")]
  require "string progressToken should decode" (stringParams.progressToken? == some stringToken)

  let numberToken := toJson (7 : Nat)
  let numberParams ← expectOk "decode numeric progressToken" <|
    Beam.Mcp.parseCallToolParams <| some <|
      toolCallParamsWithProgress "lean_sync" numberToken <|
        Json.mkObj [("path", toJson "Demo.lean")]
  require "numeric progressToken should decode" (numberParams.progressToken? == some numberToken)

  match Beam.Mcp.parseCallToolParams <| some <| Json.mkObj [
      ("name", toJson "lean_sync"),
      ("arguments", Json.mkObj [("path", toJson "Demo.lean")]),
      ("workspace", Json.mkObj [])
    ] with
  | .ok _ => throw <| IO.userError "tools/call accepted an undeclared outer workspace field"
  | .error err =>
      require "tools/call rejects undeclared outer fields"
        (err.contains "undeclared fields" && err.contains "workspace")

  match Beam.Mcp.parseCallToolParams <| some <|
      toolCallParamsWithProgress "lean_sync" (toJson true) <|
        Json.mkObj [("path", toJson "Demo.lean")] with
  | .ok params =>
      throw <| IO.userError s!"invalid progressToken decoded unexpectedly: {(toJson params.progressToken?).compress}"
  | .error err =>
      require "invalid progressToken error should name progressToken" (err.contains "progressToken")

  let decimalToken := Json.num { mantissa := 15, exponent := 1 }
  let decimalParams ← expectOk "decode decimal progressToken" <|
    Beam.Mcp.parseCallToolParams <| some <|
      toolCallParamsWithProgress "lean_sync" decimalToken <|
        Json.mkObj [("path", toJson "Demo.lean")]
  require "decimal progressToken is preserved" (decimalParams.progressToken? == some decimalToken)

  let notification := Beam.Mcp.progressNotification stringToken 3 (some "syncing") (some 8)
  requireJsonString "progress notification" "method" "notifications/progress" notification
  let params ← requireObjVal "progress notification" "params" notification
  requireJsonString "progress notification params" "progressToken" "sync-token" params
  requireJsonInt "progress notification params" "progress" 3 params
  requireJsonInt "progress notification params" "total" 8 params
  requireJsonString "progress notification params" "message" "syncing" params

  let setupDiagnostic : Beam.Broker.StreamDiagnostic := {
    path := "Demo.lean"
    uri := "file:///workspace/Demo.lean"
    severity? := some .information
    range := {
      start := { line := 0, character := 0 }
      «end» := { line := 1, character := 0 }
    }
    message := "✔ [1/2] Building Demo.Dependency (12s)\n"
  }
  let setupMessage ←
    match Beam.Mcp.Server.Internal.projectStreamDiagnostic
        (.leanOperation .sync) (some "Demo.lean") setupDiagnostic with
    | .setupStatus message => pure message
    | .diagnostic =>
        throw <| IO.userError "Lake setup diagnostic projected as an ordinary MCP diagnostic"
  require "setup status message is normalized and contextual"
    (setupMessage ==
      "lean_sync on Demo.lean: preparing Lean dependencies — ✔ [1/2] Building Demo.Dependency (12s)")
  require "ordinary information diagnostic stays diagnostic" <|
    Beam.Mcp.Server.Internal.projectStreamDiagnostic
      (.leanOperation .sync) (some "Demo.lean")
        { setupDiagnostic with message := "ordinary Lean information" } ==
        .diagnostic

  let statusNotification := Beam.Mcp.toolStatusNotification {
    requestId := ← IO.ofExcept <| Beam.Mcp.RequestId.fromJson? (toJson (42 : Nat))
    tool := "lean_sync"
    state := .preparingDependencies
    message := setupMessage
    path? := some "Demo.lean"
    progressHint? := some "Pass tools/call params._meta.progressToken."
  }
  requireJsonString "status notification" "method" "notifications/message" statusNotification
  let statusParams ← requireObjVal "status notification" "params" statusNotification
  requireJsonString "status notification params" "level" "notice" statusParams
  requireJsonString "status notification params" "logger" "beam.status" statusParams
  let statusData ← requireObjVal "status notification params" "data" statusParams
  requireJsonInt "status notification data" "requestId" 42 statusData
  for source in ["\"request-α\"", "42", "42.0", "4.2e1", "-7"] do
    let wire ← IO.ofExcept <| Json.parse source
    let id ← IO.ofExcept <| Beam.Mcp.RequestId.fromJson? wire
    let status : Beam.Mcp.ToolStatus := {
      requestId := id, tool := "lean_sync", state := .running, message := "running" }
    let actual ← requireObjVal "typed status id" "requestId" (toJson status)
    require s!"status preserves original request id {source}" (actual.compress == wire.compress)
  requireJsonString "status notification data" "tool" "lean_sync" statusData
  requireJsonString "status notification data" "state" "preparing_dependencies" statusData
  requireJsonString "status notification data" "message"
    setupMessage statusData
  requireJsonString "status notification data" "path" "Demo.lean" statusData
  requireJsonString "status notification data" "progressHint"
    "Pass tools/call params._meta.progressToken." statusData

private def handleRpcRequest
    (state : Beam.Mcp.Server.ServerState)
    (opts : Beam.Mcp.Server.Options)
    (label : String)
    (id : Nat)
    (method : String)
    (params? : Option Json := none) : IO Json := do
  expectResponse label =<<
    Beam.Mcp.Server.handleJson state opts (rpcRequest id method params?)

private def handleRpcRequestWithNotifications
    (state : Beam.Mcp.Server.ServerState)
    (opts : Beam.Mcp.Server.Options)
    (notifications : Beam.Mcp.Server.NotificationSink)
    (label : String)
    (id : Nat)
    (method : String)
    (params? : Option Json := none) : IO Json := do
  expectResponse label =<<
    Beam.Mcp.Server.handleJson state opts (rpcRequest id method params?) notifications

private def modernParams : Json :=
  Json.mkObj [("_meta", Json.mkObj [
    ("io.modelcontextprotocol/protocolVersion", toJson Beam.Mcp.protocolVersion),
    ("io.modelcontextprotocol/clientCapabilities", Json.mkObj [])
  ])]

private def legacyInitializeParams : Json :=
  Json.mkObj [
    ("protocolVersion", toJson Beam.Mcp.legacyProtocolVersion),
    ("capabilities", Json.mkObj []),
    ("clientInfo", Json.mkObj [
      ("name", toJson "beam-mcp-protocol-test"),
      ("version", toJson "0")
    ])
  ]

private def expectRpcErrorCode (label : String) (expected : Int) (resp : Json) : IO Json := do
  let err ← requireObjVal label "error" resp
  requireJsonInt label "code" expected err
  pure err

private def parseMcpTextHeaderJson (text : String) : Json := Id.run do
  let mut fields : List (String × Json) := []
  let lines := text.splitOn "\n"
  let mut inHeader := true
  for line in lines do
    if line.isEmpty then
      inHeader := false
    else if inHeader then
      if line.startsWith "v" && (line.drop 1).toNat?.isSome then
        if let some v := (line.drop 1).toNat? then
          fields := fields ++ [("version", toJson v)]
      else
        match line.splitOn ": " with
        | k :: rest =>
            let v := String.intercalate ": " rest
            let key := if k == "error" then "code" else k
            let jsonVal : Json :=
              if v == "true" then toJson true
              else if v == "false" then toJson false
              else match v.toNat? with
                | some n => toJson n
                | none => toJson v
            fields := fields ++ [(key, jsonVal)]
        | [] => pure ()
  fields := fields ++ [("_raw", toJson text)]
  return Json.mkObj fields

private def requireToolPayload (label : String) (result : Json) : IO Json := do
  requireFieldAbsent label "structuredContent" result
  let content ← IO.ofExcept <| (result.getObjValAs? (Array Json) "content").mapError IO.userError
  require s!"{label}: expected single content block" (content.size == 1)
  let some first := content[0]? | throw <| IO.userError s!"{label}: missing content[0]"
  let text ← IO.ofExcept <| (first.getObjValAs? String "text").mapError IO.userError
  pure (parseMcpTextHeaderJson text)

private def expectToolErrorCode (label expectedCode : String) (resp : Json) : IO Json := do
  let result ← requireObjVal s!"{label} response" "result" resp
  requireJsonBool s!"{label} result" "isError" true result
  let structured ← requireToolPayload s!"{label} result" result
  requireJsonString s!"{label} structured error" "code" expectedCode structured
  pure structured

private def requireRuntimeActiveResult
    (label : String)
    (expected : Bool)
    (response : Json) : IO Unit := do
  let result ← requireObjVal s!"{label} response" "result" response
  requireJsonBool s!"{label} result" "isError" false result
  let structured ← requireToolPayload s!"{label} result" result
  requireJsonBool s!"{label} structured" "runtime_active" expected structured

private def requireLegacyRuntimeActive
    (state : Beam.Mcp.Server.ServerState)
    (opts : Beam.Mcp.Server.Options)
    (label : String)
    (id : Nat)
    (expected : Bool)
    (notifications : Beam.Mcp.Server.NotificationSink := {}) : IO Unit := do
  let response ← handleRpcRequestWithNotifications state opts notifications label id "tools/call" <|
    some <| toolCallParams "beam_version"
  requireRuntimeActiveResult label expected response

private def requireModernResultEnvelope (label : String) (result : Json) : IO Unit := do
  requireJsonString label "resultType" "complete" result
  let resultMeta ← requireObjVal label "_meta" result
  let serverInfo ← requireObjVal label "io.modelcontextprotocol/serverInfo" resultMeta
  requireJsonString label "name" Beam.Mcp.serverName serverInfo

private def checkLegacyInitializeArguments : Except String Unit := do
  for (label, params) in #[
      ("missing client info", json% {protocolVersion: "2025-11-25", capabilities: {}}),
      ("missing client version",
        json% {protocolVersion: "2025-11-25", capabilities: {}, clientInfo: {name: "fixture"}}),
      ("undeclared field", json% {protocolVersion: "2025-11-25", capabilities: {},
        clientInfo: {name: "fixture", version: "1"}, workspace: {}})] do
    BeamTest.Broker.JsonAssert.Pure.require s!"{label}: initialize arguments unexpectedly accepted"
      (!(Beam.Mcp.parseLegacyInitializeParams (some params)).isOk)

private def checkModernProtocol : IO Unit := do
  let state ← Beam.Mcp.Server.ServerState.create
  let opts : Beam.Mcp.Server.Options := {}

  let discoverResp ← handleRpcRequest state opts "modern discover" 100 "server/discover" <|
    some modernParams
  let discover ← requireObjVal "modern discover" "result" discoverResp
  requireModernResultEnvelope "modern discover" discover
  requireJsonInt "modern discover" "ttlMs" (Int.ofNat Beam.Mcp.publicCacheTtlMs) discover
  requireJsonString "modern discover" "cacheScope" "public" discover
  let runtime? ← Beam.Mcp.Server.Internal.serverRuntime? state
  require "server/discover succeeds without creating a runtime" runtime?.isNone
  match ← state.protocolState with
  | .undecided => pure ()
  | other => throw <| IO.userError s!"discover selected a protocol family: {repr other}"

  let listResp ← handleRpcRequest state opts "metadata-marked modern tools/list" 101 "tools/list" <|
    some modernParams
  let listResult ← requireObjVal "modern tools/list" "result" listResp
  requireModernResultEnvelope "modern tools/list" listResult
  requireJsonInt "modern tools/list" "ttlMs" (Int.ofNat Beam.Mcp.publicCacheTtlMs) listResult
  let modernToolsJson ← requireObjVal "modern tools/list" "tools" listResult
  let modernTools ← requireJsonArray "modern tools/list tools" modernToolsJson
  require "modern tools/list has a tool" (!modernTools.isEmpty)
  match ← state.protocolState with
  | .modern => pure ()
  | other => throw <| IO.userError s!"metadata-marked tools/list did not select modern state: {repr other}"
  let unknownNotification ← Beam.Mcp.Server.handleJson state opts (rpcNotification "notifications/example-unknown")
  require "unknown notification produces no reply" unknownNotification.isNone

private def checkServerBasics : IO Unit := do
  let state ← Beam.Mcp.Server.ServerState.create
  let opts : Beam.Mcp.Server.Options := {}

  let invalidInit ← handleRpcRequest state opts "initialize without params" 1 "initialize"
  discard <| expectRpcErrorCode "initialize without params" (-32602) invalidInit
  match ← state.protocolState with
  | .undecided => pure ()
  | other => throw <| IO.userError s!"invalid initialize selected a protocol family: {repr other}"

  let initResp ← handleRpcRequest state opts "legacy initialize" 2 "initialize" <| some <|
    legacyInitializeParams
  let initResult ← requireObjVal "legacy initialize" "result" initResp
  requireJsonString "legacy initialize" "protocolVersion" Beam.Mcp.legacyProtocolVersion initResult
  let serverInfo ← requireObjVal "legacy initialize" "serverInfo" initResult
  requireJsonString "legacy initialize serverInfo" "name" "lean-beam-mcp" serverInfo
  requireJsonString "legacy initialize serverInfo" "version" Beam.Version.projectVersion serverInfo
  let capabilities ← requireObjVal "legacy initialize" "capabilities" initResult
  discard <| IO.ofExcept (capabilities.getObjVal? "logging" >>= Json.getObj?)
  let toolsCapability ← requireObjVal "legacy initialize capabilities" "tools" capabilities
  requireJsonBool "legacy initialize tools capability" "listChanged" false toolsCapability
  match ← state.protocolState with
  | .legacy legacy =>
      require "legacy initialize awaits notifications/initialized"
        (legacy.phase == .awaitingInitialized)
  | other => throw <| IO.userError s!"initialize did not select legacy state: {repr other}"

  -- Dispatch must route tools/list through operation admission, which needs the readiness phase.
  let preReady ← handleRpcRequest state opts "tools/list before notifications/initialized" 7 "tools/list"
  let preReadyError ← expectRpcErrorCode "tools/list before notifications/initialized" (-32600) preReady
  requireJsonString "tools/list before notifications/initialized" "message"
    "notifications/initialized is required before MCP operation requests" preReadyError

  let initialized? ← Beam.Mcp.Server.handleJson state opts <|
    rpcNotification "notifications/initialized"
  require "initialized notification has no response" initialized?.isNone
  match ← state.protocolState with
  | .legacy legacy => require "initialized makes legacy ready" (legacy.phase == .ready)
  | other => throw <| IO.userError s!"initialized did not retain legacy state: {repr other}"

  let listResp ← handleRpcRequest state opts "legacy tools/list" 3 "tools/list"
  let listResult ← requireObjVal "legacy tools/list" "result" listResp
  let _ ← requireJsonArray "legacy tools/list tools" =<<
    requireObjVal "legacy tools/list" "tools" listResult

  let unknown ← handleRpcRequest state opts "unknown method" 4 "beam/unknown"
  discard <| expectRpcErrorCode "unknown method" (-32601) unknown
  let invalidParams ← handleRpcRequest state opts "invalid tools/list params" 5 "tools/list" <|
    some <| Json.mkObj [("unexpected", toJson true)]
  discard <| expectRpcErrorCode "invalid tools/list params" (-32602) invalidParams

  requireLegacyRuntimeActive state opts "discovery and version lookup must not start a runtime" 6 false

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

private def requireDiagnosticsArray (label : String) (structured : Json) : IO (Array Json) := do
  let diagnosticsJson ← requireObjVal label "diagnostics" structured
  let itemsJson ← requireObjVal label "items" diagnosticsJson
  match itemsJson with
  | Json.arr diagnostics => pure diagnostics
  | other =>
      throw <| IO.userError s!"expected {label} diagnostics.items array, got {other.compress}"

private def requireNoDiagnosticSeverity
    (label : String)
    (diagnostics : Array Json)
    (severity : String) : IO Unit := do
  if diagnostics.any (fun diagnostic =>
      (diagnostic.getObjValAs? String "severity").toOption == some severity) then
    throw <| IO.userError
      s!"expected {label} to omit {severity} diagnostics, got {(toJson diagnostics).compress}"

private def requireDiagnosticSeverityForPath
    (label : String)
    (diagnostics : Array Json)
    (severity path : String) : IO Unit := do
  unless diagnostics.any (fun diagnostic =>
      (diagnostic.getObjValAs? String "path").toOption == some path &&
        (diagnostic.getObjValAs? String "severity").toOption == some severity) do
    throw <| IO.userError
      s!"expected {label} {severity} diagnostic for {path}, got {(toJson diagnostics).compress}"

private def mcpOptionsWithPlugin : IO Beam.Mcp.Server.Options := do
  let plugin ← BeamTest.TestHarness.pluginPath
  let installation ← IO.currentDir
  pure {
    resolveRuntime := fun _ _ => do return .ok {
      command := "lean", plugin
      daemonBin := (← IO.appPath).parent.getD "." /
        (if System.Platform.isWindows then "beam-daemon-fixture.exe" else "beam-daemon-fixture")
      toolchain := "library fixture", identity := ⟨installation, "library fixture"⟩
    }
    admitRuntime := fun _ _ _ => pure (.ok ())
  }

private def initMcpSession
    (state : Beam.Mcp.Server.ServerState)
    (opts : Beam.Mcp.Server.Options)
    (notifications : Beam.Mcp.Server.NotificationSink) : IO Unit := do
  let _ ← handleRpcRequestWithNotifications state opts notifications "initialize" 1 "initialize" <| some <|
    legacyInitializeParams
  let initializedResp? ←
    Beam.Mcp.Server.handleJson state opts (rpcNotification "notifications/initialized") notifications
  require "initialized notification should not produce a response" initializedResp?.isNone

private def callLeanSync
    (state : Beam.Mcp.Server.ServerState)
    (opts : Beam.Mcp.Server.Options)
    (notifications : Beam.Mcp.Server.NotificationSink)
    (root : System.FilePath)
    (id : Nat)
    (path : String)
    (diagnostics? : Option Beam.Broker.DiagnosticScope := none) : IO Json := do
  let arguments := withWorkspace root <| Json.mkObj <|
    [("path", toJson path)] ++
    match diagnostics? with
    | some scope => [("diagnostics", toJson scope)]
    | none => []
  handleRpcRequestWithNotifications state opts notifications s!"lean_sync {path}" id "tools/call" <|
    some <| toolCallParams "lean_sync" arguments

private def checkRuntimeAdmissionPolicy : IO Unit := withScratchDir fun parent => do
  let state ← Beam.Mcp.Server.ServerState.create
  try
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
    let notifications : Beam.Mcp.Server.NotificationSink := {}
    initMcpSession state opts notifications
    let discovery ← handleRpcRequest state opts "discovery" 2 "tools/list"
    let discoveryResult ← requireObjVal "discovery" "result" discovery
    let discoveryTools ← requireObjVal "discovery" "tools" discoveryResult
    require "discovery returns tools without admission" (!(← requireJsonArray "discovery tools" discoveryTools).isEmpty)
    require "discovery must neither create nor admit a runtime" ((← counts.atomically get) == (0, 0))
    let syncOk := fun root id => do
      let response ← callLeanSync state opts notifications root id "SaveSmoke/B.lean"
      let result ← requireObjVal "admission sync" "result" response
      requireJsonBool "admission sync" "isError" false result
    syncOk rootA 3
    syncOk rootB 4
    require "each new workspace resolves once" ((← counts.atomically get) == (2, 0))
    let missingPolicy : Beam.Mcp.Server.Options := {
      opts with admitRuntime := ({} : Beam.Mcp.Server.Options).admitRuntime
    }
    let missing ← callLeanSync state missingPolicy notifications rootA 13 "SaveSmoke/B.lean"
    let missingError ← expectRpcErrorCode "reuse requires an explicit policy" (-32600) missing
    let missingMessage ← IO.ofExcept <| (missingError.getObjValAs? String "message").mapError IO.userError
    require "omitting admission must fail closed" (missingMessage.contains "policy is not configured")
    rejectA.atomically <| set true
    let rejected ← callLeanSync state opts notifications rootA 5 "SaveSmoke/B.lean"
    discard <| expectRpcErrorCode "rejected A" (-32600) rejected
    syncOk rootB 6
    rejectA.atomically <| set false
    syncOk rootA 7
    require "reuse admits without constructing another runtime" ((← counts.atomically get) == (2, 3))

    let entered : IO.Promise Unit ← IO.Promise.new
    let release : IO.Promise Unit ← IO.Promise.new
    gate.atomically <| set (some (entered, release))
    let stalled ← IO.asTask (prio := Task.Priority.dedicated) <|
      callLeanSync state opts notifications rootA 8 "SaveSmoke/B.lean"
    let staleResponse ← try
      let ready ← Beam.waitTaskWithTimeout entered.result? 10000
      require "admission did not rendezvous" ready.isSome
      let dropTask ← IO.asTask (prio := Task.Priority.dedicated) <|
        handleRpcRequest state opts "drop during admission" 9 "tools/call" <|
          some <| toolCallParams "lean_drop_workspace" <| withWorkspace rootA (Json.mkObj [])
      let dropped? ← Beam.waitTaskWithTimeout dropTask 5000
      if dropped?.isNone then
        release.resolve ()
        discard <| IO.wait stalled
        discard <| IO.wait dropTask
        throw <| IO.userError "external admission held the server-wide runtime mutex"
      let dropped ← IO.ofExcept dropTask.get
      let result ← requireObjVal "drop during admission" "result" dropped
      requireJsonBool "drop during admission result" "isError" false result
      let structured ← requireToolPayload "drop during admission result" result
      requireJsonBool "drop during admission" "dropped" true structured
      syncOk rootA 10
      release.resolve ()
      IO.ofExcept stalled.get
    finally
      release.resolve ()
      discard <| IO.wait stalled
    let error ← expectRpcErrorCode "recreated workspace rejects old admission" (-32600) staleResponse
    let message ← IO.ofExcept <| (error.getObjValAs? String "message").mapError IO.userError
    require "stale admission must explain replacement" (message.contains "replaced")
    require "drop/recreate resolves once and never admits the old instance"
      ((← counts.atomically get) == (3, 4))
    let discoveryAfter ← handleRpcRequest state opts "discovery after recreate" 11 "tools/list"
    let discoveryAfterResult ← requireObjVal "discovery after recreate" "result" discoveryAfter
    let discoveryAfterTools ← requireObjVal "discovery after recreate" "tools" discoveryAfterResult
    require "discovery after recreate returns tools"
      (!(← requireJsonArray "discovery after recreate tools" discoveryAfterTools).isEmpty)
    let dropB ← handleRpcRequest state opts "drop B" 12 "tools/call" <|
      some <| toolCallParams "lean_drop_workspace" <| withWorkspace rootB (Json.mkObj [])
    let dropBResult ← requireObjVal "drop B" "result" dropB
    requireJsonBool "drop B" "isError" false dropBResult
    let dropBPayload ← requireToolPayload "drop B" dropBResult
    requireJsonBool "drop B" "dropped" true dropBPayload
    require "drop and discovery must not resolve or admit" ((← counts.atomically get) == (3, 4))
  finally
    state.closeRuntime

private def checkDocumentAdmission : IO Unit := withScratchDir fun base => do
  let root := base / "workspace"
  let outside := base / "Other.lean"
  let state ← Beam.Mcp.Server.ServerState.create
  try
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
    let notifications : Beam.Mcp.Server.NotificationSink := { send := fun _ _ => pure () }
    initMcpSession state opts notifications

    let badInput ← handleRpcRequestWithNotifications state opts notifications
      "malformed tool input" 2 "tools/call" <| some <| toolCallParams "lean_sync"
        (withWorkspace root (Json.mkObj []))
    discard <| expectToolErrorCode "malformed tool input" "invalidInput" badInput

    let outsideResponse ← handleRpcRequestWithNotifications state opts notifications
      "canonical out-of-root document" 3 "tools/call" <| some <| toolCallParams "lean_sync" <|
        withWorkspace root <| Json.mkObj [("path", toJson outside.toString)]
    let outsideError ← expectToolErrorCode "canonical out-of-root document" "invalidParams" outsideResponse
    requireJsonString "canonical out-of-root document" "message"
      s!"document '{outside}' resolves outside workspace root '{root}'; select a workspace containing the document"
      outsideError

    let some runtime ← Beam.Mcp.Server.Internal.serverRuntime? state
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
  finally
    state.closeRuntime

private def checkIdempotentLifecycleTools : IO Unit := withScratchProject "idempotent-lifecycle" fun root => do
  let state ← Beam.Mcp.Server.ServerState.create
  try
    copySaveProjectFixture root
    let opts ← mcpOptionsWithPlugin
    let notifications : Beam.Mcp.Server.NotificationSink := {
      send := fun _ _ => pure ()
    }
    initMcpSession state opts notifications

    let uncachedDrop ← handleRpcRequest state opts "drop workspace before runtime creation" 10
      "tools/call" <| some <| toolCallParams "lean_drop_workspace" (withWorkspace root (Json.mkObj []))
    let uncachedResult ← requireObjVal "uncached drop" "result" uncachedDrop
    requireJsonBool "uncached drop" "isError" false uncachedResult
    let uncachedPayload ← requireToolPayload "uncached drop" uncachedResult
    requireJsonBool "uncached drop" "dropped" false uncachedPayload
    requireJsonString "uncached drop" "reason" "notFound" uncachedPayload
    require "uncached drop does not create a runtime"
      (← Beam.Mcp.Server.Internal.serverRuntime? state).isNone

    let syncResp ← callLeanSync state opts notifications root 2 "SaveSmoke/B.lean"
    let syncResult ← requireObjVal "lifecycle lean_sync response" "result" syncResp
    requireJsonBool "lifecycle lean_sync result" "isError" false syncResult
    let canonicalRoot ← Beam.resolveExistingPath root
    let workspaceId := (Beam.Workspace.Descriptor.ofRoot canonicalRoot).cacheKey
    let some runtime ← Beam.Mcp.Server.Internal.serverRuntime? state
      | throw <| IO.userError "expected active runtime after sync"
    require "lifecycle runtime tracks synced workspace"
      ((← runtime.workspaceRoot? workspaceId) == some canonicalRoot)

    for (id, label, closed) in #[(4, "first", true), (5, "repeated", false)] do
      let closeResp ← handleRpcRequestWithNotifications state opts notifications
        s!"{label} lean close" id "tools/call" <| some <| toolCallParams "lean_close" <|
          withWorkspace root <| Json.mkObj [
            ("path", toJson "SaveSmoke/B.lean")
          ]
      let closeResult ← requireObjVal s!"{label} lean_close response" "result" closeResp
      requireJsonBool s!"{label} lean_close result" "isError" false closeResult
      let closeStructured ← requireToolPayload s!"{label} lean_close result" closeResult
      requireJsonBool s!"{label} lean_close structured result" "closed" closed closeStructured

    let firstDropResp ← handleRpcRequestWithNotifications state opts notifications
      "first lean drop workspace" 6 "tools/call" <|
        some <| toolCallParams "lean_drop_workspace" <| withWorkspace root (Json.mkObj [])
    let firstDropResult ← requireObjVal "first lean_drop_workspace response" "result" firstDropResp
    requireJsonBool "first lean_drop_workspace result" "isError" false firstDropResult
    let firstDropStructured ← requireToolPayload "first lean_drop_workspace result" firstDropResult
    requireJsonBool "first lean_drop_workspace structured result" "dropped" true firstDropStructured
    requireFieldAbsent "first lean_drop_workspace omits invalidated_handles" "invalidated_handles"
      firstDropStructured
    require "lifecycle runtime removed dropped workspace"
      ((← runtime.workspaceRoot? workspaceId).isNone)

    let repeatedDropResp ← handleRpcRequestWithNotifications state opts notifications
      "repeated lean drop workspace" 8 "tools/call" <|
        some <| toolCallParams "lean_drop_workspace" <| withWorkspace root (Json.mkObj [])
    let repeatedDropResult ←
      requireObjVal "repeated lean_drop_workspace response" "result" repeatedDropResp
    requireJsonBool "repeated lean_drop_workspace result" "isError" false repeatedDropResult
    let repeatedDropStructured ←
      requireToolPayload "repeated lean_drop_workspace result" repeatedDropResult
    requireJsonBool "repeated lean_drop_workspace structured result" "dropped" false
      repeatedDropStructured
    requireFieldAbsent "repeated lean_drop_workspace omits invalidated_handles" "invalidated_handles"
      repeatedDropStructured
    requireJsonString "repeated lean_drop_workspace structured result" "reason" "notFound"
      repeatedDropStructured

    state.closeRuntime
    requireLegacyRuntimeActive state opts
      "MCP runtime close should clear ServerState ownership" 9 false notifications
    state.closeRuntime
  finally
    state.closeRuntime

private def checkDiagnosticLogForwarding : IO Unit := withScratchProject "diagnostic-log" fun root => do
  let state ← Beam.Mcp.Server.ServerState.create
  try
    copySaveProjectFixture root
    let opts ← mcpOptionsWithPlugin
    let notificationsRef ← IO.mkRef #[]
    let notifications : Beam.Mcp.Server.NotificationSink := {
      send := fun _ notification =>
        notificationsRef.modify fun seen => seen.push notification
    }
    initMcpSession state opts notifications

    let warningLevel ← handleRpcRequestWithNotifications state opts notifications
      "set warning log level" 1 "logging/setLevel" <| some <| Json.mkObj [
        ("level", toJson "warning")
      ]
    discard <| requireObjVal "set warning log level" "result" warningLevel

    writeSaveWarningFile root "-- mcp diagnostic log default"
    let defaultSyncResp ← callLeanSync state opts notifications root 2 "SaveSmoke/B.lean"
    let defaultSyncResult ← requireObjVal "default lean_sync response" "result" defaultSyncResp
    requireJsonBool "default lean_sync result" "isError" false defaultSyncResult
    let defaultStructured ← requireToolPayload "default lean_sync result" defaultSyncResult
    let defaultRaw ← IO.ofExcept <| defaultStructured.getObjValAs? String "_raw"
    requireFieldAbsent "default lean_sync omits echoed workspace" "workspace" defaultStructured
    requireFieldAbsent "default lean_sync omits done progress" "progress" defaultStructured
    require "default lean_sync diagnostics omits [diagnostics] section"
      (!defaultRaw.contains "[diagnostics]")
    expectNoDiagnosticLog
      "default lean_sync with omitted diagnostics at warning log level"
      (← notificationsRef.get)
      "warning"
      "SaveSmoke/B.lean"

    notificationsRef.set #[]
    writeSaveWarningFile root "-- mcp diagnostic log full"
    let syncResp ← callLeanSync state opts notifications root 3 "SaveSmoke/B.lean"
      (diagnostics? := some .all)
    let syncResult ← requireObjVal "lean_sync response" "result" syncResp
    requireJsonBool "lean_sync result" "isError" false syncResult
    let syncStructured ← requireToolPayload "lean_sync result" syncResult
    let syncRaw ← IO.ofExcept <| syncStructured.getObjValAs? String "_raw"
    require s!"expected lean_sync diagnostics=all to include warning diagnostics, got {syncRaw}"
      (syncRaw.contains "[diagnostics]" && syncRaw.contains ": warning")
    let warningLog ← requireDiagnosticLog (← notificationsRef.get) "warning" "warning" "SaveSmoke/B.lean"
    let params ← requireObjVal "warning log notification" "params" warningLog
    let data ← requireObjVal "warning log params" "data" params
    discard <| requireObjVal "warning log data" "range" data
    requireFieldAbsent "warning log data omits uri" "uri" data
    requireFieldAbsent "warning log data omits false completion_blocking" "completion_blocking" data
    requireFieldAbsent "warning log data omits save_blocking" "save_blocking" data
    let message ← IO.ofExcept <| data.getObjValAs? String "message"
    require "warning log should preserve diagnostic message" (!message.isEmpty)

    let errorLevel ← handleRpcRequestWithNotifications state opts notifications "set error log level" 4
      "logging/setLevel" <| some <| Json.mkObj [
        ("level", toJson "error")
      ]
    discard <| requireObjVal "set error log level" "result" errorLevel
    notificationsRef.set #[]
    writeSaveWarningFile root "-- mcp warning suppressed"
    let suppressedResp ← callLeanSync state opts notifications root 5 "SaveSmoke/B.lean"
      (diagnostics? := some .all)
    let suppressedResult ← requireObjVal "suppressed lean_sync response" "result" suppressedResp
    requireJsonBool "suppressed lean_sync result" "isError" false suppressedResult
    let suppressedStructured ← requireToolPayload "suppressed lean_sync result" suppressedResult
    let suppressedRaw ← IO.ofExcept <| suppressedStructured.getObjValAs? String "_raw"
    require "error log level leaves diagnostics=all in the tool result"
      (suppressedRaw.contains "[diagnostics]" && suppressedRaw.contains ": warning")
    expectNoDiagnosticLogs "warning-only after error log level" (← notificationsRef.get)

    let refreshResp ← handleRpcRequestWithNotifications state opts notifications "lean sync refresh" 41
      "tools/call" <| some <| toolCallParams "lean_sync" <|
        withWorkspace root <| Json.mkObj [
          ("path", toJson "SaveSmoke/B.lean"),
          ("refresh", toJson true),
          ("diagnostics", toJson "all")
        ]
    let refreshResult ← requireObjVal "lean_sync refresh response" "result" refreshResp
    requireJsonBool "lean_sync refresh result" "isError" false refreshResult
    let refreshStructured ← requireToolPayload "lean_sync refresh result" refreshResult
    discard <| IO.ofExcept <| refreshStructured.getObjValAs? Nat "version"
    requireJsonBool "lean_sync refresh save_ready" "save_ready" true refreshStructured
    requireFieldAbsent "lean_sync refresh omits echoed workspace" "workspace" refreshStructured

    let saveResp ← handleRpcRequestWithNotifications state opts notifications "lean save" 42
      "tools/call" <| some <| toolCallParams "lean_save" <|
        withWorkspace root <| Json.mkObj [
          ("path", toJson "SaveSmoke/B.lean")
        ]
    let saveResult ← requireObjVal "lean_save response" "result" saveResp
    requireJsonBool "lean_save result" "isError" false saveResult
    let saved ← requireToolPayload "lean_save result" saveResult
    discard <| IO.ofExcept <| saved.getObjValAs? Nat "version"
    requireJsonBool "lean_save result save_ready" "save_ready" true saved
    requireFieldAbsent "lean_save omits echoed workspace" "workspace" saved
    let closeResp ← handleRpcRequestWithNotifications state opts notifications "lean close" 43
      "tools/call" <| some <| toolCallParams "lean_close" <|
        withWorkspace root <| Json.mkObj [
          ("path", toJson "SaveSmoke/B.lean")
        ]
    let closeResult ← requireObjVal "lean_close response" "result" closeResp
    requireJsonBool "lean_close result" "isError" false closeResult
    let closeStructured ← requireToolPayload "lean_close result" closeResult
    requireJsonBool "lean_close structured result" "closed" true closeStructured

    notificationsRef.set #[]
    IO.FS.writeFile (root / "SaveSmoke" / "B.lean") "def bVal : Nat := \"broken\"\n"
    let errorResp ← callLeanSync state opts notifications root 6 "SaveSmoke/B.lean"
    let errorResult ← requireObjVal "error lean_sync response" "result" errorResp
    requireJsonBool "error lean_sync result" "isError" false errorResult
    let errorLog ← requireDiagnosticLog (← notificationsRef.get) "error" "error" "SaveSmoke/B.lean"
    let errorParams ← requireObjVal "error log notification" "params" errorLog
    let errorData ← requireObjVal "error log params" "data" errorParams
    requireFieldAbsent "error log data omits false completion_blocking" "completion_blocking" errorData
    requireFieldAbsent "error log data" "save_blocking" errorData
  finally
    state.closeRuntime

/-- `compact` is presentation only. Dispatch must carry each call's choice to the renderer, and the
choice must not outlive its call. All three calls read the same accepted version. -/
private def checkCompactDispatch : IO Unit := withScratchProject "compact-dispatch" fun root => do
  let state ← Beam.Mcp.Server.ServerState.create
  try
    copySaveProjectFixture root
    -- One information diagnostic whose message is exactly this text, at the `#print` keyword.
    IO.FS.writeFile (root / "CompactDiagnostic.lean") "#print \"first\\n\\nsecond\\n  third\"\n"
    let opts ← mcpOptionsWithPlugin
    let notifications : Beam.Mcp.Server.NotificationSink := { send := fun _ _ => pure () }
    initMcpSession state opts notifications
    let header := "v1\nsave_ready: true\ncounts: 1 info\n\n[diagnostics]\n1:0-1:6: information\n"
    let full := header ++ "  first\n\n  second\n    third"
    let elided := header ++ "  first (2 more lines)"
    for (id, compact?, expected) in [(2, some true, elided), (3, none, full), (4, some false, full)] do
      let label := s!"lean_sync compact={compact?}"
      let arguments := withWorkspace root <| Json.mkObj <|
        [("path", toJson "CompactDiagnostic.lean"), ("diagnostics", toJson "all")] ++
        (compact?.map fun compact => [("compact", toJson compact)]).getD []
      let response ← handleRpcRequestWithNotifications state opts notifications label id "tools/call" <|
        some <| toolCallParams "lean_sync" arguments
      let result ← requireObjVal s!"{label} response" "result" response
      requireJsonBool label "isError" false result
      let text ← IO.ofExcept <| (← requireToolPayload label result).getObjValAs? String "_raw"
      require s!"{label}:\n--- actual ---\n{text}\n--- expected ---\n{expected}\n---" (text == expected)
  finally
    state.closeRuntime

private def checkEvictionPolicy : IO Unit := do
  -- One scratch owns both independent projects, so no partial acquisition can leak A.
  withScratchDir fun base => do
    let rootA := base / "evict-a"
    let rootB := base / "evict-b"
    let state ← Beam.Mcp.Server.ServerState.create
    try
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
      let notifications : Beam.Mcp.Server.NotificationSink := { send := fun _ _ => pure () }
      initMcpSession state opts notifications

      -- 1. Open-doc LRU cap (maxOpenDocs = 1): syncing A then B in rootA evicts A.
      let syncA ← callLeanSync state opts notifications rootA 10 "SaveSmoke/A.lean"
      requireJsonBool "evict test sync A" "isError" false (← requireObjVal "syncA" "result" syncA)
      let syncB ← callLeanSync state opts notifications rootA 11 "SaveSmoke/B.lean"
      requireJsonBool "evict test sync B" "isError" false (← requireObjVal "syncB" "result" syncB)

      let closeA ← handleRpcRequestWithNotifications state opts notifications "close evicted A" 12
        "tools/call" <| some <| toolCallParams "lean_close" <|
          withWorkspace rootA <| Json.mkObj [("path", toJson "SaveSmoke/A.lean")]
      let closeAPayload ← requireToolPayload "close evicted A" (← requireObjVal "closeA" "result" closeA)
      requireJsonBool "A was already LRU-evicted by maxOpenDocs=1" "closed" false closeAPayload

      let closeB ← handleRpcRequestWithNotifications state opts notifications "close live B" 13
        "tools/call" <| some <| toolCallParams "lean_close" <|
          withWorkspace rootA <| Json.mkObj [("path", toJson "SaveSmoke/B.lean")]
      let closeBPayload ← requireToolPayload "close live B" (← requireObjVal "closeB" "result" closeB)
      requireJsonBool "B remained open under maxOpenDocs=1" "closed" true closeBPayload

      -- 1b. Versions stay unique to their text across eviction and close: identical text reopens at
      --     the same version, while changed text never reuses an earlier version.
      let syncVersion (label : String) (resp : Json) : IO Nat := do
        let result ← requireObjVal label "result" resp
        requireJsonBool label "isError" false result
        IO.ofExcept <| (← requireToolPayload label result).getObjValAs? Nat "version"
      let versionA ← syncVersion "syncA version" syncA
      let reopenedA ← syncVersion "reopen unchanged A" <|
        ← callLeanSync state opts notifications rootA 100 "SaveSmoke/A.lean"
      require s!"unchanged A reopens at version {versionA}, got {reopenedA}" (reopenedA == versionA)
      let pathA := rootA / "SaveSmoke" / "A.lean"
      IO.FS.writeFile pathA ((← IO.FS.readFile pathA) ++ "\n-- edited while closed\n")
      discard <| callLeanSync state opts notifications rootA 101 "SaveSmoke/B.lean"
      let editedA ← syncVersion "reopen edited A" <|
        ← callLeanSync state opts notifications rootA 102 "SaveSmoke/A.lean"
      require s!"edited A reopens above version {versionA}, got {editedA}" (editedA > versionA)
      let staleHover ← handleRpcRequestWithNotifications state opts notifications "stale version hover" 103
        "tools/call" <| some <| toolCallParams "lean_hover" <| withWorkspace rootA <| Json.mkObj [
          ("path", toJson "SaveSmoke/A.lean"), ("version", toJson versionA),
          ("line", toJson (1 : Nat)), ("character", toJson (0 : Nat))]
      discard <| expectToolErrorCode "a pre-eviction version is rejected for edited text"
        "contentModified" staleHover

      -- 2. Workspace LRU cap (maxWorkspaces = 1): syncing rootB evicts idle rootA.
      let syncRootB ← callLeanSync state opts notifications rootB 14 "SaveSmoke/A.lean"
      requireJsonBool "evict test sync rootB" "isError" false (← requireObjVal "syncRootB" "result" syncRootB)

      let dropA ← handleRpcRequestWithNotifications state opts notifications "drop evicted rootA" 15
        "tools/call" <| some <| toolCallParams "lean_drop_workspace" <| withWorkspace rootA (Json.mkObj [])
      let dropAPayload ← requireToolPayload "drop evicted rootA" (← requireObjVal "dropA" "result" dropA)
      requireJsonBool "rootA was already LRU-evicted by maxWorkspaces=1" "dropped" false dropAPayload

      -- 2b. Workspace eviction keeps the runtime's version floor for unchanged text.
      let afterWorkspaceEviction ← syncVersion "resync after workspace eviction" <|
        ← callLeanSync state opts notifications rootA 104 "SaveSmoke/A.lean"
      require s!"workspace eviction keeps version {editedA}, got {afterWorkspaceEviction}"
        (afterWorkspaceEviction == editedA)

      -- 3. Idle workspace TTL sweeper evicts idle rootB.
      let evictedCount ← state.evictIdleWorkspaces 1
      require s!"idle sweeper should evict rootB (evicted={evictedCount})" (evictedCount == 1)

      let dropB ← handleRpcRequestWithNotifications state opts notifications "drop idle-evicted rootB" 16
        "tools/call" <| some <| toolCallParams "lean_drop_workspace" <| withWorkspace rootB (Json.mkObj [])
      let dropBPayload ← requireToolPayload "drop idle-evicted rootB" (← requireObjVal "dropB" "result" dropB)
      requireJsonBool "rootB was already evicted by idle sweeper" "dropped" false dropBPayload
    finally
      state.closeRuntime

def main (args : List String) : IO Unit := do
  unless args.isEmpty do
    throw <| IO.userError s!"beam-mcp-protocol-test takes no arguments, got {repr args}"
  BeamTest.Broker.McpOutputTest.run
  BeamTest.Broker.McpRuntimeLifetimeTest.run
  checkJsonHelpers
  checkIncoming
  checkVersionIdentityJson
  checkWorkspaceRootValidation
  checkProgressProtocol
  IO.ofExcept checkLegacyInitializeArguments
  checkModernProtocol
  checkServerBasics
  checkRuntimeAdmissionPolicy
  checkDocumentAdmission
  checkIdempotentLifecycleTools
  BeamTest.Broker.McpDropFailureTest.run
  checkDiagnosticLogForwarding
  checkCompactDispatch
  checkEvictionPolicy

end BeamTest.Broker.McpProtocolTest

def main := BeamTest.Broker.McpProtocolTest.main
