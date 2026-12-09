/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import BeamTest.Case
import Beam.Mcp.Protocol
import Beam.Mcp.Stdio
import BeamTest.Assert

/-! Literal-input receipts for MCP JSON-RPC envelopes and method decoders. Errors Beam writes are
compared whole; errors that come from Lean's derived decoders are matched by their decisive part. -/

open Lean Lean.Json
open BeamTest.Assert.Pure

namespace BeamTest.Mcp.ProtocolDecodeTest

private def parse (label source : String) : Except String Json :=
  Json.parse source |>.mapError fun err => s!"{label}: invalid test JSON: {err}"

private def rejected (label : String) (result : Except String α) (fault : String) : Except String Unit := do
  match result with
  | .error message =>
      require s!"{label}: expected error mentioning {fault}, got {message}" (message.contains fault)
  | .ok _ => throw s!"{label}: invalid input was accepted"

private def rejectedExactly (label : String) (result : Except String α) (expected : String) : Except String Unit := do
  match result with
  | .error message => require s!"{label}: expected error {expected}, got {message}" (message == expected)
  | .ok _ => throw s!"{label}: invalid input was accepted"

private def request (label source : String) : Except String Beam.Mcp.Request := do
  let input ← parse label source
  match ← (Beam.Mcp.Incoming.fromJson? input).mapError fun err => s!"{label}: {err}" with
  | .request req => pure req
  | .notification _ => throw s!"{label}: request decoded as notification"

