/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import BeamTest.Case
import Beam.Cli.Broker
import BeamTest.Cli.Support

/-! The CLI's broker client over loopback: delivery evidence, timeouts, cancellation and greetings. -/

open Lean
open BeamTest.Assert (failureMessage require requireFailure requireJsonNull requireJsonString requireFieldAbsent)
open BeamTest.Fixture (symlink snapshot withScratchDir)
open BeamTest.Cli.Support

namespace BeamTest.Cli.BrokerClientTest

private def projectDaemonClientForTest
    (endpoint : Beam.Broker.Transport.Endpoint)
    (controlDir : System.FilePath) : Beam.Cli.ProjectDaemonClient := {
  endpoint
  identity := { daemonId := "test-generation", configHash := "test-config" }
  capability := "test-capability"
  workspaceId := Beam.Cli.projectDaemonWorkspaceId
  controlDir
}

private def requireJsonStringContains (label field needle : String) (json : Json) : IO Unit := do
  let actual ← IO.ofExcept <| json.getObjValAs? String field
  require s!"{label}: expected {field} to contain {needle}, got {actual}" (actual.contains needle)

private def closeAcceptedConnection (listener : Beam.Broker.Transport.Listener) : IO Unit := do
  let conn ← Beam.Broker.Transport.accept listener
  try
    Beam.Broker.Transport.sendMsg conn <| toJson (Beam.Broker.ServerHello.current {
      daemonId := "test-generation"
      configHash := "test-config"
    }) |>.compress
    -- Read the complete request before closing so the client failure is deterministically on the
    -- receive boundary. The operating system may still describe that close as EOF or ECONNRESET.
    discard <| Beam.Broker.Transport.recvMsg conn
  finally
    Beam.Broker.Transport.closeConnection conn

private def holdAcceptedConnection
    (listener : Beam.Broker.Transport.Listener)
    (release : IO.Promise Unit) : IO Unit := do
  let conn ← Beam.Broker.Transport.accept listener
  try
    let some _ ← IO.wait release.result?
      | throw <| IO.userError "silent endpoint release promise dropped"
    pure ()
  finally
    Beam.Broker.Transport.closeConnection conn

private def withClosingBrokerEndpoint
    (act : Beam.Broker.Transport.Endpoint → IO α) : IO α := do
  withBrokerListener (backlog := 1) fun listener endpoint => do
    let acceptTask ← Beam.dedicatedTask <| closeAcceptedConnection listener
    try
      act endpoint
    finally
      -- Cancel a still-pending accept before joining it when `act` fails before connecting.
      Beam.Broker.Transport.closeListener listener
      discard <| IO.wait acceptTask

/-- Exercise the actual framing boundary: a greeting failure must not look like a lost reply. -/
@[beam_case inprocess "cli.broker-client.request-delivery-evidence" needs "loopback"]
private def checkRequestDeliveryEvidence : IO Unit := do
  let identity : Beam.Broker.DaemonIdentity := { daemonId := "delivery", configHash := "delivery" }
  let receipt := Beam.Broker.Response.success <| Json.mkObj [("fixtureReceipt", toJson true)]
  for mode in #["greeting", "lost", "invalid", "timeout", "callback"] do
    withBrokerListener fun listener endpoint => do
      let release ← IO.Promise.new
      let submitted ← IO.mkRef false
      let server ← Beam.dedicatedTask do
        let conn ← Beam.Broker.Transport.accept listener
        try
          unless mode == "greeting" do
            Beam.Broker.Transport.sendMsg conn <| (toJson <| Beam.Broker.ServerHello.current identity).compress
            discard <| Beam.Broker.Transport.recvMsg conn
            submitted.set true
            if mode == "invalid" then Beam.Broker.Transport.sendMsg conn "invalid JSON"
            if mode == "callback" then
              Beam.Broker.Transport.sendMsg conn <| (toJson <| Beam.Broker.StreamMessage.response none receipt).compress
            if mode == "timeout" then discard <| IO.wait release.result?
        finally Beam.Broker.Transport.closeConnection conn
      try
        let outcome ← Beam.Broker.sendRequestWithStreamTimeoutResult endpoint
          { payload := .saveOlean { path := "Main.lean" } }
          -- One deadline covers connecting, the greeting and sending too, so a short one can expire
          -- before the request is sent. Only `timeout` waits it out.
          (if mode == "timeout" then 1000 else 10000)
          (fun _ => if mode == "callback" then throw <| IO.userError "controlled terminal callback" else pure ())
          (.wrapper identity)
        let .error failure := outcome
          | throw <| IO.userError s!"{mode}: expected delivery failure"
        let expectedCause := match mode, failure.cause with
          | "greeting", .transport .receive _ | "lost", .transport .receive _
          | "invalid", .invalidResponse _ | "timeout", .requestTimeout _
          | "callback", .streamCallback _ => true
          | _, _ => false
        require s!"{mode}: preserve the original typed cause" expectedCause
        let cli := Beam.Cli.CliFailure.client failure failure.detail (some "delivery-id")
        require "delivery errors retain correlation" (cli.clientRequestId? == some "delivery-id")
        match failure.delivery with
        | .notSent =>
            require "only the greeting failed before submission" (mode == "greeting" && !(← submitted.get))
            require "greeting failure must not claim uncertainty" cli.failure.error.data?.isNone
        | .unconfirmed =>
            require "lost/invalid/timed out replies follow submission"
              ((mode == "lost" || mode == "invalid" || mode == "timeout") && (← submitted.get))
            let data := cli.failure.error.data?.getD Json.null
            require "post-send uncertainty is machine readable"
              ((data.getObjValAs? Bool "operationMayHaveCompleted").toOption == some true)
            requireSubstring "post-send uncertainty" "operation may have completed" cli.failure.error.message
        | .responseReceived response =>
            require "terminal callback failure retains its exact response"
              (mode == "callback" && (toJson response).compress == (toJson receipt).compress)
            let data := cli.failure.error.data?.getD Json.null
            require "known response is retained in CLI data"
              ((data.getObjVal? "operationResponse").toOption.map Json.compress == some (toJson receipt).compress)
            require "known response is not replaced by uncertainty"
              (data.getObjVal? "operationMayHaveCompleted").toOption.isNone
      finally
        release.resolve ()
        IO.ofExcept (← IO.wait server)

