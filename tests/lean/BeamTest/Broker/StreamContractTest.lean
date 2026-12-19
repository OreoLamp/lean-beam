/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import BeamTest.Case
import Beam.Broker.BackendProcess
import Beam.StderrCapture
import Beam.Broker.Protocol
import Beam.Daemon.Protocol
import BeamTest.Broker.ClientUtil
import BeamTest.Fixture
import BeamTest.Broker.ProcessUtil
import Lean

open Lean

namespace BeamTest.Broker.StreamContractTest

open BeamTest.Fixture BeamTest.Broker.ClientUtil BeamTest.Broker.ProcessUtil

private abbrev capturedBrokerStdio : IO.Process.StdioConfig where
  stdin := .null
  stdout := .piped
  stderr := .piped

/-- Preserve a bounded byte tail, including output that is not valid UTF-8. -/
private def startCapturedStream (source : IO.FS.Handle) :
    IO (Beam.StderrCapture × Std.Mutex ByteArray) := do
  let tail ← Std.Mutex.new ByteArray.empty
  let capture ← Beam.StderrCapture.start source 8192 (some fun bytes => do
    tail.atomically <| modify fun previous =>
      let bytes := previous ++ bytes
      bytes.extract (bytes.size - min bytes.size 8192) bytes.size
    pure true)
  pure (capture, tail)

/-- Own a spawned broker for `act`, then stop and reap it. A failure reports the broker's state
before cleanup and the tail of its output. -/
private def withBrokerFailureEvidence
    (spawn : IO (IO.Process.Child capturedBrokerStdio))
    (act : Beam.Broker.BackendProcess → IO α) : IO α := do
  let child ← spawn
  let owner ← adoptLeanBroker child
  let captures ← try
      #[("stdout", child.stdout), ("stderr", child.stderr)].mapM fun (name, source) =>
        return (name, ← startCapturedStream source)
    catch error =>
      discard <| owner.terminate 5000
      throw error
  let outcome ← (act owner).toBaseIO
  let mut evidence := match ← owner.observe with
    | none => s!"child {owner.pid} before cleanup: still running"
    | some (.exited code) => s!"child {owner.pid} before cleanup: exited with code {code}"
    | some (.waitFailed failure) => s!"child {owner.pid} before cleanup: exit observation failed: {failure}"
  let mut issues := #[]
  if let .unconfirmed wait? signal? ← owner.terminate 5000 then
    issues := issues.push s!"cleanup did not confirm the child's exit; wait: {wait?}; signal: {signal?}"
  for (name, capture, tail) in captures do
    match ← capture.awaitCompletion with
    | .drained => pure ()
    | .sourceFailed failure => issues := issues.push s!"{name} capture failed: {failure}"
    | .pipeStillOpen => issues := issues.push s!"{name} pipe still open after cleanup"
    let text := (String.fromUTF8? (← tail.atomically get)).getD "<non-UTF-8 tail>"
    evidence := evidence ++ s!"\n{name} tail, at most 8192 bytes:\n{text}"
  finishWithIssues (outcome.mapError fun error => IO.userError s!"{error}\n{evidence}") issues

private def expectErrorCode (label code : String) (response : Beam.Broker.Response) : IO Unit :=
  discard <| IO.ofExcept (BeamTest.Broker.ClientUtil.Pure.requireErrorCode label code response)

private def syncVersion
    (endpoint : Beam.Broker.Endpoint)
    (path : String) : IO Nat := do
  let resp ← runClient endpoint {
    payload := .syncFile { path }
  }
  let result ← requireSyncFileResult s!"sync version for {path}" (← requireResponseResult "resp" resp)
  pure result.version

/-- Wait for the daemon to exit by itself and return its status. This only observes; it never signals. -/
private partial def waitForBrokerExit
    (broker : Beam.Broker.BackendProcess)
    (tries : Nat := 200) : IO UInt32 := do
  match ← broker.observe with
  | some (.exited code) => pure code
  | some (.waitFailed error) => throw error
  | none =>
    if tries == 0 then
      throw <| IO.userError "daemon remained alive after shutdown"
    else
      IO.sleep 25
      waitForBrokerExit broker (tries - 1)

