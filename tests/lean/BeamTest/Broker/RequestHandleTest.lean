/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import BeamTest.Case
import Beam.Broker.Server
import BeamTest.Assert
import BeamTest.Fixture

/-! The broker boundary owns admission, callback outcomes, and request-handle lifetime. -/

open Lean Beam.Broker
open BeamTest.Assert (require)

namespace BeamTest.Broker.RequestHandleTest

private structure Fixture where
  root : System.FilePath
  workspaceId : WorkspaceId
  server : ServerRuntime
  sourceRead : IO.Ref Bool

private def sourceName : String := "HandleCase.lean"

private def withFixture (action : Fixture → IO Unit) : IO Unit :=
  BeamTest.Fixture.withScratchDir fun temporary => do
    let root ← Beam.resolveExistingPath temporary
    let workspaceId : WorkspaceId := "request-handle-workspace"
    let sourceRead ← IO.mkRef false
    let readSource := fun _ => do
      sourceRead.set true
      throw <| IO.userError "request-handle-source-read-marker"
    let server ← ServerRuntime.create { root } workspaceId
      (readSource := readSource)
    action { root, workspaceId, server, sourceRead }

private def withSource (action : Fixture → IO Unit) : IO Unit := withFixture fun fixture => do
  IO.FS.writeFile (fixture.root / sourceName) "example : True := by trivial\n"
  action fixture

private def runAtRequest (fixture : Fixture) (path : String) (clientId : Option String) :
    Request := {
  payload := .runAt {
    path
    version? := some 1
    line := 0
    character := 0
    text := "exact trivial"
  }
  workspaceId? := some fixture.workspaceId
  clientRequestId? := clientId
}

private def expectError (label expectedCode : String) (resp : Response) : IO Error := do
  match resp.error? with
  | some err =>
      unless err.code == expectedCode do
        throw <| IO.userError s!"{label} expected {expectedCode}, got {err.code}: {err.message}"
      pure err
  | none =>
      throw <| IO.userError s!"{label} expected {expectedCode}, got success: {(toJson resp).compress}"

private def checkSuccess (label : String) (resp : Response) : IO Unit := do
  unless resp.error?.isNone do
    throw <| IO.userError s!"{label} failed: {(toJson resp).compress}"

-- Observe cancellation outside the callback, whose exceptions the broker turns into responses.
private def cancelThroughCallback (server : ServerRuntime) (req : Request) (label : String) :
    IO RequestHandle := do
  let observed ← IO.mkRef (none : Option (RequestHandle × Bool))
  let resp ← server.dispatchRequestWithHandle req fun handle => do
    observed.set (some (handle, ← handle.cancel))
    pure true
  let some (handle, cancelled) ← observed.get
    | throw <| IO.userError s!"{label} callback was not admitted: {(toJson resp).compress}"
  require s!"{label} callback could not cancel the admitted request" cancelled
  discard <| expectError label "requestCancelled" resp
  pure handle

private def checkHandleCancellation (label : String) (clientId : Option String) : IO Unit :=
  withSource fun fixture => do
    let req := runAtRequest fixture sourceName clientId
    let handle ← cancelThroughCallback fixture.server req label
    require s!"{label} handle remained active after dispatch cleanup" (!(← handle.cancel))
    require s!"{label} reached source reading after cancellation" (!(← fixture.sourceRead.get))

@[beam_case inprocess "request-handle.named-cancel"]
def testNamedCancel : IO Unit := checkHandleCancellation "named cancellation" (some "named-cancel")

@[beam_case inprocess "request-handle.anonymous-cancel"]
def testAnonymousCancel : IO Unit := checkHandleCancellation "anonymous cancellation" none

/-- A cancel accepted while the work succeeds anyway still decides the answer; only an operation that
changed something reports it. Neither operation here checks for a cancel itself. -/
@[beam_case inprocess "request-handle.cancelled-success"]
def testCancelledSuccess : IO Unit := withFixture fun fixture => do
  discard <| cancelThroughCallback fixture.server Request.listWorkspaces "cancelled query"
  let dropped ← fixture.server.dispatchRequestWithHandle
    { Request.dropWorkspace with workspaceId? := some fixture.workspaceId }
    fun handle => do
      unless ← handle.cancel do throw <| IO.userError "cancelled drop was not admitted"
      pure true
  checkSuccess "cancelled drop" dropped
  let result ← IO.ofExcept <| dropped.result?.elim (.error "no drop result") (·.getObjValAs? Bool "dropped")
  require s!"cancelled drop did not report the committed drop: {(toJson dropped).compress}" result