@[beam_case inprocess "cli.broker-client.silent-endpoint-probe-timeout" needs "loopback"]
private def checkSilentEndpointProbeTimeout : IO Unit := withScratchDir fun root => do
  withBrokerListener fun listener endpoint => do
    let release ← IO.Promise.new
    let serverTask ← Beam.dedicatedTask <|
      holdAcceptedConnection listener release
    try
      let identity : Beam.Broker.DaemonIdentity := {
        daemonId := "silent-endpoint"
        configHash := "silent-endpoint"
      }
      match ← Beam.Daemon.daemonGenerationStatus endpoint
          Beam.Cli.projectDaemonWorkspaceId root identity
          "test-capability" 50 with
      | .probeFailed { cause := .requestTimeout timeoutMs, .. } =>
          require "silent endpoint should preserve its typed request timeout"
            (timeoutMs == 50)
      | .probeFailed failure =>
          throw <| IO.userError s!"silent endpoint reported {repr failure}"
      | status =>
          throw <| IO.userError s!"silent endpoint was classified as {repr status}"
    finally
      release.resolve ()
      match ← IO.wait serverTask with
      | .ok () => pure ()
      | .error err => throw err

@[beam_case inprocess "cli.broker-client.silent-shutdown-timeout" needs "loopback"]
private def checkSilentShutdownTimeout : IO Unit := do
  withBrokerListener fun listener endpoint => do
    let release ← IO.Promise.new
    let serverTask ← Beam.dedicatedTask <|
      holdAcceptedConnection listener release
    try
      match ← Beam.Cli.requestDaemonShutdown endpoint
          { daemonId := "silent-endpoint", configHash := "silent-endpoint" }
          "test-capability" 50 with
      | .error { cause := .requestTimeout timeoutMs, .. } =>
          require "silent shutdown should preserve its typed request timeout" (timeoutMs == 50)
      | .error failure =>
          throw <| IO.userError s!"silent shutdown reported {repr failure}"
      | .ok response =>
          throw <| IO.userError s!"silent shutdown returned {toJson response}"
    finally
      release.resolve ()
      match ← IO.wait serverTask with
      | .ok () => pure ()
      | .error err => throw err

private def serveDisconnectCancelledPlainRequest
    (listener : Beam.Broker.Transport.Listener)
    (requestObserved : IO.Promise Unit) : IO Unit := do
  let requestConn ← Beam.Broker.Transport.accept listener
  try
    Beam.Broker.Transport.sendMsg requestConn <| toJson (Beam.Broker.ServerHello.current {
      daemonId := "test-generation"
      configHash := "test-config"
    }) |>.compress
    let requestText ← Beam.Broker.Transport.recvMsg requestConn
    let requestJson ← IO.ofExcept <| Json.parse requestText
    let _request : Beam.Broker.Request ← IO.ofExcept <| fromJson? requestJson
    requestObserved.resolve ()
    requireFailure "interrupted wrapper request left its connection open" "connection closed"
      (Beam.Broker.Transport.recvMsg requestConn)
  finally
    Beam.Broker.Transport.closeConnection requestConn

