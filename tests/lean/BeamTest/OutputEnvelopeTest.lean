/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import BeamTest.Case
import Beam.Cli.Output
import Beam.Mcp.Server
import BeamTest.Assert

/-! CLI and MCP adapter receipts, including live MCP reporting. Shared payload and text
rules have their own tests. -/

open Lean Lean.Json
open BeamTest.Assert.Pure

namespace BeamTest.OutputEnvelopeTest

def cli : Except String Unit := do
  let root : System.FilePath := "/repo"
  let raw := Beam.Broker.Response.success <| json% [{
    uri: "file:///repo/Sub.lean", range: {start: {line: 1, character: 0}, "end": {line: 1, character: 3}}
  }]
  let prepared ← (Beam.Cli.prepareOperationResponse (.broker .definition) raw
    (some "cli-ok") (some root)).mapError (·.message)
  requireJsonEq "successful CLI operation places workspace inside the result and id outside" prepared.json <|
    json% {ok: true, client_request_id: "cli-ok", result: {workspace: {root: "/repo"}, locations: [
      {path: "Sub.lean", range: {start: {line: 2, character: 0}, "end": {line: 2, character: 3}}}
    ]}}
  let rejected := Beam.Broker.errorResponseFor .invalidParams "save rejected"
  let .error error := Beam.Cli.prepareOperationResponse (.broker .saveOlean) rejected (some "cli-error")
    | throw "rejected CLI operation prepared a successful envelope"
  let failure := Beam.Cli.operationOutputFailure rejected error (some "cli-error")
  requireJsonEq "failed CLI operation keeps the request id and emits only an error"
    (Beam.Cli.prepareFailureResponse failure).json <|
    json% {ok: false, client_request_id: "cli-error", error: {code: "invalidParams", message: "save rejected"}}
  let controlFailure := Beam.Broker.Response.errorResult {
    error := {code := "noLiveSession", message := "no owner"}
  }
  let control := Beam.Cli.prepareControlResponse controlFailure (some "cli-control")
  requireJsonEq "CLI control failure retains its correlation" control.json <|
    json% {ok: false, client_request_id: "cli-control", error: {code: "noLiveSession", message: "no owner"}}
  let .errorResult {error := {code := "noLiveSession", message := "no owner", data? := none}, ..} :=
    control.observed | throw "CLI preparation lost the original control failure"
  let cancelled := "Beam request interrupted; cancellation does not establish that the producer has stopped"
  let interrupted := fun (clientRequestId? : Option String) =>
    (Beam.Cli.prepareFailureResponse
      (Beam.Cli.CliFailure.client { cause := .interrupted } "unused" clientRequestId?)).json
  requireJsonEq "an interrupted request keeps the caller-supplied request id" (interrupted (some "caller-7")) <|
    json% {ok: false, client_request_id: "caller-7", error: {code: "requestCancelled", message: $(cancelled)}}
  requireJsonEq "an interrupted anonymous request has no request id" (interrupted none) <|
    json% {ok: false, error: {code: "requestCancelled", message: $(cancelled)}}

def mcp : Except String Unit := do
  requireJsonEq "MCP success wraps one text block" (Beam.Mcp.callToolProjectedResult {payload := .close true}) <|
    json% {isError: false, content: [{type: "text", text: "closed: true"}]}
  requireJsonEq "MCP failure wraps one text block"
    (Beam.Mcp.callToolErrorResult {code := "internalError", message := "operation rejected"}) <|
    json% {isError: true, content: [{type: "text", text: "error: internalError\nmessage: operation rejected"}]}
  let result := Beam.Mcp.modernResult <| json% {_meta: {"example.test/value": "preserved"}}
  let metadata ← requireObjVal "modern result" "_meta" result
  requireJsonString "modern result metadata" "example.test/value" "preserved" metadata

def mcpProgress : Except String Unit := do
  requireJsonEq "detailed progress" (Beam.Mcp.progressNotification (.str "sync-token") 3 (some "syncing") (some 8)) <|
    json% {jsonrpc: "2.0", method: "notifications/progress", params: {
      progressToken: "sync-token", progress: 3, total: 8, message: "syncing"
    }}
  requireJsonEq "progress with absent optional fields" (Beam.Mcp.progressNotification (json% 1.5) 1) <|
    json% {jsonrpc: "2.0", method: "notifications/progress", params: {progressToken: 1.5, progress: 1}}

def mcpToolStatus : Except String Unit := do
  let numericId ← expectOk "setup status request ID" <| Beam.Mcp.RequestId.fromJson? (json% 42)
  let status : Beam.Mcp.ToolStatus := {
    requestId := numericId
    tool := "lean_sync"
    state := .preparingDependencies
    message := "preparing Lean dependencies"
    path? := some "Demo.lean"
    progressHint? := some "Pass tools/call params._meta.progressToken."
  }
  requireJsonEq "setup status notification" (Beam.Mcp.toolStatusNotification status) <|
    json% {jsonrpc: "2.0", method: "notifications/message", params: {level: "notice", logger: "beam.status", data: {
      requestId: 42, tool: "lean_sync", state: "preparing_dependencies",
      message: "preparing Lean dependencies", path: "Demo.lean",
      progressHint: "Pass tools/call params._meta.progressToken."
    }}}
  let ids : Array (String × Json) := #[
    ("\"request-α\"", json% "request-α"), ("42", json% 42), ("42.0", json% 42),
    ("4.2e1", json% 42), ("-7", json% -7)
  ]
  for (source, expected) in ids do
    let label := s!"running status request ID {source}"
    let raw ← expectOk label <| Json.parse source
    let id ← expectOk label <| Beam.Mcp.RequestId.fromJson? raw
    let running : Beam.Mcp.ToolStatus := {
      requestId := id, tool := "lean_sync", state := .running, message := "running"
    }
    requireJsonEq label (toJson running) <|
      json% {requestId: $(expected), tool: "lean_sync", state: "running", message: "running"}

def mcpSetupDiagnostic : Except String Unit := do
  let diagnostic : Beam.Broker.StreamDiagnostic := {
    path := "Demo.lean"
    uri := "file:///workspace/Demo.lean"
    severity? := some .information
    range := {
      start := {line := 0, character := 0}
      «end» := {line := 1, character := 0}
    }
    message := "✔ [1/2] Building Demo.Dependency (12s)\n"
  }
  let project := Beam.Mcp.Server.Internal.projectStreamDiagnostic (.leanOperation .sync) (some "Demo.lean")
  require "Lake setup traffic becomes contextualized status" (project diagnostic ==
    .setupStatus "lean_sync on Demo.lean: preparing Lean dependencies — ✔ [1/2] Building Demo.Dependency (12s)")
  require "ordinary information stays diagnostic"
    (project {diagnostic with message := "ordinary Lean information"} == .diagnostic)

def pureCases : Array (Case (Unit → Except String Unit)) := #[
  ⟨"cli.output-envelope", fun () => cli⟩,
  ⟨"mcp.output-envelope", fun () => mcp⟩,
  ⟨"mcp.progress-notification", fun () => mcpProgress⟩,
  ⟨"mcp.tool-status-notification", fun () => mcpToolStatus⟩,
  ⟨"mcp.setup-diagnostic-routing", fun () => mcpSetupDiagnostic⟩
]

end BeamTest.OutputEnvelopeTest