@[beam_case inprocess "request-handle.success-cleanup"]
def testSuccessCleanup : IO Unit := withFixture fun fixture => do
  let req : Request := {
    Request.listWorkspaces with
    clientRequestId? := some "success-cleanup"
  }
  let firstRef ← IO.mkRef (none : Option (RequestHandle × Response))
  let firstResp ← fixture.server.dispatchRequestWithHandle req fun handle => do
    -- Prove the ID is occupied before successful completion so later reuse can prove cleanup.
    let duplicate ← fixture.server.dispatchRequest req
    firstRef.set (some (handle, duplicate))
    pure true
  checkSuccess "first listWorkspaces dispatch" firstResp
  let some (first, duplicate) ← firstRef.get
    | throw <| IO.userError "first successful callback was not admitted"
  let err ← expectError "same-ID dispatch during successful request" "invalidParams" duplicate
  require s!"expected an occupied request ID, got {err.message}"
    (err.message == "clientRequestId 'success-cleanup' is already active in this workspace")
  require "first successful handle remained active after cleanup" (!(← first.cancel))

  let secondAdmitted ← IO.mkRef false
  let secondResp ← fixture.server.dispatchRequestWithHandle req fun _ => do
    secondAdmitted.set true
    pure true
  checkSuccess "second listWorkspaces dispatch with reused ID" secondResp
  require "same-ID callback was not admitted after successful cleanup" (← secondAdmitted.get)

@[beam_case inprocess "request-handle.stale-replacement"]
def testStaleReplacement : IO Unit := withFixture fun fixture => do
  let req := runAtRequest fixture "" (some "stale-replacement")
  let old ← cancelThroughCallback fixture.server req "old same-ID request"

  let staleCancelled ← IO.mkRef true
  let replacementResp ← fixture.server.dispatchRequestWithHandle req fun _ => do
    staleCancelled.set (← old.cancel)
    pure true
  require "stale handle cancelled a replacement with the same workspace and client ID"
    (!(← staleCancelled.get))
  let err ← expectError "replacement empty-path dispatch" "invalidParams" replacementResp
  require s!"expected the live replacement to reach empty-path rejection, got {err.message}"
    (err.message == "document path must not be empty")

@[beam_case inprocess "request-handle.callback-veto"]
def testCallbackVeto : IO Unit := withSource fun fixture => do
  let callbackCalled ← IO.mkRef false
  let req := runAtRequest fixture sourceName (some "callback-veto")
  let resp ← fixture.server.dispatchRequestWithHandle req fun _ => do
    callbackCalled.set true
    pure false
  require "veto callback was not invoked" (← callbackCalled.get)
  discard <| expectError "before-dispatch veto" "requestCancelled" resp
  require "before-dispatch veto proceeded to source reading" (!(← fixture.sourceRead.get))
  discard <| cancelThroughCallback fixture.server req "same-key request after veto"

@[beam_case inprocess "request-handle.callback-error"]
def testCallbackError : IO Unit := withSource fun fixture => do
  let callbackCalled ← IO.mkRef false
  let req := runAtRequest fixture sourceName (some "callback-error")
  let resp ← fixture.server.dispatchRequestWithHandle req fun _ => do
    callbackCalled.set true
    throw <| IO.userError "callback-error-marker"
  require "throwing callback was not invoked" (← callbackCalled.get)
  let err ← expectError "throwing before-dispatch callback" "internalError" resp
  require "callback failure response omitted its injected marker"
    (err.message.contains "callback-error-marker")
  require "throwing before-dispatch callback proceeded to source reading" (!(← fixture.sourceRead.get))
  discard <| cancelThroughCallback fixture.server req "same-key request after callback failure"

@[beam_case inprocess "request-handle.unrelated-workspace"]
def testUnrelatedWorkspace : IO Unit := withFixture fun fixture => do
  let callbackCalled ← IO.mkRef false
  let req : Request := {
    Request.listWorkspaces with
    workspaceId? := some "unrelated-workspace"
  }
  let resp ← fixture.server.dispatchRequestWithHandle req fun _ => do
    callbackCalled.set true
    pure true
  discard <| expectError "listWorkspaces with unrelated workspace field" "invalidParams" resp
  require "unrelated-workspace field reached before-dispatch callback before typed rejection"
    (!(← callbackCalled.get))

@[beam_case inprocess "request-handle.mismatched-workspace"]
def testMismatchedWorkspace : IO Unit := withFixture fun fixture => do
  let callbackCalled ← IO.mkRef false
  let mismatchedHandle : Handle := {
    workspaceId := "another-workspace"
    epoch := 1
    session := "session"
    raw := Json.null
  }
  let req : Request := {
    payload := .runWith {
      path := sourceName
      text := "exact trivial"
      handle := mismatchedHandle
    }
    workspaceId? := some fixture.workspaceId
  }
  let resp ← fixture.server.dispatchRequestWithHandle req fun _ => do
    callbackCalled.set true
    pure true
  discard <| expectError "mismatched workspace handle" "invalidParams" resp
  require "mismatched-workspace request invoked before-dispatch callback before admission rejection"
    (!(← callbackCalled.get))

end BeamTest.Broker.RequestHandleTest
