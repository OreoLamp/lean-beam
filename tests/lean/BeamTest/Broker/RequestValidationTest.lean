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

/-- Request and handle decoder boundary contracts formerly kept in the effectful protocol root. -/
def requestBoundary : Except String Unit := do
  let handleJson ← parse "authored handle" "{\"workspaceId\":\"handle-workspace\",\"epoch\":1,\"session\":\"session\",\"raw\":{\"value\":\"raw\"}}"
  let decodedHandle ← fromJson? (α := Handle) handleJson |>.mapError fun err => s!"handle identity decode: {err}"
  require "handle decoder preserves workspace, epoch, session, and raw identity"
    (decodedHandle.workspaceId == "handle-workspace" && decodedHandle.epoch == 1 &&
      decodedHandle.session == "session" && decodedHandle.raw == json% {value: "raw"})
  requireJsonEq "handle encoder matches authored wire fields"
    (toJson sampleHandle) handleJson
  for field in #["backend", "unknown"] do
    let raw := handleJson.setObjVal! field (toJson "lean")
    rejectHandle s!"handle rejects undeclared field {field}" raw
  for required in #["workspaceId", "epoch", "session", "raw"] do
    let .obj fields := handleJson | throw "authored handle must be an object"
    let missing := Json.mkObj (fields.toList.filter fun (field, _) => field != required)
    rejectHandle s!"handle requires {required}" missing

  let goalsJson ← parse "goals request" "{\"op\":\"goals\",\"path\":\"Demo.lean\",\"version\":7,\"line\":0,\"character\":2}"
  for (mode, key) in #[(GoalMode.before, "before"), (.after, "after")] do
    let wire := goalsJson.setObjVal! "mode" (toJson key)
    let decoded ← fromJson? (α := Request) wire |>.mapError fun err => s!"Lean goals mode {key}: {err}"
    match decoded.payload with
    | .goals goals => require s!"Lean goal mode {key} round trips" (goals.mode? == some mode)
    | _ => throw "goals request decoded as another operation"
  for (field, value) in #[("text", "\"split.\""), ("compact", "true"), ("ppFormat", "\"Box\"")] do
    let base ← parse "goals request with removed Rocq field"
      "{\"op\":\"goals\",\"path\":\"Demo.lean\",\"version\":7,\"line\":0,\"character\":2}"
    let fieldValue ← parse s!"removed goals field value {field}" value
    let raw := base.setObjVal! field fieldValue
    let message ← rejectRequest s!"removed Rocq goals field '{field}'" raw
    require s!"removed Rocq goals field error names {field}"
      (message == s!"broker op 'goals' accepts no undeclared or unrelated fields: {field}")

  let runAtWithoutVersion ← parse "run_at without version"
    "{\"op\":\"run_at\",\"path\":\"Demo.lean\",\"line\":0,\"character\":2,\"text\":\"exact trivial\"}"
  let runAt ← fromJson? (α := Request) runAtWithoutVersion |>.mapError fun err => s!"run_at without version: {err}"
  match runAt.payload with
  | .runAt request => require "run_at missing version decodes to none" request.version?.isNone
  | _ => throw "run_at request decoded as another operation"

  let missingText ← parse "run_at missing text"
    "{\"op\":\"run_at\",\"path\":\"Demo.lean\",\"version\":7,\"line\":0,\"character\":2}"
  discard <| rejectRequest "run_at request missing text" missingText
  let missingCodeAction ← parse "code_action_resolve missing codeAction"
    "{\"op\":\"code_action_resolve\",\"path\":\"Demo.lean\",\"version\":7}"
  discard <| rejectRequest "code_action_resolve request missing codeAction" missingCodeAction

