/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import Lean
import Beam.Broker.Client
import Beam.Broker.Protocol
import Beam.Broker.Transport
import Beam.System
import BeamTest.Assert
import BeamTest.Case

open Lean

namespace BeamTest.Broker.ClientUtil

/-! Assertions on broker responses. -/

namespace Pure

open Beam.Broker (Error Response) in
def requireErrorCode (label expectedCode : String) (response : Response) : Except String Error := do
  match response with
  | .successResult .. =>
      throw s!"{label}: expected error response, got {(toJson response).compress}"
  | .errorResult failure =>
      if failure.error.code != expectedCode then
        throw s!"{label}: expected code={expectedCode}, got {(toJson response).compress}"
      pure failure.error

def requireError (label expectedCode expectedMessage : String)
    (response : Beam.Broker.Response) : Except String Beam.Broker.Error := do
  let error ← requireErrorCode label expectedCode response
  if error.message != expectedMessage then
    throw s!"{label}: expected message={expectedMessage}, got {(toJson response).compress}"
  pure error

def requireResponseResult (label : String) (resp : Beam.Broker.Response) : Except String Json := do
  match resp with
  | .successResult result .. => pure result
  | .errorResult .. => throw s!"{label}: expected result payload, got {(toJson resp).compress}"

def requireErrorData (label : String) (err : Beam.Broker.Error) : Except String Json := do
  match err.data? with
  | some data => pure data
  | none => throw s!"{label}: expected error data, got {(toJson err).compress}"

end Pure

def requireErrorCode (label code : String) (response : Beam.Broker.Response) : IO Beam.Broker.Error :=
  IO.ofExcept (Pure.requireErrorCode label code response)

def requireError (label code message : String) (response : Beam.Broker.Response) :
    IO Beam.Broker.Error :=
  IO.ofExcept (Pure.requireError label code message response)

def requireResponseResult (label : String) (response : Beam.Broker.Response) : IO Json :=
  IO.ofExcept (Pure.requireResponseResult label response)

def requireErrorData (label : String) (error : Beam.Broker.Error) : IO Json :=
  IO.ofExcept (Pure.requireErrorData label error)

/-- `requireErrorCode` returns the error with exactly the expected code, and names the response
it rejects. -/
@[beam_case pure "broker.assert.error-code"]
def exactErrorAssertions : Except String Unit := do
  let wrong : Beam.Broker.Response := .errorResult {
    error := { code := "-32602", message := "fixture" }
  }
  for code in #["contentModified", "requestCancelled", "workerExited", "invalidParams"] do
    let response : Beam.Broker.Response := .errorResult { error := { code, message := "fixture" } }
    let error ← Pure.requireErrorCode s!"error assertion accepts {code}" code response
    BeamTest.Assert.Pure.require s!"error assertion for {code} returned the error" (error.message == "fixture")
    match Pure.requireErrorCode "other" code wrong with
    | .ok _ => throw s!"error assertion accepted -32602 when expecting {code}"
    | .error message =>
        BeamTest.Assert.Pure.require s!"rejection for {code} named the response: {message}"
          (message == s!"other: expected code={code}, got {(toJson wrong).compress}")

def testWorkspaceId : Beam.Broker.WorkspaceId :=
  "beam-test-project"

/-- Keep test broker requests bounded without imposing production-scale timing assumptions. -/
def testBrokerRequestTimeoutMs : Nat :=
  120000

/-- Raw reads for EOF fixtures. The caller abandons the connection on timeout or failure. -/
def receiveSocketBytes (client : Beam.Broker.Transport.Connection) (size : Nat) :
    IO (Option ByteArray) := do
  let .tcp socket _ := client
  let received ← Std.Internal.UV.TCP.Socket.recv? socket size.toUInt64
  let some (some result) ← Beam.waitTaskWithTimeout received.result? 2000
    | throw <| IO.userError "output peer read did not complete"
  IO.ofExcept result

/-- Whether bytes left after the last consumed frame form complete frames: `<length>\n<body>`
repeated, with every body present. Anything else is a partial or malformed frame. -/
private partial def completeFrames (bytes : ByteArray) (offset : Nat := 0) : Bool :=
  if offset == bytes.size then true
  else
    let header := (List.range (min 21 (bytes.size - offset))).find? fun i => bytes[offset + i]! == 10
    match header with
    | none => false
    | some headerSize =>
        match (String.fromUTF8? (bytes.extract offset (offset + headerSize))).bind (·.toNat?) with
        | some length =>
            let next := offset + headerSize + 1 + length
            headerSize > 0 && next ≤ bytes.size && completeFrames bytes next
        | none => false