/-- An accepted shutdown is graceful only if the daemon then exits with status 0 by itself. -/
private def requireGracefulExit (label : String) (broker : Beam.Broker.BackendProcess) : IO Unit := do
  let code ← waitForBrokerExit broker
  unless code == 0 do
    throw <| IO.userError s!"{label}: daemon exited with status {code} after accepting shutdown"

private def sendShutdownAndResetConnection (port : UInt16) : IO Unit := do
  let payload := (toJson Beam.Broker.Request.shutdown).compress
  let frame := s!"{payload.utf8ByteSize}\n{payload}"
  let out ← BeamTest.Fixture.output (← BeamTest.Fixture.Program.peer)
    #["tcp-send-reset", toString port.toNat, frame]
  if out.exitCode != 0 then
    throw <| IO.userError s!"failed to reset shutdown connection\n{out.stderr}"

private def checkInitialRequestErrors (endpoint : Beam.Broker.Endpoint) : IO Unit := do
  for (header?, expected) in #[(some "16777217\n", "exceeds 16777216 bytes"),
      (none, "initial request timed out")] do
    let connection ← Beam.Broker.Transport.connect endpoint
    try
      if let some header := header? then
        let .tcp socket _ := connection
        let sent ← Std.Internal.UV.TCP.Socket.send socket #[header.toUTF8]
        let some result ← IO.wait sent.result?
          | throw <| IO.userError "initial request probe lost its send result"
        IO.ofExcept result
      let deadline := (← IO.monoNanosNow) + 15000 * 1000000
      let some message ← Beam.Broker.Transport.recvMsgUntil connection deadline
        | throw <| IO.userError s!"initial request probe received no error for {expected}"
      let message : Beam.Broker.StreamMessage ← IO.ofExcept <| fromJson? (← IO.ofExcept <| Json.parse message)
      let .response none response := message
        | throw <| IO.userError "initial request failure was not an uncorrelated terminal response"
      expectErrorCode "initial request" "internalError" response
      let some error := response.error?
        | throw <| IO.userError "initial request probe received no error payload"
      unless error.data?.isNone do
        throw <| IO.userError "failure before execution claimed an unconfirmed operation"
      unless error.message.contains expected do
        throw <| IO.userError s!"expected initial request error '{expected}', got '{error.message}'"
    finally
      Beam.Broker.Transport.closeConnection connection

private def checkOversizedValidationError (endpoint : Beam.Broker.Endpoint) : IO Unit := do
  let request (field : String) := Json.mkObj [
    ("op", toJson "stats"), ("clientRequestId", toJson "r"), (field, toJson (0 : Nat))
  ]
  let overhead := (request "").compress.utf8ByteSize
  let count := Beam.Broker.Transport.maxFrameBytes - overhead
  let block := String.ofList (List.replicate 4096 'x')
  let field := String.join (List.replicate (count / 4096) block) ++
    String.ofList (List.replicate (count % 4096) 'x')
  let body := (request field).compress
  unless body.utf8ByteSize == Beam.Broker.Transport.maxFrameBytes do
    throw <| IO.userError "validation-error fixture did not reach the exact request limit"
  let connection ← Beam.Broker.Transport.connect endpoint
  try
    let deadline := (← IO.monoNanosNow) + 10000000000
    match ← Beam.Broker.Transport.sendMsgUntil connection body deadline with
    | .completed () => pure ()
    | .timedOut => throw <| IO.userError "validation-error fixture send timed out"
    let some bytes ← Beam.Broker.Transport.recvMsgUntil connection deadline
      | throw <| IO.userError "validation-error fixture received no recovery response"
    let message : Beam.Broker.StreamMessage ← IO.ofExcept <| fromJson? (← IO.ofExcept <| Json.parse bytes)
    let .response (some "r") response := message
      | throw <| IO.userError
          s!"validation-error recovery lost its short request ID; received {String.ofList (bytes.toList.take 400)}"
    expectErrorCode "oversized validation error" "internalError" response
    unless response.error?.all (·.data?.isNone) do
      throw <| IO.userError "validation-error recovery claimed an unconfirmed operation"
    requirePeerEof connection
  finally Beam.Broker.Transport.abandonConnection connection