@[beam_case inprocess "cli.broker-client.plain-task-cancellation" needs "loopback"]
private def checkPlainBrokerTaskCancellation : IO Unit := withScratchDir fun root => do
  withBrokerListener fun listener endpoint => do
    let requestObserved ← IO.Promise.new
    let serverTask ← Beam.dedicatedTask <|
      serveDisconnectCancelledPlainRequest listener requestObserved
    let requestTask ← Beam.dedicatedTask <|
      (Beam.Cli.requestBroker root
        (projectDaemonClientForTest endpoint root) Beam.Broker.Request.stats).run
    let some _ ← IO.wait requestObserved.result?
      | throw <| IO.userError "plain wrapper request observation promise dropped"
    IO.cancel requestTask
    match ← IO.wait requestTask with
    | .ok (.error failure) =>
        require "plain wrapper cancellation must retain its code and exit status"
          (failure.failure.error.code == "requestCancelled" && failure.exitCode == 130)
    | .ok (.ok response) =>
        throw <| IO.userError s!"interrupted plain wrapper request returned {toJson response}"
    | .error err => throw err
    match ← IO.wait serverTask with
    | .ok () => pure ()
    | .error err => throw err

private def interruptionGateTimeoutMs : Nat := 20000

/-- Gate cancellation on an observed connection or request byte, never on elapsed time. -/
private def serveInterruptionGate
    (listener : Beam.Broker.Transport.Listener)
    (identity : Beam.Broker.DaemonIdentity)
    (submit : Bool)
    (entered release : IO.Promise Unit) : IO Unit := do
  let conn ← Beam.Broker.Transport.accept listener
  try
    if submit then
      Beam.Broker.Transport.sendMsg conn <|
        toJson (Beam.Broker.ServerHello.current identity) |>.compress
      let .tcp socket _ := conn
      let received ← Std.Internal.UV.TCP.Socket.recv? socket 1
      let received? ← try
          Beam.waitTaskWithTimeout received.result? interruptionGateTimeoutMs
        finally
          -- A timed-out native read must not remain attached to this socket.
          Std.Internal.UV.TCP.Socket.cancelRecv socket
      let some (some received) := received?
        | throw <| IO.userError "request-byte observation did not complete within its bound"
      let some bytes ← IO.ofExcept received
        | throw <| IO.userError "client disconnected before submitting its request"
      require "request submission must begin with a frame header"
        (bytes.size == 1 && bytes[0]! >= 48 && bytes[0]! <= 57)
      -- Leave the large request body unread so the transport can remain blocked.
    entered.resolve ()
    let some _ ← IO.wait release.result?
      | throw <| IO.userError "interruption gate release promise dropped"
    pure ()
  finally
    Beam.Broker.Transport.closeConnection conn

@[beam_case inprocess "cli.broker-client.send-interruption" needs "loopback"]
private def checkBrokerSendInterruption : IO Unit := do
  let largeText := String.ofList (List.replicate (8 * 1024 * 1024) 'x')
  for submit in [false, true] do
    withBrokerListener fun listener endpoint => do
      let identity : Beam.Broker.DaemonIdentity := {
        daemonId := "test-generation"
        configHash := "test-config"
      }
      let entered ← IO.Promise.new
      let release ← IO.Promise.new
      let interrupted ← IO.mkRef false
      let serverTask ← Beam.dedicatedTask <|
        serveInterruptionGate listener identity submit entered release
      let clientTask ← Beam.dedicatedTask <|
        Beam.Broker.sendRequestWithCallbacksInterruptiblyResult endpoint {
          payload := .runAt {
            path := "Secret.lean"
            version? := some 1
            line := 0
            character := 0
            text := if submit then largeText else "#check Nat"
          }
          workspaceId? := some Beam.Cli.projectDaemonWorkspaceId
          clientRequestId? := some "interrupted-send"
          daemonCapability? := some "test-capability"
        } interrupted.get (server := .wrapper identity)
      let result? ← try
          let some (some _) ← Beam.waitTaskWithTimeout entered.result? interruptionGateTimeoutMs
            | throw <| IO.userError "client did not reach its interruption gate within the bound"
          interrupted.set true
          Beam.waitTaskWithTimeout clientTask 2000
        finally
          interrupted.set true
          release.resolve ()
      let serverResult ← IO.wait serverTask
      let some result := result?
        | throw <| IO.userError "interrupt did not release the Beam client"
      match result with
      | .ok (.error failure@{ cause := .interrupted, .. }) =>
          let cli := Beam.Cli.CliFailure.client failure failure.detail
          require "interruption preserves cancellation exit" (cli.exitCode == 130)
          if submit then
            require "observed request bytes establish unconfirmed delivery"
              (match failure.delivery with | .unconfirmed => true | _ => false)
            require "partial-send interruption retains uncertainty"
              (((cli.failure.error.data?.getD Json.null).getObjValAs? Bool "operationMayHaveCompleted").toOption == some true)
          else
            require "interruption before the greeting retains not-sent evidence"
              (match failure.delivery with | .notSent => true | _ => false)
            require "pre-send interruption must not claim an operation may have completed"
              cli.failure.error.data?.isNone
      | .ok (.error failure) =>
          throw <| IO.userError s!"client reported {repr failure} instead of interruption"
      | .ok (.ok response) =>
          throw <| IO.userError s!"interrupted client unexpectedly returned {toJson response}"
      | .error err => throw err
      IO.ofExcept serverResult