/-- Raw requests pin request-level workspace resolution and strict field ownership. -/
def requestRoutingValidation : Except String Unit := do
  for field in #["leanCmd", "leanPlugin"] do
    let base ← parse "init_workspace component-selection input"
      "{\"op\":\"init_workspace\",\"root\":\"/workspace\"}"
    let value := if field == "leanCmd" then "lean" else "/beam/libbeam.so"
    let raw := base.setObjVal! field (toJson value)
    let message ← rejectRequest s!"wire workspace initialization rejects component {field}" raw
    require s!"rejected component field error names {field}"
      (message == s!"broker op 'init_workspace' accepts no undeclared or unrelated fields: {field}")

  let unscoped ← fromJson? (α := Request) (json% {op: "stats"}) |>.mapError toString
  require "missing workspace id remains unscoped" unscoped.resolvedWorkspaceId?.isNone
  requireFieldAbsent "stats request serialization" "backend" (toJson unscoped)
  let leanRequest ← fromJson? (α := Request) (json% {op: "ensure"}) |>.mapError toString
  requireFieldAbsent "Lean session request serialization" "backend" (toJson leanRequest)

  let explicit ← fromJson? (α := Request) (json% {op: "stats", workspaceId: "fixture"}) |>.mapError toString
  require "explicit workspace id wins" (explicit.resolvedWorkspaceId? == some "fixture")

  let handleWire ← parse "run_with handle routing"
    "{\"op\":\"run_with\",\"path\":\"Demo.lean\",\"text\":\"exact trivial\",\"handle\":{\"workspaceId\":\"handle-workspace\",\"epoch\":1,\"session\":\"session\",\"raw\":{\"value\":\"raw\"}}}"
  let handleRequest ← fromJson? (α := Request) handleWire |>.mapError toString
  require "handle workspace id routes omitted request workspace"
    (handleRequest.resolvedWorkspaceId? == some "handle-workspace")
  let releaseWire ← parse "release handle routing"
    "{\"op\":\"release\",\"path\":\"Demo.lean\",\"handle\":{\"workspaceId\":\"handle-workspace\",\"epoch\":1,\"session\":\"session\",\"raw\":{\"value\":\"raw\"}}}"
  for (label, wire) in [("run_with", handleWire), ("release", releaseWire)] do
    let nestedHandle := wire.setObjVal! "handle" <|
      (toJson sampleHandle).setObjVal! "backend" (toJson "lean")
    discard <| rejectRequest s!"{label} rejects removed handle backend" nestedHandle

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

  let obsoleteRoot ← parse "stats rejects request-local root" "{\"op\":\"stats\",\"root\":\"/workspace\"}"
  let rootError ← rejectRequest "stats rejects caller-selected workspace roots" obsoleteRoot
  require "stats rejects caller-selected workspace roots"
    (rootError == "broker op 'stats' accepts no undeclared or unrelated fields: root")

  for (label, raw, field) in [
      ("unknown broker field", "{\"op\":\"stats\",\"mystery\":true}", "mystery"),
      ("known field owned by another operation", "{\"op\":\"stats\",\"query\":\"ignored-before-strict-validation\"}", "query")
    ] do
    let json ← parse label raw
    let message ← rejectRequest s!"{label} rejected" json
    require s!"{label} error names '{field}'"
      (message == s!"broker op 'stats' accepts no undeclared or unrelated fields: {field}")

  for obsolete in #["fullDiagnostics", "includeDiagnostics"] do
    let base ← parse "sync request with obsolete field"
      "{\"op\":\"sync_file\",\"workspaceId\":\"fixture\",\"path\":\"Demo.lean\"}"
    let raw := base.setObjVal! obsolete (toJson true)
    let message ← rejectRequest s!"broker rejects obsolete field {obsolete}" raw
    require s!"obsolete broker field error names {obsolete}"
      (message == s!"broker op 'sync_file' accepts no undeclared or unrelated fields: {obsolete}")

  let badScope ← parse "boolean diagnosticScope" "{\"op\":\"sync_file\",\"workspaceId\":\"fixture\",\"path\":\"Demo.lean\",\"diagnosticScope\":true}"
  let scopeError ← rejectRequest "broker rejects boolean diagnosticScope" badScope
  require "invalid diagnosticScope error names accepted enum values"
    (scopeError == "invalid 'diagnosticScope': expected diagnostic scope 'errors' or 'all', got true")

  let badMode ← parse "unsupported workspace mode with required root"
    "{\"op\":\"init_workspace\",\"root\":\"/workspace\",\"workspaceMode\":\"unsupported\"}"
  let modeError ← rejectRequest "unsupported workspace mode" badMode
  require "unsupported workspace mode error names accepted values"
    (modeError == "invalid 'workspaceMode': expected init workspace mode 'set', 'verify', or 'reset', got \"unsupported\"")

def pureCases : Array (Case (Unit → Except String Unit)) := #[
  ⟨"broker.request-boundary", fun () => requestBoundary⟩,
  ⟨"broker.request-routing-validation", fun () => requestRoutingValidation⟩
]

end BeamTest.Broker.RequestValidationTest
