/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import BeamTest.Case
import Beam.Broker.Protocol
import BeamTest.Assert

open Lean
open Beam.Broker
open BeamTest.Assert.Pure

namespace BeamTest.Broker.RequestValidationTest

private def parse (label source : String) : Except String Json :=
  Json.parse source |>.mapError fun err => s!"{label}: invalid test JSON: {err}"

private def rejectRequest (label : String) (json : Json) : Except String String := do
  match fromJson? (α := Request) json with
  | .ok request => throw s!"{label}: request unexpectedly decoded as {(toJson request).compress}"
  | .error message => pure message

private def rejectHandle (label : String) (json : Json) : Except String Unit := do
  match fromJson? (α := Handle) json with
  | .ok handle => throw s!"{label}: handle unexpectedly decoded as {(toJson handle).compress}"
  | .error _ => pure ()

private def sampleHandle : Handle := {
  workspaceId := "handle-workspace"
  epoch := 1
  session := "session"
  raw := Json.mkObj [("value", toJson ("raw" : String))]
}

/-- What the handle and request decoders require and refuse. -/
@[beam_case pure "broker.request-boundary"]
def requestBoundary : Except String Unit := do
  let handleJson ← parse "authored handle" "{\"workspaceId\":\"handle-workspace\",\"epoch\":1,\"session\":\"session\",\"raw\":{\"value\":\"raw\"}}"
  let decodedHandle ← fromJson? (α := Handle) handleJson |>.mapError fun err => s!"handle identity decode: {err}"
  require "handle decoder preserves workspace, epoch, session, and raw identity"
    (decodedHandle.workspaceId == "handle-workspace" && decodedHandle.epoch == 1 &&
      decodedHandle.session == "session" && decodedHandle.raw == json% {value: "raw"})
  requireJsonEq "handle encoder matches authored wire fields"
    (toJson sampleHandle) handleJson
  rejectHandle "handle rejects an undeclared field" (handleJson.setObjVal! "unknown" (toJson "lean"))
  for required in #["workspaceId", "epoch", "session", "raw"] do
    let .obj fields := handleJson | throw "authored handle must be an object"
    let missing := Json.mkObj (fields.toList.filter fun (field, _) => field != required)
    rejectHandle s!"handle requires {required}" missing

  let missingText ← parse "run_at missing text"
    "{\"op\":\"run_at\",\"path\":\"Demo.lean\",\"version\":7,\"line\":0,\"character\":2}"
  discard <| rejectRequest "run_at request missing text" missingText
  let missingCodeAction ← parse "code_action_resolve missing codeAction"
    "{\"op\":\"code_action_resolve\",\"path\":\"Demo.lean\",\"version\":7}"
  discard <| rejectRequest "code_action_resolve request missing codeAction" missingCodeAction

/-- Raw requests pin request-level workspace resolution and strict field ownership. -/
@[beam_case pure "broker.request-routing-validation"]
def requestRoutingValidation : Except String Unit := do
  let unscoped ← fromJson? (α := Request) (json% {op: "stats"}) |>.mapError toString
  require "missing workspace id remains unscoped" unscoped.resolvedWorkspaceId?.isNone

  let explicit ← fromJson? (α := Request) (json% {op: "stats", workspaceId: "fixture"}) |>.mapError toString
  require "explicit workspace id wins" (explicit.resolvedWorkspaceId? == some "fixture")

  let handleWire ← parse "run_with handle routing"
    "{\"op\":\"run_with\",\"path\":\"Demo.lean\",\"text\":\"exact trivial\",\"handle\":{\"workspaceId\":\"handle-workspace\",\"epoch\":1,\"session\":\"session\",\"raw\":{\"value\":\"raw\"}}}"
  let handleRequest ← fromJson? (α := Request) handleWire |>.mapError toString
  require "handle workspace id routes omitted request workspace"
    (handleRequest.resolvedWorkspaceId? == some "handle-workspace")
  let explicitHandle : Request := {
    payload := .runWith { path := "Demo.lean", text := "exact trivial", handle := sampleHandle }
    workspaceId? := some "explicit"
  }
  require "handle workspace remains authoritative with explicit workspace id"
    (explicitHandle.resolvedWorkspaceId? == some "handle-workspace")
  match explicitHandle.validateFields with
  | .ok _ => throw "request accepted a workspace that conflicts with its handle"
  | .error message =>
      require "conflicting handle workspace has the authored validation error"
        (message == "request workspace 'explicit' does not match handle workspace 'handle-workspace'")

  let unrelated ← rejectRequest "a field owned by another operation" (json% {op: "stats", query: "ignored"})
  require s!"a field owned by another operation is refused by name: {unrelated}"
    (unrelated == "broker op 'stats' accepts no undeclared or unrelated fields: query")

  let badProfile ← rejectRequest "profile as text"
    (json% {op: "run_at", path: "Demo.lean", line: 0, character: 2, text: "exact h", profile: "true"})
  require s!"a field of the wrong type is refused by name: {badProfile}" (badProfile.contains "profile")

  let badScope ← parse "boolean diagnosticScope" "{\"op\":\"sync_file\",\"workspaceId\":\"fixture\",\"path\":\"Demo.lean\",\"diagnosticScope\":true}"
  let scopeError ← rejectRequest "broker rejects boolean diagnosticScope" badScope
  require "invalid diagnosticScope error names accepted enum values"
    (scopeError == "invalid 'diagnosticScope': expected diagnostic scope 'errors' or 'all', got true")

  let badMode ← parse "unsupported workspace mode with required root"
    "{\"op\":\"init_workspace\",\"root\":\"/workspace\",\"workspaceMode\":\"unsupported\"}"
  let modeError ← rejectRequest "unsupported workspace mode" badMode
  require "unsupported workspace mode error names accepted values"
    (modeError == "invalid 'workspaceMode': expected init workspace mode 'set', 'verify', or 'reset', got \"unsupported\"")

end BeamTest.Broker.RequestValidationTest