def jsonHelpers : Except String Unit := do
  for (label, source, expected) in [
      ("strip LF", "json\n", "json"),
      ("strip CRLF", "json\r\n", "json"),
      ("strip CR", "json\r", "json"),
      ("preserve interior CR", "j\rson", "j\rson"),
      ("preserve a complete EOF tail", "json", "json")] do
    require label (Beam.Mcp.Stdio.stripLineEnding source == expected)

  let object ← parse "optional field fixture" r#"{"name":"fixture"}"#
  let value ← (Beam.Mcp.optionalField? (α := String) object "name")
  require "optional string field returns present value" (value == some "fixture")
  let absent ← (Beam.Mcp.optionalField? (α := String) object "missing")
  require "missing optional string field returns none" absent.isNone
  rejected "optional string field rejects number" (Beam.Mcp.optionalField? (α := String)
    (← parse "wrong-type fixture" r#"{"name":1}"#) "name") "invalid 'name': "
  discard <| (Beam.Mcp.requireOnlyFields "fixture" #["name"] object)
  rejectedExactly "closed object rejects undeclared field" (Beam.Mcp.requireOnlyFields "fixture" #["name"]
    (← parse "extra-field fixture" r#"{"name":"fixture","extra":true}"#))
    "fixture accepts no undeclared fields: extra"

def incomingAndIds : Except String Unit := do
  let req ← request "request keeps omitted params absent"
    r#"{"jsonrpc":"2.0","id":"1","method":"tools/list"}"#
  require "request method" (req.method == "tools/list")
  require "request string id" (req.id == .string "1")
  require "omitted request params remain absent" req.params?.isNone
  let nullReq ← request "request retains explicit null params"
    r#"{"jsonrpc":"2.0","id":1,"method":"tools/list","params":null}"#
  require "explicit null params remain present" (nullReq.params? == some Json.null)
  let notifyInput ← parse "notification without id" r#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#
  match ← Beam.Mcp.Incoming.fromJson? notifyInput with
  | .notification notification =>
      require "notification method" (notification.method == "notifications/initialized")
      require "notification params omitted" notification.params?.isNone
  | .request _ => throw "notification without id decoded as request"

  for (label, source, expected) in [
      ("integer id", "1", 1),
      ("decimal id", "1.0", 1),
      ("exponent id", "1e0", 1),
      ("negative id", "-2", -2),
      ("zero id", "0", 0),
      ("large integer id", "9007199254740993", 9007199254740993)] do
    let value ← parse s!"{label} literal" source
    let decoded ← (Beam.Mcp.RequestId.fromJson? value)
    require s!"{label} decoded as the authored integer" <|
      match decoded with
      | .number _ actual => actual == expected
      | .string _ => false

  let stringId ← (Beam.Mcp.RequestId.fromJson? (Json.str "1"))
  let integerId ← (Beam.Mcp.RequestId.fromJson? (← parse "one id" "1"))
  let decimalId ← (Beam.Mcp.RequestId.fromJson? (← parse "one decimal id" "1.0"))
  let exponentId ← (Beam.Mcp.RequestId.fromJson? (← parse "one exponent id" "1e0"))
  require "request ID distinguishes string and numeric identity" (stringId != integerId)
  require "request ID treats literal 1.0 as integer identity" (decimalId == integerId)
  require "request ID treats literal 1e0 as integer identity" (exponentId == integerId)
  let zeroWithExponent ← (Beam.Mcp.RequestId.fromJson? (← parse "zero with large decimal exponent" "0e100000"))
  let zero ← (Beam.Mcp.RequestId.fromJson? (← parse "plain zero request ID" "0"))
  require "literal zero with large decimal exponent has zero identity" (zeroWithExponent == zero)
  let adjacentA ← (Beam.Mcp.RequestId.fromJson? (← parse "large adjacent ID A" "9007199254740992"))
  let adjacentB ← (Beam.Mcp.RequestId.fromJson? (← parse "large adjacent ID B" "9007199254740993"))
  require "adjacent large request IDs remain distinct" (adjacentA != adjacentB)

  for (label, source) in [
      ("fractional request ID", "1.5"), ("boolean request ID", "true"), ("null request ID", "null"),
      ("array request ID", "[]"), ("object request ID", "{}")] do
    rejectedExactly label (Beam.Mcp.RequestId.fromJson? (← parse label source))
      "request id must be a string or integer"

  -- Lean's field decoder owns these messages; the envelope decoder adds no text of its own.
  for (label, source) in [
      ("missing JSON-RPC version", r#"{"id":1,"method":"ping"}"#),
      ("wrong method type", r#"{"jsonrpc":"2.0","id":1,"method":3}"#),
      ("top-level scalar", "1"),
      ("batch array", r#"[{"jsonrpc":"2.0","id":1,"method":"ping"}]"#)] do
    rejected label (Beam.Mcp.Incoming.fromJson? (← parse label source)) "String expected"
  for (label, source, expected) in [
      ("wrong JSON-RPC version", r#"{"jsonrpc":"1.0","id":1,"method":"ping"}"#, "expected jsonrpc=\"2.0\""),
      ("missing method", r#"{"jsonrpc":"2.0","id":1}"#, "client message must be a JSON-RPC request or notification"),
      ("foreign response", r#"{"jsonrpc":"2.0","id":1,"result":{}}"#,
        "client message must be a JSON-RPC request or notification"),
      ("request with undeclared field", r#"{"jsonrpc":"2.0","id":1,"method":"ping","unexpected":true}"#,
        "JSON-RPC request accepts no undeclared fields: unexpected"),
      ("request with response-only result", r#"{"jsonrpc":"2.0","id":1,"method":"ping","result":{}}"#,
        "JSON-RPC request accepts no undeclared fields: result"),
      ("notification with response-only error", r#"{"jsonrpc":"2.0","method":"ping","error":{}}"#,
        "JSON-RPC notification accepts no undeclared fields: error"),
      ("null request ID", r#"{"jsonrpc":"2.0","id":null,"method":"ping"}"#, "request id must be a string or integer")] do
    rejectedExactly label (Beam.Mcp.Incoming.fromJson? (← parse label source)) expected

  let malformedWithId ← parse "recoverable malformed envelope"
    r#"{"jsonrpc":"1.0","id":"recover","method":"ping","extra":true}"#
  require "valid id is recovered from invalid envelope"
    ((Beam.Mcp.RequestId.fromEnvelope? malformedWithId) == some (.string "recover"))
  let numericEnvelope ← parse "recoverable malformed numeric envelope" r#"{"id":1.0,"extra":true}"#
  require "invalid envelope retains a usable decimal ID's typed source"
    ((Beam.Mcp.RequestId.fromEnvelope? numericEnvelope).map Beam.Mcp.RequestId.json ==
      some (.num {mantissa := 10, exponent := 1}))
  let nullEnvelope ← parse "malformed envelope with null ID" r#"{"id":null,"extra":true}"#
  require "null malformed id is not recovered" (Beam.Mcp.RequestId.fromEnvelope? nullEnvelope).isNone
  let malformedBadId ← parse "unrecoverable malformed envelope"
    r#"{"jsonrpc":"1.0","id":1.5,"method":"ping"}"#
  require "fractional malformed id is not recovered" ((Beam.Mcp.RequestId.fromEnvelope? malformedBadId).isNone)
  let noId ← parse "malformed envelope without id" r#"{"jsonrpc":"1.0","method":"ping"}"#
  require "missing malformed id is not recovered" ((Beam.Mcp.RequestId.fromEnvelope? noId).isNone)

  let map := ({} : Std.TreeMap Beam.Mcp.RequestId String)
    |>.insert stringId "string" |>.insert integerId "integer" |>.insert decimalId "decimal"
    |>.insert adjacentA "large" |>.insert adjacentB "adjacent"
  require "ordered map distinguishes string from number ID" (map.get? stringId == some "string")
  require "ordered map replaces equivalent numeric ID" (map.get? integerId == some "decimal")
  require "ordered map distinguishes adjacent large numeric IDs"
    (map.get? adjacentA == some "large" && map.get? adjacentB == some "adjacent")

def legacyMethods : Except String Unit := do
  let initialized ← parse "legacy initialize params"
    r#"{"protocolVersion":"fixture-version","capabilities":{"sampling":{}},"clientInfo":{"name":"client","version":"1"}}"#
  let decoded ← (Beam.Mcp.parseLegacyInitializeParams (some initialized))
  require "legacy initialize keeps requested version" (decoded.protocolVersion == "fixture-version")
  require "legacy initialize keeps capabilities" (decoded.capabilities == json% {sampling: {}})
  require "legacy initialize decodes client identity" (decoded.clientInfo == { name := "client", version := "1" })
  -- Lean's derived decoders own these messages, including the structure-qualified client fields.
  for (label, source, fault) in [
      ("legacy initialize missing version", r#"{"capabilities":{},"clientInfo":{"name":"client","version":"1"}}"#, "String expected"),
      ("legacy initialize non-string version", r#"{"protocolVersion":1,"capabilities":{},"clientInfo":{"name":"client","version":"1"}}"#, "String expected"),
      ("legacy initialize missing client identity", r#"{"protocolVersion":"x","capabilities":{}}"#, "Beam.Mcp.ImplementationInfo.name: String expected"),
      ("legacy initialize client missing version", r#"{"protocolVersion":"x","capabilities":{},"clientInfo":{"name":"client"}}"#, "version")] do
    rejected label (Beam.Mcp.parseLegacyInitializeParams (some (← parse label source))) fault
  for (label, source?, expected) in [
      ("legacy initialize missing params", none, "initialize params are required"),
      ("legacy initialize params null", some "null", "initialize params must be an object, got null"),
      ("legacy initialize null capabilities", some r#"{"protocolVersion":"x","capabilities":null,"clientInfo":{"name":"client","version":"1"}}"#,
        "initialize client capabilities must be an object, got null"),
      ("legacy initialize undeclared workspace", some r#"{"protocolVersion":"x","capabilities":{},"clientInfo":{"name":"client","version":"1"},"workspace":{}}"#,
        "initialize params accepts no undeclared fields: workspace"),
      ("legacy initialize non-object metadata", some r#"{"protocolVersion":"x","capabilities":{},"clientInfo":{"name":"client","version":"1"},"_meta":null}"#,
        "initialize params _meta must be an object, got null")] do
    let params? ← source?.mapM (parse label)
    rejectedExactly label (Beam.Mcp.parseLegacyInitializeParams params?) expected

  discard <| (Beam.Mcp.validateLegacyToolsListParams none)
  discard <| (Beam.Mcp.validateLegacyPingParams none)
  discard <| (Beam.Mcp.validateInitializedParams none)
  for (label, validator, expected) in [
      ("ping explicit null params", Beam.Mcp.validateLegacyPingParams (some Json.null),
        "ping params must be an object, got null"),
      ("initialized explicit null params", Beam.Mcp.validateInitializedParams (some Json.null),
        "notifications/initialized params must be an object, got null"),
      ("legacy tools/list explicit null params", Beam.Mcp.validateLegacyToolsListParams (some Json.null),
        "tools/list params must be an object, got null")] do
    rejectedExactly label validator expected
  let pingMeta ← parse "ping metadata" r#"{"_meta":{"trace":"id"}}"#
  discard <| (Beam.Mcp.validateLegacyPingParams (some pingMeta))
  let pingExtra ← parse "ping extra field" r#"{"cursor":"next"}"#
  rejectedExactly "ping rejects cursor" (Beam.Mcp.validateLegacyPingParams (some pingExtra))
    "ping params accepts no undeclared fields: cursor"
  rejectedExactly "ping rejects non-object metadata"
    (Beam.Mcp.validateLegacyPingParams (some (← parse "ping malformed metadata" r#"{"_meta":null}"#)))
    "ping params _meta must be an object, got null"
  let initializedExtra ← parse "initialized extra field" r#"{"extra":true}"#
  rejectedExactly "initialized rejects extra field" (Beam.Mcp.validateInitializedParams (some initializedExtra))
    "notifications/initialized params accepts no undeclared fields: extra"
  rejectedExactly "initialized rejects non-object metadata"
    (Beam.Mcp.validateInitializedParams (some (← parse "initialized malformed metadata" r#"{"_meta":[]}"#)))
    "notifications/initialized params _meta must be an object, got []"
  let legacyCursor ← parse "legacy tools list cursor" r#"{"cursor":"next"}"#
  rejectedExactly "legacy tools/list rejects explicit cursor" (Beam.Mcp.validateLegacyToolsListParams (some legacyCursor))
    "tools/list cursor is invalid because this server does not paginate its tool list"
  let toolsMeta ← parse "tools/list metadata" r#"{"_meta":{}}"#
  discard <| (Beam.Mcp.validateLegacyToolsListParams (some toolsMeta))
  rejectedExactly "legacy tools/list rejects non-object metadata"
    (Beam.Mcp.validateLegacyToolsListParams (some (← parse "legacy tools/list malformed metadata" r#"{"_meta":null}"#)))
    "tools/list params _meta must be an object, got null"

  for level in ["debug", "info", "notice", "warning", "error", "critical", "alert", "emergency"] do
    let params ← parse s!"logging level {level}" (r#"{"level":""# ++ level ++ r#""}"#)
    let decoded ← (Beam.Mcp.parseSetLogLevelParams (some params))
    require s!"logging level {level} decodes" (decoded.key == level)
  -- The derived level decoder owns these messages.
  for (label, source) in [
      ("logging missing level", "{}"), ("logging unknown level", r#"{"level":"trace"}"#),
      ("logging wrong level type", r#"{"level":7}"#), ("logging null level", r#"{"level":null}"#)] do
    rejected label (Beam.Mcp.parseSetLogLevelParams (some (← parse label source))) "level"
  for (label, source?, expected) in [
      ("logging missing params", none, "logging/setLevel params are required"),
      ("logging explicit null params", some "null", "logging/setLevel params must be an object, got null"),
      ("logging non-object metadata", some r#"{"level":"info","_meta":[]}"#,
        "logging/setLevel params _meta must be an object, got []"),
      ("logging extra field", some r#"{"level":"info","extra":true}"#,
        "logging/setLevel params accepts no undeclared fields: extra")] do
    let params? ← source?.mapM (parse label)
    rejectedExactly label (Beam.Mcp.parseSetLogLevelParams params?) expected

def modernMethods : Except String Unit := do
  discard <| (Beam.Mcp.validateDiscoverParams (some (← parse "discover metadata" r#"{"_meta":{}}"#)))
  rejectedExactly "discover requires params" (Beam.Mcp.validateDiscoverParams none)
    "server/discover params are required"
  rejectedExactly "discover explicit null params" (Beam.Mcp.validateDiscoverParams (some Json.null))
    "server/discover params must be an object, got null"
  rejectedExactly "discover rejects cursor"
    (Beam.Mcp.validateDiscoverParams (some (← parse "discover cursor" r#"{"cursor":"x"}"#)))
    "server/discover params accepts no undeclared fields: cursor"
  discard <| (Beam.Mcp.validateToolsListParams (some (← parse "modern tools/list metadata" r#"{"_meta":{}}"#)))
  rejectedExactly "modern tools/list requires params" (Beam.Mcp.validateToolsListParams none)
    "tools/list params are required"
  rejectedExactly "modern tools/list explicit null params" (Beam.Mcp.validateToolsListParams (some Json.null))
    "tools/list params must be an object, got null"
  rejectedExactly "modern tools/list rejects cursor"
    (Beam.Mcp.validateToolsListParams (some (← parse "modern tools/list cursor" r#"{"cursor":"next"}"#)))
    "tools/list cursor is invalid because this server does not paginate its tool list"
  rejectedExactly "modern tools/list rejects non-object metadata"
    (Beam.Mcp.validateToolsListParams (some (← parse "modern tools/list malformed metadata" r#"{"_meta":null}"#)))
    "tools/list params _meta must be an object, got null"

  let legacy ← request "legacy initialize request" r#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"old","capabilities":{},"clientInfo":{"name":"c","version":"1"}}}"#
  match legacy.protocolEvidence with
  | .ok .legacyInitialize => pure ()
  | .error _ => throw "legacy initialize evidence unexpectedly errored"
  | .ok _ => throw "legacy initialize selected a different evidence kind"
  let unmarked ← request "ordinary unmarked request" r#"{"jsonrpc":"2.0","id":2,"method":"ping","params":{"_meta":{"trace":"x"}}}"#
  match unmarked.protocolEvidence with
  | .ok .unmarked => pure ()
  | .error _ => throw "unrecognized metadata failed evidence decoding"
  | .ok _ => throw "unrecognized metadata selected modern protocol"
  let modern ← request "modern metadata request" r#"{"jsonrpc":"2.0","id":3,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{},"io.modelcontextprotocol/clientInfo":{"name":"c","version":"1"},"io.modelcontextprotocol/logLevel":"warning"}}}"#
  match modern.protocolEvidence with
  | .ok (.modern context) =>
      require "modern context version" (context.protocolVersion == "2026-07-28")
      require "modern context client capabilities" (context.clientCapabilities == json% {})
      require "modern optional client info" (context.clientInfo? == some { name := "c", version := "1" })
      require "modern optional log level" (context.logLevel? == some .warning)
  | .error _ => throw "modern metadata evidence unexpectedly errored"
  | .ok _ => throw "modern metadata selected a different evidence kind"

  let discover ← request "discover method is modern when fully marked"
    r#"{"jsonrpc":"2.0","id":5,"method":"server/discover","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{},"example.test/trace":"t"}}}"#
  match discover.protocolEvidence with
  | .ok (.modern context) =>
      require "discover keeps omitted client info and log level absent"
        (context.clientInfo?.isNone && context.logLevel?.isNone)
  | .error _ => throw "marked server/discover failed protocol evidence"
  | .ok _ => throw "server/discover did not select modern evidence"
  for (label, source, fault) in [
      ("modern missing version", r#"{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/clientCapabilities":{}}}}"#, "String expected"),
      ("modern missing capabilities", r#"{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}"#, "property not found: io.modelcontextprotocol/clientCapabilities"),
      ("modern wrong capabilities", r#"{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":null}}}"#, "modern request client capabilities must be an object, got null"),
      ("modern wrong client info", r#"{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{},"io.modelcontextprotocol/clientInfo":{"name":"c"}}}}"#, "invalid 'io.modelcontextprotocol/clientInfo': Beam.Mcp.ImplementationInfo.version: String expected"),
      ("modern wrong log level", r#"{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{},"io.modelcontextprotocol/logLevel":"trace"}}}"#, "invalid 'io.modelcontextprotocol/logLevel': expected MCP log level, got \"trace\"")] do
    let req ← request label source
    match req.protocolEvidence with
    | .error error => require s!"{label}: evidence reports invalid params: expected {fault}, got {error.message}" (error.code == -32602 && error.message == fault)
    | .ok _ => throw s!"{label}: malformed modern evidence was accepted"
  let unsupported ← request "unsupported modern version" r#"{"jsonrpc":"2.0","id":4,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"future-version","io.modelcontextprotocol/clientCapabilities":{}}}}"#
  match unsupported.protocolEvidence with
  | .error error =>
      require "unsupported version has -32022" (error.code == -32022)
      require "unsupported version has requested value" (error.data? == some (Json.mkObj [
        ("supported", toJson #["2026-07-28"]), ("requested", toJson "future-version")]))
  | .ok _ => throw "unsupported modern protocol version was accepted"

def toolCallParams : Except String Unit := do
  let tool ← (Beam.Mcp.parseCallToolParams (some (← parse "minimal tool call" r#"{"name":"lean_sync"}"#)))
  require "valid tool call identifies lean_sync" (tool.name == .leanOperation .sync)
  require "omitted tool arguments default to object" (tool.arguments == json% {})
  require "omitted tool progress token remains absent" tool.progressToken?.isNone
  let toolParams ← parse "tool arguments and workspace wrapper" r#"{"name":"lean_sync","arguments":{"path":"A.lean"}}"#
  let toolWithArgs ← (Beam.Mcp.parseCallToolParams (some toolParams))
  require "tool call retains arguments" (toolWithArgs.arguments == json% {path: "A.lean"})
  rejected "tool call missing name" (Beam.Mcp.parseCallToolParams (some (json% {}))) "name"
  let continuation :=
    "tools/call MRTR continuation fields are invalid because lean-beam-mcp did not issue an input_required result"
  for (label, source?, expected) in [
      ("tool call missing params", none, "tools/call params are required"),
      ("tool call null params", some "null", "tools/call params must be an object, got null"),
      ("tool call unknown name", some r#"{"name":"unknown_tool"}"#, "expected Lean MCP tool name, got \"unknown_tool\""),
      ("tool call arguments null", some r#"{"name":"lean_sync","arguments":null}"#,
        "tools/call arguments must be an object, got null"),
      ("tool call misplaced workspace", some r#"{"name":"lean_sync","workspace":{}}"#,
        "tools/call params accepts no undeclared fields: workspace"),
      ("tool call continuation inputResponses", some r#"{"name":"lean_sync","inputResponses":[]}"#, continuation),
      ("tool call continuation requestState", some r#"{"name":"lean_sync","requestState":{}}"#, continuation)] do
    let params? ← source?.mapM (parse label)
    rejectedExactly label (Beam.Mcp.parseCallToolParams params?) expected

  for (label, tokenSource, expectedToken) in [
      ("string progress token", r#""progress-1""#, Json.str "progress-1"),
      ("integer progress token", "7", Json.num 7),
      ("decimal progress token", "1.5", Json.num { mantissa := 15, exponent := 1 }),
      ("exponent progress token", "1e0", Json.num 1)] do
    let params ← parse s!"{label} call"
      (r#"{"name":"lean_sync","_meta":{"progressToken":"# ++ tokenSource ++ "}}")
    let decoded ← (Beam.Mcp.parseCallToolParams (some params))
    require s!"{label} preserves independently authored token type and value"
      (decoded.progressToken? == some expectedToken)
  for (label, tokenSource) in [
      ("boolean progress token", "true"),
      ("null progress token", "null"),
      ("array progress token", "[]"),
      ("object progress token", "{}") ] do
    let params ← parse s!"{label} call"
      (r#"{"name":"lean_sync","_meta":{"progressToken":"# ++ tokenSource ++ "}}")
    rejectedExactly label (Beam.Mcp.parseCallToolParams (some params))
      "tools/call params _meta.progressToken must be a string or number"

  rejectedExactly "tool call rejects null metadata object"
    (Beam.Mcp.parseCallToolParams (some (← parse "null metadata" r#"{"name":"lean_sync","_meta":null}"#)))
    "tools/call params _meta must be an object, got null"
  rejectedExactly "tool call metadata array"
    (Beam.Mcp.parseCallToolParams (some (← parse "bad metadata" r#"{"name":"lean_sync","_meta":[]}"#)))
    "tools/call params _meta must be an object, got []"

def cancellationParams : Except String Unit := do
  let expectedNumericId := Beam.Mcp.RequestId.number { mantissa := 10, exponent := 1 } 1
  for (label, requestId, expected) in [
      ("cancel string request ID", r#""task-1""#, Beam.Mcp.RequestId.string "task-1"),
      ("cancel integral decimal request ID", "1.0", expectedNumericId)] do
    let params ← parse label (r#"{"requestId":"# ++ requestId ++ ",\"reason\":\"superseded\",\"_meta\":{\"trace\":\"x\"}}")
    let decoded ← (Beam.Mcp.parseCancelledParams (some params))
    require s!"{label} decodes request identity" (decoded.requestId == expected)
    require s!"{label} decodes reason" (decoded.reason? == some "superseded")
  let noReason ← (Beam.Mcp.parseCancelledParams (some (← parse "cancel optional reason" r#"{"requestId":"task-2"}"#)))
  require "cancellation reason is optional" noReason.reason?.isNone
  for (label, source?, expectedError) in [
      ("cancel missing params", none, "notifications/cancelled params are required"),
      ("cancel null params", some "null", "notifications/cancelled params must be an object, got null"),
      ("cancel missing requestId", some r#"{"reason":"x"}"#, "property not found: requestId"),
      ("cancel fractional requestId", some r#"{"requestId":1.5}"#, "request id must be a string or integer"),
      ("cancel boolean requestId", some r#"{"requestId":true}"#, "request id must be a string or integer"),
      ("cancel null requestId", some r#"{"requestId":null}"#, "request id must be a string or integer"),
      ("cancel invalid reason", some r#"{"requestId":1,"reason":7}"#, "invalid 'reason': String expected"),
      ("cancel invalid metadata", some r#"{"requestId":1,"_meta":[]}"#, "notifications/cancelled params _meta must be an object, got []"),
      ("cancel undeclared field", some r#"{"requestId":1,"workspace":{}}"#, "notifications/cancelled params accepts no undeclared fields: workspace")] do
    let params? ← source?.mapM (parse label)
    rejectedExactly label (Beam.Mcp.parseCancelledParams params?) expectedError

def pureCases : Array (Case (Unit → Except String Unit)) := #[
  ⟨"mcp.json-helpers", fun () => jsonHelpers⟩,
  ⟨"mcp.incoming-and-ids", fun () => incomingAndIds⟩,
  ⟨"mcp.legacy-method-params", fun () => legacyMethods⟩,
  ⟨"mcp.modern-method-params", fun () => modernMethods⟩,
  ⟨"mcp.tool-call-params", fun () => toolCallParams⟩,
  ⟨"mcp.cancellation-params", fun () => cancellationParams⟩
]

end BeamTest.Mcp.ProtocolDecodeTest