/--
One standalone exchange read frame by frame under one absolute deadline for connect, send, and
receive, then the connection end. Unlike the production client, which stops at the first response,
this sees anything the daemon sends after its response.
-/
private def runStandaloneExchangeToEof
    (endpoint : Beam.Broker.Endpoint)
    (req : Beam.Broker.Request) : IO StreamUntilResponse := do
  let deadline := (← IO.monoNanosNow) + testBrokerRequestTimeoutMs * 1000000
  let .completed connection ← Beam.Broker.Transport.connectUntil endpoint deadline
    | throw <| IO.userError "standalone exchange did not connect before its deadline"
  try
    let .completed () ← Beam.Broker.Transport.sendMsgUntil connection
        (toJson (inFixtureWorkspace req)).compress deadline
      | throw <| IO.userError "standalone exchange did not send before its deadline"
    let mut messages := #[]
    -- Every frame is either an event or the response; the loop ends at the response.
    for _ in [0:100000] do
      let some text ← Beam.Broker.Transport.recvMsgUntil connection deadline
        | throw <| IO.userError s!"standalone exchange timed out after {messages.size} frames"
      let message : Beam.Broker.StreamMessage ← IO.ofExcept <|
        (Json.parse text >>= fromJson?).mapError (IO.userError s!"standalone exchange frame: {·}")
      messages := messages.push message
      if let .response _ response := message then
        requirePeerEof connection
        return { messages, response }
    throw <| IO.userError s!"standalone exchange received {messages.size} frames without a response"
  finally
    Beam.Broker.Transport.abandonConnection connection

private def backendCounters (endpoint : Beam.Broker.Endpoint) : IO (Nat × Nat × Nat × Nat) := do
  let stats ← requireResponseResult "runClient" (← runClient endpoint {
    Beam.Broker.Request.stats with workspaceId? := some testWorkspaceId
  })
  let session ← IO.ofExcept <| stats.getObjVal? "session"
  let metrics ← IO.ofExcept <| stats.getObjVal? "metrics"
  return (← IO.ofExcept <| session.getObjValAs? Nat "epoch",
    ← IO.ofExcept <| metrics.getObjValAs? Nat "sessionStarts",
    ← IO.ofExcept <| metrics.getObjValAs? Nat "sessionRestarts",
    ← IO.ofExcept <| metrics.getObjValAs? Nat "workerExitedCount")

private def requireOutputLimitError (label : String) (response : Beam.Broker.Response) : IO Unit := do
  expectErrorCode label "internalError" response
  let some error := response.error? | throw <| IO.userError s!"{label}: missing error"
  unless error.message == s!"Beam daemon frame exceeds {Beam.Broker.Transport.maxFrameBytes} bytes" do
    throw <| IO.userError s!"{label}: did not reach the output frame limit"
  let some data := error.data? | throw <| IO.userError s!"{label}: lost its outcome warning"
  unless (← IO.ofExcept <| data.getObjValAs? Bool "operationMayHaveCompleted") do
    throw <| IO.userError s!"{label}: claimed that the operation did not complete"

