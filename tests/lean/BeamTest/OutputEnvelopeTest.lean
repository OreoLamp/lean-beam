/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import Beam.Cli.Output
import Beam.Mcp.Protocol
import BeamTest.Broker.JsonAssert

/-! CLI and MCP adapter receipts. The shared payload and text rules have their own tests. -/

open Lean Lean.Json
open BeamTest.Broker.JsonAssert.Pure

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

def mcp : Except String Unit := do
  requireJsonEq "MCP success wraps one text block" (Beam.Mcp.callToolProjectedResult {payload := .close true}) <|
    json% {isError: false, content: [{type: "text", text: "closed: true"}]}
  requireJsonEq "MCP failure wraps one text block"
    (Beam.Mcp.callToolErrorResult {code := "internalError", message := "operation rejected"}) <|
    json% {isError: true, content: [{type: "text", text: "error: internalError\nmessage: operation rejected"}]}
  let result := Beam.Mcp.modernResult <| json% {_meta: {"example.test/value": "preserved"}}
  let metadata ← requireObjVal "modern result" "_meta" result
  requireJsonString "modern result metadata" "example.test/value" "preserved" metadata

end BeamTest.OutputEnvelopeTest