private inductive PeerEnd where
  | eof
  | failed (error : IO.Error)
  | stillOpen

/--
Require the peer to close the connection exactly at the frame boundary already consumed. Buffered
unread bytes count as sent after that boundary. Report what the peer did instead: complete extra
frames, a partial or malformed frame, a failed connection such as a reset, or no close by the deadline.
The caller abandons the connection after a failure.
-/
def requirePeerEof (client : Beam.Broker.Transport.Connection) (timeoutMs : Nat := 2000) : IO Unit := do
  let .tcp socket pending := client
  let deadline := (← IO.monoNanosNow) + timeoutMs * 1000000
  let mut tail := Beam.Broker.Transport.Framing.Buffer.unreadBytes (← pending.get)
  let mut peerEnd := PeerEnd.stillOpen
  -- Bound the evidence; a peer that keeps sending is reported once this much has arrived.
  while tail.size < 65536 do
    let remainingMs := (deadline - (← IO.monoNanosNow)) / 1000000
    if remainingMs == 0 then break
    let received ← Std.Internal.UV.TCP.Socket.recv? socket 65536
    match ← Beam.waitTaskWithTimeout received.result? remainingMs with
    | none => break
    | some none =>
        peerEnd := .failed (IO.userError "receive promise was dropped")
        break
    | some (some (.error error)) =>
        peerEnd := .failed error
        break
    | some (some (.ok none)) =>
        peerEnd := .eof
        break
    | some (some (.ok (some bytes))) => tail := tail ++ bytes
  let afterTail := match peerEnd with
    | .eof => "then closed"
    | .failed error => s!"then failed: {error}"
    | .stillOpen => "and did not close"
  match peerEnd, tail.isEmpty with
  | .eof, true => pure ()
  | .stillOpen, true =>
      throw <| IO.userError s!"output peer neither closed nor sent bytes within {timeoutMs} ms after the last frame"
  | .failed error, true =>
      throw <| IO.userError s!"output peer connection failed instead of a clean EOF: {error}"
  | _, false =>
      let kind := if completeFrames tail then "complete extra frames" else "a partial or malformed frame"
      throw <| IO.userError
        s!"output peer sent {kind} ({tail.size} bytes) after the last frame {afterTail}"

/--
Address ordinary fixture requests to the workspace created by the broker test harness.

Tests of missing workspace identity must bypass this adapter and dispatch or send the raw request.
Optional and process-wide operations remain unscoped.
-/
def inFixtureWorkspace (req : Beam.Broker.Request) : Beam.Broker.Request :=
  match req.op.workspaceScope with
  | .required =>
      if req.workspaceId?.isSome || req.handle?.isSome then req
      else { req with workspaceId? := some testWorkspaceId }
  | .optional | .none => req

private def clientResponse
    (label : String)
    (result : Except Beam.Broker.BrokerClientFailure Beam.Broker.Response) :
    IO Beam.Broker.Response :=
  match result with
  | .ok response => pure response
  | .error failure => throw <| IO.userError s!"{label}: {failure.detail}"

def runClient (endpoint : Beam.Broker.Endpoint) (req : Beam.Broker.Request) : IO Beam.Broker.Response := do
  clientResponse "broker request failed" <|
    ← Beam.Broker.sendRequestWithCallbacksTimeoutResult endpoint (inFixtureWorkspace req)
      testBrokerRequestTimeoutMs
      (server := .standalone)

def requireFileProgress (label : String) (resp : Beam.Broker.Response) :
    IO Beam.Broker.SyncFileProgress := do
  let some progress := resp.fileProgress?
    | throw <| IO.userError s!"expected {label} to include top-level fileProgress"
  pure progress

def requireSyncFileResult
    (label : String)
    (payload : Json) : IO Beam.Broker.SyncFileResult := do
  match fromJson? payload with
  | .ok result => pure result
  | .error err => throw <| IO.userError s!"{label}: failed to decode sync result: {err}"

def requireUpdateFileResult
    (label : String)
    (payload : Json) : IO Beam.Broker.UpdateFileResult := do
  match fromJson? payload with
  | .ok result => pure result
  | .error err => throw <| IO.userError s!"{label}: failed to decode update result: {err}"