private def checkOversizedResults (endpoint : Beam.Broker.Endpoint) (root : System.FilePath) : IO Unit := do
  let text := String.join (List.replicate 4352 (String.ofList (List.replicate 4096 'x')))
  IO.FS.writeFile (root / "LargeHover.lean")
    s!"/-- {text} -/\ndef largeDoc : Nat := 1\n#check largeDoc\n"
  IO.FS.writeFile (root / "FrameLimitControl.lean") "import Lean.Elab.Command\n\ndef control : Nat := 42\n"
  let version ← syncVersion endpoint "LargeHover.lean"
  let controlVersion ← syncVersion endpoint "FrameLimitControl.lean"
  let before ← backendCounters endpoint
  let requestId := some "oversized-hover"
  let hover ← runBrokerStreamUntilResponse endpoint {
    payload := .hover { path := "LargeHover.lean", version? := some version, line := 2, character := 8 }
    clientRequestId? := requestId
  }
  expectStreamClientRequestId "oversized hover" hover.messages requestId
  requireOutputLimitError "oversized hover" hover.response
  let marker := root / "frame-limit-effect"
  let effectful ← runBrokerStreamUntilResponse endpoint {
    payload := .runAt {
      path := "FrameLimitControl.lean", version? := some controlVersion, line := 2, character := 0
      text := "run_cmd do\n" ++
        s!"  IO.FS.writeFile {repr marker.toString} \"committed\"\n" ++
        "  Lean.logInfo (String.join (List.replicate 4352 (String.ofList (List.replicate 4096 'x'))))"
    }
    clientRequestId? := some "oversized-effectful-result"
  }
  expectStreamClientRequestId "oversized effectful result" effectful.messages (some "oversized-effectful-result")
  requireOutputLimitError "oversized effectful result"
    effectful.response
  unless (← IO.FS.readFile marker) == "committed" do
    throw <| IO.userError "output-limit fixture did not commit its effect"
  -- A fresh elaboration after the failed delivery must still use the existing backend.
  let control ← requireResponseResult "runClient" (← runClient endpoint {
    payload := .runAt {
      path := "FrameLimitControl.lean", version? := some controlVersion, line := 2, character := 0
      text := "#check Nat"
    }
  })
  unless (← IO.ofExcept <| control.getObjValAs? Bool "success") &&
      (← backendCounters endpoint) == before do
    throw <| IO.userError "oversized results disrupted the existing Lean backend"

/-- A failing body reports the child's state and output, and leaves no child running. -/
@[beam_case inprocess "broker.fixture.failure-evidence"]
def checkFailureEvidence : IO Unit := withScratchDir fun root => do
  let marker := root / "ready"
  let ownerRef ← IO.mkRef (none : Option Beam.Broker.BackendProcess)
  let spawn := do
    BeamTest.Fixture.spawn (← BeamTest.Fixture.Program.peer) (stdio := capturedBrokerStdio) (setsid := true)
      #["out", "child stdout without newline", "err", "child stderr without newline",
        "write", marker.toString, "ready", "sleep", "60000"]
  let outcome ← (withBrokerFailureEvidence spawn fun owner => do
    ownerRef.set (some owner)
    unless ← waitForPath marker do
      throw <| IO.userError "the child was not ready"
    throw <| IO.userError "controlled failure" : IO Unit).toBaseIO
  let .error error := outcome
    | throw <| IO.userError "the body's failure was lost"
  for expected in ["controlled failure", "before cleanup: still running", "child stdout without newline",
      "child stderr without newline"] do
    unless error.toString.contains expected do
      throw <| IO.userError s!"the failure omitted '{expected}': {error}"
  let some owner ← ownerRef.get
    | throw <| IO.userError "the child was not spawned"
  match ← owner.observe with
  | some (.exited _) => pure ()
  | _ => throw <| IO.userError "the failure left its child running"