private def serveWrongDaemonGreeting
    (listener : Beam.Broker.Transport.Listener) : IO Bool := do
  let conn ← Beam.Broker.Transport.accept listener
  try
    Beam.Broker.Transport.sendMsg conn <| toJson (Beam.Broker.ServerHello.current {
      daemonId := "wrong-generation"
      configHash := "wrong-config"
    }) |>.compress
    let deadline := (← IO.monoNanosNow) + 500 * 1000000
    let requestSeen ←
      try
        pure (← Beam.Broker.Transport.recvMsgUntil conn deadline).isSome
      catch error =>
        -- The client may close as soon as it rejects the greeting; any other failure is real.
        unless error.toString.contains "connection closed" do throw error
        pure false
    pure requestSeen
  finally
    Beam.Broker.Transport.closeConnection conn

@[beam_case inprocess "cli.broker-client.wrong-greeting" needs "loopback"]
private def checkWrongGreetingProtectsRequest : IO Unit := withScratchDir fun root => do
  withBrokerListener fun listener endpoint => do
    let serverTask ← Beam.dedicatedTask <|
      serveWrongDaemonGreeting listener
    let msg ← expectCliErrorMessage "wrong daemon greeting" <|
      Beam.Cli.requestBroker root
        (projectDaemonClientForTest endpoint root) {
          payload := .runAt {
            path := "Secret.lean"
            version? := some 1
            line := 0
            character := 0
            text := "secret speculative text"
          }
        }
    requireSubstring "wrong daemon greeting" "identity does not match" msg
    match ← IO.wait serverTask with
    | .ok requestSeen =>
        require "a wrong daemon generation must not receive the capability-bound request"
          (!requestSeen)
    | .error err => throw err

@[beam_case inprocess "cli.broker-client.connection-closed-incident" needs "loopback"]
private def checkBrokerConnectionClosedIncident : IO Unit := withScratchDir fun scratch => do
  let root := scratch / "broker-connection-closed-incident"
  IO.FS.createDirAll root
  withClosingBrokerEndpoint fun endpoint => do
    let port :=
      match endpoint with
      | .tcp port => port
    writeTestRegistryEntry root port
    let controlDir ← Beam.Daemon.controlDir root
    let stopped : Beam.Cli.InterruptWatcher := {
      interrupted := pure true
      awaitInterrupt := pure ()
    }
    let stoppedMsg ← expectCliErrorMessage "a latched stop must survive request handoff" <|
      Beam.Cli.ensureProjectSession stopped root (projectDaemonClientForTest endpoint controlDir)
    requireSubstring "latched stop must cancel before consuming the broker connection"
      "Beam request interrupted" stoppedMsg
    let msg ← expectCliErrorMessage "broker connection close should surface daemon failure" <|
      ExceptT.mk <| Beam.Cli.withOwnerInterruptWatcher fun watcher =>
        (Beam.Cli.ensureProjectSession watcher root (projectDaemonClientForTest endpoint controlDir)).run
    requireSubstring "broker connection close should preserve transport failure"
      "Beam daemon receive failed:" msg
    requireSubstring "broker connection close should include incident path"
      "Beam daemon incident:" msg

    let incidentJson ← readSingleDaemonFailureIncidentJson root
    requireJsonString "broker close incident should classify the typed transport failure"
      "kind" "brokerTransportFailure" incidentJson
    requireJsonStringContains "broker close incident should keep transport detail"
      "detail" "Beam daemon receive failed:" incidentJson
    requireJsonString "broker close incident should include endpoint summary"
      "registryEndpoint" (Beam.Daemon.endpointSummary endpoint) incidentJson

end BeamTest.Cli.BrokerClientTest