def expectNoReplayDiagnosticsField (label : String) (payload : Json) : IO Unit := do
  match payload.getObjVal? "diagnostics" with
  | .ok diagnostics =>
      match diagnostics.getObjVal? "items" with
      | .ok items =>
          throw <| IO.userError
            s!"expected {label} payload to omit replayed diagnostics, got {items.compress}"
      | .error _ => pure ()
  | .error _ => pure ()

/--
What the production standalone client observed: every frame up to and including the first response.
The client stops and closes its connection at that response, so nothing the daemon sends after it is
observed here. A raw exchange followed by `requirePeerEof` checks the connection end.
-/
structure StreamUntilResponse where
  messages : Array Beam.Broker.StreamMessage
  response : Beam.Broker.Response

def runBrokerStreamUntilResponse
    (endpoint : Beam.Broker.Endpoint)
    (req : Beam.Broker.Request) : IO StreamUntilResponse := do
  let messagesRef ← IO.mkRef #[]
  match ← Beam.Broker.sendRequestWithStreamTimeoutResult endpoint (inFixtureWorkspace req)
      testBrokerRequestTimeoutMs (server := .standalone) fun message =>
      messagesRef.modify (·.push message) with
  | .ok response => pure { messages := ← messagesRef.get, response }
  | .error failure =>
      throw <| IO.userError s!"broker stream request failed: {failure.detail}"

def expectStreamClientRequestId
    (label : String)
    (messages : Array Beam.Broker.StreamMessage)
    (expected : Option String) : IO Unit := do
  messages.forM fun message =>
    unless message.clientRequestId? == expected do
      throw <| IO.userError
        s!"expected every {label} stream envelope to carry request id {expected}, got {(toJson message).compress}"

def requireAnyStreamDiagnostics
    (label : String)
    (messages : Array Beam.Broker.StreamMessage) : IO (Array Beam.Broker.StreamDiagnostic) := do
  let diagnostics := messages.filterMap fun
    | .diagnostic _ diagnostic => some diagnostic
    | _ => none
  if diagnostics.isEmpty then
    throw <| IO.userError s!"expected {label} to stream diagnostics, got {(toJson messages).compress}"
  pure diagnostics

def requireAnyStreamFileProgress
    (label : String)
    (messages : Array Beam.Broker.StreamMessage) : IO (Array Beam.Broker.SyncFileProgress) := do
  let progress := messages.filterMap fun
    | .fileProgress _ progress => some progress
    | _ => none
  if progress.isEmpty then
    throw <| IO.userError s!"expected {label} to stream fileProgress, got {(toJson messages).compress}"
  pure progress

def expectDiagnosticsForPath
    (label path : String)
    (diagnostics : Array Beam.Broker.StreamDiagnostic) : IO Unit := do
  unless diagnostics.all (fun diagnostic => diagnostic.path == path) do
    throw <| IO.userError s!"expected {label} diagnostics for {path}, got {(toJson diagnostics).compress}"

def expectNonErrorDiagnosticsForPath
    (label path : String)
    (diagnostics : Array Beam.Broker.StreamDiagnostic) : IO Unit := do
  unless diagnostics.all (fun diagnostic =>
      diagnostic.path == path && diagnostic.severity? != some .error) do
    throw <| IO.userError
      s!"expected {label} non-error diagnostics for {path}, got {(toJson diagnostics).compress}"

def expectWarningDiagnosticPresent
    (label : String)
    (diagnostics : Array Beam.Broker.StreamDiagnostic) : IO Unit := do
  unless diagnostics.any (fun diagnostic => diagnostic.severity? == some .warning) do
    throw <| IO.userError
      s!"expected {label} diagnostics to include at least one warning, got {(toJson diagnostics).compress}"

/-- A stale-version rejection. Its message names a disk change exactly when the request saw one;
`broker.document-state.version-mismatch-message` owns the message text. -/
def expectVersionMismatch (label : String) (response : Beam.Broker.Response)
    (requested accepted : Nat) (observedDiskChange := false) : IO Unit := do
  let error ← requireErrorCode label "contentModified" response
  BeamTest.Assert.require s!"{label}: disk change named iff observed: {error.message}"
    (error.message.endsWith "; source changed on disk since its last synchronization" ==
      observedDiskChange)
  let data ← requireErrorData label error
  BeamTest.Assert.requireJsonString label "reason" "documentVersionMismatch" data
  for (field, version) in [("expectedVersion", requested), ("acceptedVersion", accepted),
      ("currentVersion", accepted)] do
    BeamTest.Assert.requireJsonInt label field (Int.ofNat version) data

end BeamTest.Broker.ClientUtil