private def withStandaloneDaemon (stem : String) (needsWorker : Bool)
    (check : System.FilePath → Beam.Broker.DaemonIdentity → Beam.Broker.Endpoint →
      Beam.Broker.BackendProcess → IO Unit)
    (extraArgs : Array String := #[]) : IO Unit :=
  withScratchDir fun scratch => do
    let root := scratch / stem
    if needsWorker then
      copySaveProjectFixture root
    else
      IO.FS.createDirAll root
    let portFile := scratch / "bound-port"
    let identity : Beam.Broker.DaemonIdentity := {
      daemonId := "stream-contract-generation"
      configHash := "stream-contract-config"
    }
    let spawn := if needsWorker then
      spawnLeanBroker portFile root (identity? := some identity) (stdio := capturedBrokerStdio)
    else do
      -- A decoder, stats, or shutdown request has no reason to resolve or start Lean.
      let plugin := scratch / "unused-plugin"
      IO.FS.writeFile plugin ""
      spawnLeanBrokerWithPlugin portFile root plugin (leanCmd := (root / "unexpected-lean").toString)
        (identity? := some identity) (stdio := capturedBrokerStdio) (extraArgs := extraArgs)
    withBrokerFailureEvidence spawn fun broker => do
      let endpoint ← waitForBoundBroker portFile broker
      -- A daemon the case left running, even by failing, stops through its own shutdown, which
      -- settles its Lean processes. Killed instead, on Windows they end after it, still holding the
      -- scratch.
      withFixtureCleanup (check root identity endpoint broker) do
        if (← broker.observe).isNone then
          discard <| requireResponseResult "shutdown after the case"
            (← runClient endpoint Beam.Broker.Request.shutdown)
          requireGracefulExit "shutdown after the case" broker

@[beam_case process "broker.daemon.request-rejection" needs "loopback"]
def checkRequestRejection : IO Unit :=
  withStandaloneDaemon "daemon-request-rejection" false (extraArgs := #["--initial-request-timeout-ms", "600"])
      fun _ _ endpoint _ => checkInitialRequestErrors endpoint

/-- Under the daemon's own initial-request deadline: receiving a full-size frame under load can
outlast the short deadline `request-rejection` sets, which answers without the request's ID. -/
@[beam_case process "broker.daemon.oversized-validation-error" needs "loopback"]
def checkOversizedRequestRejection : IO Unit :=
  withStandaloneDaemon "daemon-oversized-validation-error" false
      fun _ _ endpoint _ => checkOversizedValidationError endpoint

@[beam_case process "broker.daemon.generation" needs "loopback"]
def checkGeneration : IO Unit :=
  withStandaloneDaemon "daemon-generation" false fun root identity endpoint _ => do
    match ← Beam.Daemon.standaloneDaemonGenerationStatus endpoint testWorkspaceId root identity with
    | .exact => pure ()
    | status =>
        throw <| IO.userError
          s!"daemon did not report its expected generation identity: {repr status}"
    for mismatched in #[
        { identity with daemonId := identity.daemonId ++ "-other" },
        { identity with configHash := identity.configHash ++ "-other" }
      ] do
      match ← Beam.Daemon.standaloneDaemonGenerationStatus endpoint testWorkspaceId root mismatched with
      | .wrongGeneration _ => pure ()
      | status =>
          throw <| IO.userError s!"daemon generation mismatch was classified as {repr status}"
    let otherRoot := root / "other-root"
    IO.FS.createDirAll otherRoot
    match ← Beam.Daemon.standaloneDaemonGenerationStatus endpoint testWorkspaceId otherRoot identity with
    | .wrongRoot _ => pure ()
    | status =>
        throw <| IO.userError s!"daemon root mismatch was classified as {repr status}"

@[beam_case process "broker.daemon.shutdown-acknowledgement" needs "loopback"]
def checkShutdownAcknowledgement : IO Unit :=
  withStandaloneDaemon "daemon-shutdown-ack" false fun _ _ endpoint broker => do
    discard <| requireResponseResult "runClient" (← runClient endpoint Beam.Broker.Request.shutdown)
    requireGracefulExit "shutdown after its acknowledgement" broker

/-- A connection accepted before the shutdown is still served while the daemon exits: the Lean
runtime starts no pool task after `main` returns, so nothing may be left to run then. -/
@[beam_case process "broker.daemon.accepted-request-at-exit" needs "loopback"]
def checkAcceptedRequestAtExit : IO Unit :=
  withStandaloneDaemon "daemon-accepted-at-exit" false fun _ _ endpoint broker => do
    let accepted ← Beam.Broker.Transport.connect endpoint
    try
      let stopped ← runStandaloneExchangeToEof endpoint Beam.Broker.Request.shutdown
      discard <| requireResponseResult "shutdown" stopped.response
      -- A `main` that does not wait for `accepted` returns after the root watcher's last 250 ms poll.
      -- Nothing announces that, so a short wait can only miss the defect, never fail a good daemon.
      IO.sleep 500
      Beam.Broker.Transport.sendMsg accepted (toJson Beam.Broker.Request.shutdown).compress
      let some text ← Beam.Broker.Transport.recvMsgUntil accepted ((← IO.monoNanosNow) + 10000 * 1000000)
        | throw <| IO.userError "daemon never answered a connection it had accepted before its shutdown"
      let Beam.Broker.StreamMessage.response _ response ← IO.ofExcept <| Json.parse text >>= fromJson?
        | throw <| IO.userError s!"expected one response, got {text}"
      discard <| requireResponseResult "accepted request" response
      requirePeerEof accepted
    finally
      Beam.Broker.Transport.abandonConnection accepted
    requireGracefulExit "shutdown with an accepted connection" broker

/-- A shutdown whose acknowledgement meets a reset connection still stops the daemon. The client
resets right after sending; POSIX keeps received data readable after a reset, while Windows discards
what the daemon has not yet read, so there the shutdown itself can be lost. -/
@[beam_case process "broker.daemon.shutdown-after-reset" needs "loopback" on posix]
def checkShutdownAfterReset : IO Unit :=
  withStandaloneDaemon "daemon-shutdown-reset" false fun root identity endpoint broker => do
    let .tcp port := endpoint
    sendShutdownAndResetConnection port
    requireGracefulExit "shutdown whose acknowledgement hit a reset connection" broker
    match ← Beam.Daemon.standaloneDaemonGenerationStatus endpoint testWorkspaceId root identity with
    | .probeFailed { cause := .transport .connect _, .. } => pure ()
    | status =>
        throw <| IO.userError s!"stopped daemon was classified as {repr status}"

-- These cases cross both the daemon wire and a real worker. Their observables
-- require the actual daemon to deliver (or fail to deliver) output from actual work.
@[beam_case process "broker.daemon.oversized-delivery" needs "loopback"]
def checkOversizedDelivery : IO Unit :=
  withStandaloneDaemon "daemon-oversized-delivery" true fun root _ endpoint _ =>
    checkOversizedResults endpoint root

@[beam_case process "broker.daemon.live-stream" needs "loopback"
    bug "T1-5 N2" "expected sync_file diagnostics for SaveSmoke/B.lean" in windows]
def checkDaemonStream : IO Unit :=
  withStandaloneDaemon "daemon-live-stream" true fun root _ endpoint _ => do
    writeSaveWarningFile root "-- broker stream sync"
    let syncRequestId := some "broker-stream-sync"
    -- The representative raw exchange: request ID on every frame, events before one response, then EOF.
    let syncStream ← runStandaloneExchangeToEof endpoint {
      payload := .syncFile {
        path := "SaveSmoke/B.lean"
        diagnosticScope? := some .all
      }
      clientRequestId? := syncRequestId
    }
    expectStreamClientRequestId "sync_file" syncStream.messages syncRequestId
    let syncResp := syncStream.response
    discard <| requireFileProgress "sync_file terminal response" syncResp
    let syncPayload ← requireResponseResult "syncResp" syncResp
    expectNoReplayDiagnosticsField "sync_file" syncPayload
    let syncResult ← requireSyncFileResult "sync_file" syncPayload
    if syncResult.version != 1 then
      throw <| IO.userError s!"expected sync_file version 1, got {syncResult.version}"
    if !syncResult.readiness.saveReady then
      throw <| IO.userError s!"expected sync_file saveReady = true, got {(toJson syncResult).compress}"
    if syncResult.readiness.blockingErrorCount != 0 then
      throw <| IO.userError
        s!"expected sync_file blocking error count = 0, got {(toJson syncResult).compress}"
    let syncProgress := ← requireAnyStreamFileProgress "sync_file" syncStream.messages
    let some syncLast := syncProgress.back?
      | throw <| IO.userError "expected sync_file fileProgress tail"
    if !syncLast.done then
      throw <| IO.userError s!"expected sync_file final fileProgress to be done, got {(toJson syncLast).compress}"
    let syncDiagnostics ← requireAnyStreamDiagnostics "sync_file" syncStream.messages
    expectDiagnosticsForPath "sync_file" "SaveSmoke/B.lean" syncDiagnostics

    let syncReplyStream ← runBrokerStreamUntilResponse endpoint {
      payload := .syncFile {
        path := "SaveSmoke/B.lean"
        diagnosticScope? := some .all
        diagnosticsInResult? := some true
      }
    }
    let syncReplyResp := syncReplyStream.response
    let syncReplyPayload ← requireResponseResult "syncReplyResp" syncReplyResp
    let syncReplyResult ← requireSyncFileResult "sync_file include diagnostics" syncReplyPayload
    let some replyDiagnostics := syncReplyResult.diagnostics.items?
      | throw <| IO.userError "expected sync_file final diagnostic items"
    if replyDiagnostics.isEmpty then
      throw <| IO.userError
        s!"expected sync_file include diagnostics to replay diagnostics, got {syncReplyPayload.compress}"
    expectDiagnosticsForPath "sync_file include diagnostics" "SaveSmoke/B.lean" replyDiagnostics
    expectWarningDiagnosticPresent "sync_file include diagnostics" replyDiagnostics

    writeSaveWarningFile root "-- broker stream save"
    let saveStream ← runBrokerStreamUntilResponse endpoint {
      payload := .saveOlean {
        path := "SaveSmoke/B.lean"
        diagnosticScope? := some .all
      }
    }
    let saveResp := saveStream.response
    let savePayload ← requireResponseResult "saveResp" saveResp
    expectNoReplayDiagnosticsField "save_olean" savePayload
    let saveVersion ← IO.ofExcept <| savePayload.getObjValAs? Nat "version"
    if saveVersion != 2 then
      throw <| IO.userError s!"expected save_olean version 2, got {saveVersion}"
    let saveDiagnostics ← requireAnyStreamDiagnostics "save_olean" saveStream.messages
    expectNonErrorDiagnosticsForPath "save_olean" "SaveSmoke/B.lean" saveDiagnostics

    writeSaveWarningFile root "-- broker stream close-save"
    let closeStream ← runBrokerStreamUntilResponse endpoint {
      payload := .close {
        path := "SaveSmoke/B.lean"
        saveArtifacts? := some true
        diagnosticScope? := some .all
      }
    }
    let closeResp := closeStream.response
    let closePayload ← requireResponseResult "closeResp" closeResp
    expectNoReplayDiagnosticsField "close-save" closePayload
    let closed ← IO.ofExcept <| closePayload.getObjValAs? Bool "closed"
    if !closed then
      throw <| IO.userError s!"expected close-save payload to report closed = true, got {closePayload.compress}"
    let savedPayload ← IO.ofExcept <| closePayload.getObjVal? "saved"
    let closeVersion ← IO.ofExcept <| savedPayload.getObjValAs? Nat "version"
    if closeVersion != 3 then
      throw <| IO.userError s!"expected close-save saved version 3, got {closeVersion}"
    let closeDiagnostics ← requireAnyStreamDiagnostics "close-save" closeStream.messages
    expectNonErrorDiagnosticsForPath "close-save" "SaveSmoke/B.lean" closeDiagnostics

end BeamTest.Broker.StreamContractTest
