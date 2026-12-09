/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import Beam.CompilerRevision
import Beam.Broker.Errors
import Beam.Cli.Args
import Beam.Cli.Broker
import Beam.Cli.ClientDoctor
import Beam.Cli.Info
import Beam.Cli.Installation
import Beam.Broker.Config
import Beam.Cli.LeanOperation
import Beam.Cli.Lock
import Beam.Daemon.Debug
import Beam.Daemon.Paths
import Beam.Path
import BeamTest.Broker.JsonAssert
import BeamTest.Broker.TestUtil
import BeamTest.PathBoundaryTest

open Lean
open BeamTest.Broker.JsonAssert (require requireJsonNull requireJsonString requireFieldAbsent)
open BeamTest.Broker.TestUtil (failureMessage makeSymlink snapshot withScratchDir)

namespace BeamTest.Broker.CliDaemonTest

private def pureRequire (label : String) (condition : Bool) : Except String Unit :=
  BeamTest.Broker.JsonAssert.Pure.require label condition

private def pureRequireSubstring (label needle haystack : String) : Except String Unit :=
  pureRequire s!"{label}: expected '{needle}' in '{haystack}'"
    (Beam.Cli.hasSubstring haystack needle)

-- The native compiler-origin check must not accidentally become a loaded-runtime query.
elab "#check_beam_compiler_literal" : command => do
  let some (.defnInfo declaration) := (← Lean.getEnv).find? `Beam.compiledCompilerRevision
    | throwError "missing compiled Beam identity"
  match declaration.value with
  | Lean.Expr.lit (Lean.Literal.strVal revision) =>
      unless revision == Lean.githash do throwError "incorrect frozen compiler revision"
  | _ => throwError "Beam compiler revision must be an elaborated literal, independent of the loaded runtime"

  for (label, compiled, loaded, selected, expected) in [
      ("matching revisions", "a", "a", "a", true),
      ("stale compiled revision", "stale", "a", "a", false),
      ("foreign loaded runtime", "a", "foreign", "a", false),
      ("foreign selected compiler", "a", "a", "foreign", false),
      ("missing revisions", "", "", "", false)] do
    unless Beam.compilerRevisionsMatch compiled loaded selected == expected do
      throwError "compiler revision agreement failed for {label}; expected {expected}"

#check_beam_compiler_literal

private def cliValue (action : Beam.Cli.CliM α) : IO α := do
  match ← action.run with
  | .ok value => pure value
  | .error failure => throw <| IO.userError s!"unexpected CLI failure: {failure.failure.error.code}: {failure.failure.error.message}"

private def expectCliErrorMessage (label : String) (action : Beam.Cli.CliM α) : IO String := do
  match ← action.run with
  | .ok _ => throw <| IO.userError s!"{label}: expected CLI failure"
  | .error failure => pure <| failure.failure.error.message ++ failure.usage?.getD ""

private def expectUsageContains (label needle : String) (action : Beam.Cli.CliM α) : IO Unit := do
  match ← action.run with
  | .ok _ => throw <| IO.userError s!"{label}: expected usage failure"
  | .error failure =>
      require label (failure.exitCode == 2 && failure.failure.error.code == "invalidParams")
      require s!"{label}: missing {needle}"
        ((failure.failure.error.message ++ failure.usage?.getD "").contains needle)

private def parsed (result : Beam.Cli.CliParse α) : Except String α :=
  result.mapError fun failure =>
    s!"unexpected CLI failure: {failure.failure.error.code}: {failure.failure.error.message}"

/-- A usage failure whose message or usage names `needle`. -/
private def refusedWith (label needle : String) (result : Beam.Cli.CliParse α) :
    Except String Beam.Cli.CliFailure := do
  match result with
  | .ok _ => throw s!"{label}: expected usage failure"
  | .error failure =>
      pureRequire label (failure.exitCode == 2 && failure.failure.error.code == "invalidParams")
      pureRequireSubstring label needle (failure.failure.error.message ++ failure.usage?.getD "")
      pure failure

private def expectRefused (label needle : String) (result : Beam.Cli.CliParse α) : Except String Unit :=
  discard <| refusedWith label needle result

private def projectDaemonClientForTest
    (endpoint : Beam.Broker.Transport.Endpoint)
    (controlDir : System.FilePath) : Beam.Cli.ProjectDaemonClient := {
  endpoint
  identity := { daemonId := "test-generation", configHash := "test-config" }
  capability := "test-capability"
  workspaceId := Beam.Cli.projectDaemonWorkspaceId
  controlDir
}

private def expectIoErrorContains (label needle : String) (act : IO α) : IO Unit := do
  let msg ← failureMessage label act
  unless msg.contains needle do
    throw <| IO.userError s!"{label}: expected error containing {needle}, got {msg}"

private def requireSubstring (label needle haystack : String) : IO Unit := do
  require s!"{label}: expected '{needle}' in '{haystack}'" (Beam.Cli.hasSubstring haystack needle)

private def brokerTransportFailure (detail : String) : Beam.Broker.BrokerClientFailure :=
  { cause := .transport .receive (IO.userError detail) }

private def ensureTestControlDir (root : System.FilePath) : IO System.FilePath := do
  let control ← Beam.Daemon.controlDir root
  Beam.ensurePrivateDir "test Beam session directory" control
  pure control

private def checkLeanConfigLowering : Except String Unit := do
  let root := System.FilePath.mk "/beam-fixture/backend-config-project"
  let daemonBin := System.FilePath.mk "/bundle/bin/beam-daemon"
  let lean : Beam.Runtime.Description := {
    command := "/toolchain/bin/lean"
    plugin := "/bundle/lib/libbeam_LSP.so"
    toolchain := "leanprover/lean4:v4.34.0"
    identity := ⟨"/bundle", "lean-bundle"⟩
    daemonBin
  }
  let leanOnly :=
    Beam.Cli.RuntimeDescription.toWorkspaceBinding lean
      Beam.Cli.projectDaemonWorkspaceId root
  pureRequire "Lean-only lowering should retain the complete Lean command"
    (leanOnly.leanCmd == lean.command)
  pureRequire "Lean-only lowering should retain the complete Lean plugin"
    (leanOnly.plugin == lean.plugin.toString)
  pureRequire "Lean-only lowering should retain the complete Lean toolchain"
    (leanOnly.toolchain == lean.toolchain)
  pureRequire "Lean-only lowering should retain its bundle identity"
    (leanOnly.bundleId == lean.identity.generation)
  let leanOnlyDesired : Beam.Cli.DesiredConfig := {
    root, runtime := lean
  }
  let differentPlugin : Beam.Cli.DesiredConfig := {
    leanOnlyDesired with runtime := { lean with plugin := "/other/plugin.so" }
  }
  pureRequire "configuration hashes should distinguish backend plugins"
    (leanOnlyDesired.configHash != differentPlugin.configHash)
  let replacement := { leanOnlyDesired with runtime := { lean with identity := { lean.identity with generation := "replacement" } } }
  pureRequire "generation changes at the same execution paths must invalidate session identity"
    (replacement.configHash != leanOnlyDesired.configHash)
  let independent := { lean with identity := { lean.identity with installation := "/independent" } }
  pureRequire "installation ownership participates in frozen configuration identity"
    (({ leanOnlyDesired with runtime := independent }).configHash != leanOnlyDesired.configHash)
  pureRequire "matching paths and generations cannot erase installation ownership"
    (!lean.sameRuntime independent)
  pureRequire "selector aliases do not change execution identity"
    (lean.sameRuntime { lean with toolchain := "alias" })

  let alias := { lean with toolchain := "different diagnostic alias" }
  pureRequire "selector aliases do not change the project configuration hash"
    (alias.configHash root == lean.configHash root)
  for changed in [{ lean with command := "/other/lean" },
      { lean with plugin := "/other/plugin" }, { lean with daemonBin := "/other/helper" },
      independent, { lean with identity := { lean.identity with generation := "new-generation" } }] do
    pureRequire "each execution or ownership field changes the runtime binding" (!lean.sameRuntime changed)
    pureRequire "each execution or ownership field changes the project configuration"
      (lean.configHash root != changed.configHash root)
  pureRequire "project root participates in the configuration hash"
    (lean.configHash root != lean.configHash "/another/project")
  pureRequire "CLI and daemon share the same configuration identity"
    (leanOnlyDesired.configHash == lean.configHash root)
  let lowered := Beam.Broker.BrokerConfig.ofRuntime root lean
  pureRequire "daemon lowering retains the same execution components"
    (lowered.lean?.any fun config => config.command == lean.command && config.plugin == lean.plugin &&
      config.lakeHelper == lean.daemonBin)

private def requireJsonNat (label field : String) (expected : Nat) (json : Json) : IO Unit := do
  let actual ← IO.ofExcept <| json.getObjValAs? Nat field
  require s!"{label}: expected {field}={expected}, got {actual}" (actual == expected)

private def requireJsonStringContains (label field needle : String) (json : Json) : IO Unit := do
  let actual ← IO.ofExcept <| json.getObjValAs? String field
  require s!"{label}: expected {field} to contain {needle}, got {actual}" (actual.contains needle)

private def sortedIncidentEntries (root : System.FilePath) : IO (Array IO.FS.DirEntry) := do
  let dir ← Beam.Daemon.daemonFailureIncidentDir root
  unless ← dir.pathExists do
    return #[]
  let entries ← dir.readDir
  pure <| (entries.filter (fun entry => entry.fileName.endsWith ".json")).qsort
    (fun a b => a.fileName < b.fileName)

private def readSingleDaemonFailureIncidentJson (root : System.FilePath) : IO Json := do
  let incidentDir ← Beam.Daemon.daemonFailureIncidentDir root
  require "daemon failure should write incident directory" (← incidentDir.pathExists)
  let incidentEntries ← sortedIncidentEntries root
  require s!"expected one daemon failure incident, got {incidentEntries.size}" (incidentEntries.size == 1)
  let some incidentEntry := incidentEntries[0]?
    | throw <| IO.userError "expected one daemon failure incident entry"
  let incidentText ← IO.FS.readFile incidentEntry.path
  IO.ofExcept <| Json.parse incidentText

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

private def withBrokerListener
    (act : Beam.Broker.Transport.Listener → Beam.Broker.Transport.Endpoint → IO α)
    (backlog : UInt32 := 2) : IO α := do
  let listener ← Beam.Broker.Transport.bindAndListen (.tcp 0) backlog
  try
    let endpoint ← Beam.Broker.Transport.listenerEndpoint listener
    act listener endpoint
  finally
    Beam.Broker.Transport.closeListener listener

private def withClosingBrokerEndpoint
    (act : Beam.Broker.Transport.Endpoint → IO α) : IO α := do
  withBrokerListener (backlog := 1) fun listener endpoint => do
    let acceptTask ← IO.asTask (prio := Task.Priority.dedicated) <| closeAcceptedConnection listener
    try
      act endpoint
    finally
      -- Cancel a still-pending accept before joining it when `act` fails before connecting.
      Beam.Broker.Transport.closeListener listener
      discard <| IO.wait acceptTask

/-- Exercise the actual framing boundary: a greeting failure must not look like a lost reply. -/
private def checkRequestDeliveryEvidence : IO Unit := do
  let identity : Beam.Broker.DaemonIdentity := { daemonId := "delivery", configHash := "delivery" }
  let receipt := Beam.Broker.Response.success <| Json.mkObj [("fixtureReceipt", toJson true)]
  for mode in #["greeting", "lost", "invalid", "timeout", "callback"] do
    withBrokerListener fun listener endpoint => do
      let release ← IO.Promise.new
      let submitted ← IO.mkRef false
      let server ← IO.asTask (prio := Task.Priority.dedicated) do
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
          100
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

private def checkSilentEndpointProbeTimeout : IO Unit := withScratchDir fun root => do
  withBrokerListener fun listener endpoint => do
    let release ← IO.Promise.new
    let serverTask ← IO.asTask (prio := Task.Priority.dedicated) <|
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

private def checkSilentShutdownTimeout : IO Unit := do
  withBrokerListener fun listener endpoint => do
    let release ← IO.Promise.new
    let serverTask ← IO.asTask (prio := Task.Priority.dedicated) <|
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
    let disconnected ←
      try
        discard <| Beam.Broker.Transport.recvMsg requestConn
        pure false
      catch _ => pure true
    unless disconnected do
      throw <| IO.userError "interrupted wrapper request left its connection open"
  finally
    Beam.Broker.Transport.closeConnection requestConn

private def checkPlainBrokerTaskCancellation : IO Unit := withScratchDir fun root => do
  withBrokerListener fun listener endpoint => do
    let requestObserved ← IO.Promise.new
    let serverTask ← IO.asTask (prio := Task.Priority.dedicated) <|
      serveDisconnectCancelledPlainRequest listener requestObserved
    let requestTask ← IO.asTask (prio := Task.Priority.dedicated) <|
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
      let serverTask ← IO.asTask (prio := Task.Priority.dedicated) <|
        serveInterruptionGate listener identity submit entered release
      let clientTask ← IO.asTask (prio := Task.Priority.dedicated) <|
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
      catch _ =>
        pure false
    pure requestSeen
  finally
    Beam.Broker.Transport.closeConnection conn

private def checkWrongGreetingProtectsRequest : IO Unit := withScratchDir fun root => do
  withBrokerListener fun listener endpoint => do
    let serverTask ← IO.asTask (prio := Task.Priority.dedicated) <|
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

private def checkStderrCaptureSurvivesSinkFailure : IO Unit := withScratchDir fun scratch => do
  let path := scratch / "stderr-capture.txt"
  let contents := String.ofList (List.replicate 20000 'x')
  try
    IO.FS.writeFile path contents
    IO.FS.withFile path .read fun source => do
      let sink : Beam.StderrSink := fun _ =>
        throw <| IO.userError "intentional stderr sink failure"
      let capture ← Beam.StderrCapture.start source 1024 (some sink)
      match ← capture.awaitCompletion with
      | .drained => pure ()
      | .sourceFailed err => throw err
      | .pipeStillOpen => throw <| IO.userError "stderr capture did not finish"
      let some failure ← capture.disableSinkAndAwaitCurrentWrite
        | throw <| IO.userError "stderr capture did not retain its sink failure"
      requireSubstring "stderr sink failure" "intentional stderr sink failure" failure.toString
      let tail ← capture.snapshot
      require "stderr capture should continue draining into its bounded tail after sink failure"
        (tail.length == 1024)
  finally
    if ← path.pathExists then
      IO.FS.removeFile path

private abbrev stderrDescendantStdio : IO.Process.StdioConfig where
  stdin := .null
  stdout := .null
  stderr := .piped

private def checkStderrSinkDisableIsSynchronized : IO Unit := withScratchDir fun scratch => do
  let path := scratch / "stderr-sink-sync.txt"
  let entered ← IO.mkRef false
  let release ← IO.mkRef false
  try
    IO.FS.writeFile path "stderr evidence"
    IO.FS.withFile path .read fun source => do
      let sink : Beam.StderrSink := fun _ => do
        entered.set true
        while !(← release.get) do
          IO.sleep 10
        pure true
      let capture ← Beam.StderrCapture.start source 1024 (some sink)
      let rec awaitSinkEntry : Nat → IO Bool
        | 0 => pure false
        | fuel + 1 => do
            if ← entered.get then
              pure true
            else
              IO.sleep 10
              awaitSinkEntry fuel
      require "stderr sink did not start its write" (← awaitSinkEntry 100)
      let disableTask ← IO.asTask (prio := Task.Priority.dedicated) <|
        capture.disableSinkAndAwaitCurrentWrite
      IO.sleep 50
      require "disabling a stderr sink must await its current write"
        (!(← IO.hasFinished disableTask))
      release.set true
      match ← IO.wait disableTask with
      | .ok none => pure ()
      | .ok (some err) => throw err
      | .error err => throw err
      match ← capture.awaitCompletion with
      | .drained => pure ()
      | .sourceFailed err => throw err
      | .pipeStillOpen => throw <| IO.userError "synchronized stderr capture did not finish"
  finally
    release.set true
    if ← path.pathExists then
      IO.FS.removeFile path

private def checkStderrCaptureDoesNotJoinInheritedPipe : IO Unit := withScratchDir fun scratch => do
  let release := scratch / "release"
  let proc ← IO.Process.spawn {
    toStdioConfig := stderrDescendantStdio
    cmd := "python3"
    args := #[
      "-c",
      "import pathlib, subprocess, sys\n" ++
      -- The descendant leaves this case's session, so it bounds its own life: it exits on
      -- release, when the scratch directory goes, or after 30 s if the runner was killed.
      "child = 'import pathlib, sys, time\\np = pathlib.Path(sys.argv[1])\\n" ++
      "end = time.monotonic() + 30\\n" ++
      "while not p.exists() and p.parent.is_dir() and time.monotonic() < end: time.sleep(0.01)\\n'\n" ++
      "subprocess.Popen([sys.executable, '-c', child, sys.argv[1]])\n",
      release.toString
    ]
    setsid := true
  }
  let capture ← Beam.StderrCapture.start proc.stderr 1024
  try
    discard <| proc.wait
    let started ← IO.monoNanosNow
    match ← capture.awaitCompletion 50 with
    | .pipeStillOpen => pure ()
    | .drained | .sourceFailed _ =>
        throw <| IO.userError "an inherited stderr pipe should remain unreaped before its writer exits"
    let elapsedMs := ((← IO.monoNanosNow) - started) / 1000000
    require "stderr finalization must remain bounded while a descendant owns the pipe"
      (elapsedMs < 500)
    IO.FS.writeFile release ""
    match ← capture.awaitCompletion 2000 with
    | .drained => pure ()
    | .sourceFailed err => throw err
    | .pipeStillOpen =>
        throw <| IO.userError "stderr capture did not drain after the descendant exited"
  finally
    try IO.FS.writeFile release "" catch _ => pure ()

private def sampleBrokerHandle : Beam.Broker.Handle := {
  workspaceId := Beam.Cli.projectDaemonWorkspaceId
  epoch := 3
  session := "session"
  raw := Json.mkObj [("value", toJson "raw-handle")]
}

private def checkProjectDaemonRequestSealing : Except String Unit := do
  let selectedClient : Beam.Cli.ProjectDaemonClient := {
    endpoint := .tcp 42424
    identity := { daemonId := "selected-generation", configHash := "selected-config" }
    capability := "test-capability"
    workspaceId := "selected-workspace"
    controlDir := System.FilePath.mk "/beam-fixture/selected-control"
  }
  let selectedCancel := selectedClient.sealRequest <| Beam.Broker.Request.cancel "request"
  pureRequire "selected descriptor workspace should scope cancellation"
    (selectedCancel.workspaceId? == some "selected-workspace")
  pureRequire "selected descriptor capability should authorize cancellation"
    (selectedCancel.daemonCapability? == some "test-capability")
  let overwrittenCancel := selectedClient.sealRequest {
    Beam.Broker.Request.cancel "request" with
    workspaceId? := some "caller-selected-workspace"
    daemonCapability? := some "caller-selected-capability"
  }
  pureRequire "selected descriptor workspace should replace caller-supplied routing"
    (overwrittenCancel.workspaceId? == some "selected-workspace")
  pureRequire "selected descriptor capability should replace caller-supplied authority"
    (overwrittenCancel.daemonCapability? == some "test-capability")
  let selectedStats := selectedClient.sealRequest Beam.Broker.Request.stats
  pureRequire "selected descriptor workspace should scope optional workspace operations"
    (selectedStats.workspaceId? == some "selected-workspace")

private def checkClientResponsePresentation : Except String Unit := do
  let semantic := Beam.Broker.Response.success Json.null
  let presented :=
    (Beam.Cli.prepareControlResponse semantic (some "visible-request")).json
  BeamTest.Broker.JsonAssert.Pure.requireJsonString
    "presented response" "client_request_id" "visible-request" presented
  match fromJson? (α := Beam.Broker.Response) presented with
  | .ok response =>
      throw s!"presentation-decorated response decoded as semantic response: {(toJson response).compress}"
  | .error _ => pure ()

private def checkFinalResponseWriteEvidence : IO Unit := do
  let saved := Json.mkObj [("module", toJson "Main"), ("sourceHash", toJson "committed")]
  let typedSave : Beam.Broker.SaveOleanResult := {
    module := "Main", sourceHash := "committed", olean := "/beam-fixture/Main.olean"
    ilean := "/beam-fixture/Main.ilean", c := "/beam-fixture/Main.c", trace := "/beam-fixture/Main.olean.trace"
    sync := {
      path := "Main.lean", version := 1, diagnostics := { counts := {} }
      readiness := { saveReady := true, reason := "ok" }
    }
  }
  let cases : Array (Option Beam.Output.Operation × Beam.Broker.Response) := #[
    (none, Beam.Broker.Response.success saved),
    (none, Beam.Broker.errorResponseFor .contentModified "checkpoint saved, document changed"
      (some <| Json.mkObj [("saved", saved), ("closed", toJson false)])),
    (some (.broker .saveOlean), Beam.Broker.Response.success (toJson typedSave))
  ]
  for (operation?, response) in cases do
    let stdout ← IO.getStdout
    let attempts ← IO.mkRef 0
    let failing := { stdout with putStr := fun _ => do
      attempts.modify (· + 1)
      throw <| IO.userError "fixture final writer failed"
    }
    let write := match operation? with
      | some operation => Beam.Cli.printOperationResponse operation response (some "writer-test")
      | none => Beam.Cli.printResponse response (some "writer-test")
    let outcome ← IO.withStdout failing <| write.run
    let .error failure := outcome
      | throw <| IO.userError "failed final writer returned success"
    require "failed final writer must guard against a replacement response" failure.responseStarted
    require "failed final writer must keep caller correlation" (failure.clientRequestId? == some "writer-test")
    let some data := failure.failure.error.data?
      | throw <| IO.userError "failed final writer lost received response"
    let actual ← IO.ofExcept <| data.getObjVal? "operationResponse"
    require "failed final writer must retain the exact received response" (actual == toJson response)
    require "failed final writer must not retry" ((← attempts.get) == 1)

private def checkWorkspaceOutputPresentation : Except String Unit := do
  let first : Beam.WorkspaceOutput.Chunk := { source := .stderr, text := "config line 9791 ünïcödé " }
  let (state, initial) := ({} : Beam.Cli.WorkspaceOutputFormat).render first
  pureRequire "ordinary fragments must not wait for a newline" (initial == first.text)
  let (state, marker) := state.render { first with text := "935 ünïcödé", omittedBefore := true }
  pureRequire "omission marker must have its own line"
    (marker == "\nbeam: earlier workspace output omitted\n")
  let (state, remainder) := state.render { first with text := " ✔ continuation" }
  pureRequire "a truncated line may span multiple chunks" remainder.isEmpty
  let (state, recovered) := state.render { first with text := "\nconfig line 9793 ünïcödé ✔\nlast fragment" }
  pureRequire "resume at the next complete line without losing its Unicode text"
    (recovered == "config line 9793 ünïcödé ✔\nlast fragment")
  let (_, ending) := state.render { first with text := " complete\n" }
  pureRequire "ordinary fragments after recovery remain unchanged" (ending == " complete\n")
  let (_, atStart) := ({} : Beam.Cli.WorkspaceOutputFormat).render
    { first with text := "partial\nnext\n", omittedBefore := true }
  pureRequire "a gap at a line boundary must not add an empty line"
    (atStart == "beam: earlier workspace output omitted\nnext\n")

private inductive WaitEvent where
  /-- Poll `offset` ns after the base with the output counter; expect this reminder, if any. -/
  | poll (offset output : Nat) (expected : Option Nat)
  /-- Shown progress or a diagnostic `offset` ns after the base. -/
  | touch (offset : Nat)
  /-- Beam wrote its own line; the counter now reads `output`. -/
  | observe (output : Nat)

/-- Waiting reminders own their cadence here, so no installed case asserts a wall-clock window.
Times start at a non-zero monotonic base and the counter at a non-zero value, so a reminder must
report time since `start`, not uptime, and `start` must keep the counter it was given. -/
private def checkWaitReminders : Except String Unit := do
  let s (seconds : Nat) : Nat := seconds * 1_000_000_000
  let base := s 100
  let scripts : List (String × List WaitEvent) := [
    ("quiet waits repeat at exact 5 s boundaries, reporting time since start",
      [.poll (s 5 - 1) 7 none, .poll (s 5) 7 (some 5), .poll (s 10 - 1) 7 none, .poll (s 10) 7 (some 10),
        .poll (s 17) 7 (some 17), .poll (s 22 - 1) 7 none, .poll (s 22) 7 (some 22)]),
    ("active output suppresses reminders, then quiet resumes them",
      [.poll (s 2) 8 none, .poll (s 6) 9 none, .poll (s 10) 10 none, .poll (s 14) 11 none,
        .poll (s 19 - 1) 11 none, .poll (s 19) 11 (some 19)]),
    ("new output after a quiet interval is activity, not a reminder",
      [.poll (s 9) 8 none, .poll (s 14 - 1) 8 none, .poll (s 14) 8 (some 14)]),
    ("shown progress resets the interval",
      [.touch (s 4), .poll (s 9 - 1) 7 none, .poll (s 9) 7 (some 9), .touch (s 12),
        .poll (s 17 - 1) 7 none, .poll (s 17) 7 (some 17)]),
    ("a late progress timestamp cannot move activity back",
      [.poll (s 3) 8 none, .touch (s 1), .poll (s 8 - 1) 8 none, .poll (s 8) 8 (some 8)]),
    ("a late poll with new output cannot move activity back",
      [.touch (s 6), .poll (s 4) 8 none, .poll (s 11 - 1) 8 none, .poll (s 11) 8 (some 11)]),
    ("Beam's own reminder line is not workspace output",
      [.poll (s 5) 7 (some 5), .observe 8, .poll (s 10 - 1) 8 none, .poll (s 10) 8 (some 10)])
  ]
  for (label, events) in scripts do
    let mut state := Beam.Cli.WaitReminder.start base 7
    for event in events do
      match event with
      | .touch offset => state := state.touch (base + offset)
      | .observe output => state := state.observe output
      | .poll offset output expected =>
          let (next, reminder) := state.poll (base + offset) output
          state := next
          pureRequire s!"{label}: poll at +{offset} ns expected {expected}, got {reminder}"
            (reminder == expected)

private def streamDiagnostic (severity? : Option Lsp.DiagnosticSeverity) (message : String)
    (completionBlocking : Bool := false) (line character : Nat := 0) :
    Beam.Broker.StreamDiagnostic := {
  path := "Sub/A.lean", uri := "file:///w/Sub/A.lean", severity?, message, completionBlocking
  range := { start := { line, character }, «end» := { line, character := character + 1 } }
}

/-- Each streamed stderr diagnostic is one line: severity, marker only when completion-blocking,
`path:line:character` with a 1-based line and 0-based character, and a condensed message. -/
private def checkStreamDiagnosticLines : Except String Unit := do
  let rows : List (String × Beam.Broker.StreamDiagnostic × String) := [
    ("blocking error",
      streamDiagnostic (some .error) "boom" (completionBlocking := true) (line := 2) (character := 4),
      "beam: diagnostic error completionBlocking=true Sub/A.lean:3:4: boom"),
    ("non-blocking error",
      streamDiagnostic (some .error) "boom" (line := 2) (character := 4),
      "beam: diagnostic error Sub/A.lean:3:4: boom"),
    ("warning at the first position",
      streamDiagnostic (some .warning) "unused variable `x`",
      "beam: diagnostic warning Sub/A.lean:1:0: unused variable `x`"),
    ("information", streamDiagnostic (some .information) "note" (line := 9) (character := 17),
      "beam: diagnostic info Sub/A.lean:10:17: note"),
    ("hint", streamDiagnostic (some .hint) "try this",
      "beam: diagnostic hint Sub/A.lean:1:0: try this"),
    ("missing severity", streamDiagnostic none "unclassified",
      "beam: diagnostic diagnostic Sub/A.lean:1:0: unclassified"),
    ("multi-line message",
      streamDiagnostic (some .error) "first\n  second \n\n\tthird\n",
      "beam: diagnostic error Sub/A.lean:1:0: first / second / third")]
  for (label, diagnostic, expected) in rows do
    let actual := Beam.Cli.formatStreamDiagnostic diagnostic
    pureRequire s!"{label}: expected {expected.quote}, got {actual.quote}" (actual == expected)

private def probeRequest (payload : Beam.Broker.RequestPayload) : Beam.Broker.Request := { payload }

private def runAtRequest (text : String) : Beam.Broker.Request :=
  probeRequest <| .runAt {
    toRequestPosition := { path := "Demo.lean", version? := some 1, line := 0, character := 0 }
    text }

private def runAtResponse (success : Bool) : Beam.Broker.Response :=
  .success <| toJson ({ success } : Beam.LSP.RunAt.Result)

private def literalBackslashNewlineHint (clientRequestId? : Option String := none) : String :=
  let prefixText := match clientRequestId? with
    | some id => s!"beam[{id}]:"
    | none => "beam:"
  prefixText ++ " hint: the probe text contains the literal characters '\\n'; " ++
    "if you meant a real newline, use --stdin or --text-file.\n"

/-- The failed-probe notes: the "failed inside Lean" summary needs a completed `success: false`
result, and the literal `\n` hint also needs text with no real newline. -/
private def checkProbeFailureNotes : IO Unit := do
  let summary := some "beam: run_at probe failed inside Lean; the request completed and returned result.success=false"
  require "a completed unsuccessful probe is reported as failed inside Lean"
    (Beam.Cli.runAtPayloadSummary? "run_at" "probe" (runAtResponse false) == summary)
  require "a successful probe has no failure note"
    ((Beam.Cli.runAtPayloadSummary? "run_at" "probe" (runAtResponse true)).isNone)
  require "a broker error has no completed-probe note"
    ((Beam.Cli.runAtPayloadSummary? "run_at" "probe"
      (Beam.Broker.errorResponseFor .invalidParams "bad request")).isNone)
  let hintOutput (req : Beam.Broker.Request) (resp : Beam.Broker.Response)
      (clientRequestId? : Option String := none) : IO String :=
    Prod.fst <$> IO.FS.withIsolatedStreams
      (Beam.Cli.maybeEmitLiteralBackslashNewlineHint clientRequestId? req resp)
  let literal := "exact h\\n  rfl"
  let hint := literalBackslashNewlineHint
  let actual ← hintOutput (runAtRequest literal) (runAtResponse false)
  require s!"literal backslash-n hint: expected {hint.quote}, got {actual.quote}" (actual == hint)
  let correlated ← hintOutput (runAtRequest literal) (runAtResponse false) (some "req-7")
  require s!"correlated hint: got {correlated.quote}"
    (correlated == literalBackslashNewlineHint (some "req-7"))
  let continuation := probeRequest <| .runWith {
    path := "Demo.lean", text := literal
    handle := { workspaceId := "w", epoch := 1, session := "s", raw := toJson "raw" } }
  let continued ← hintOutput continuation (runAtResponse false)
  require s!"run_with literal hint: got {continued.quote}" (continued == hint)
  for (label, req, resp) in [
      ("a successful probe", runAtRequest literal, runAtResponse true),
      ("ordinary text", runAtRequest "exact h", runAtResponse false),
      ("text with a real newline as well", runAtRequest "a\\nb\nc", runAtResponse false),
      ("a broker error",
        runAtRequest literal, Beam.Broker.errorResponseFor .invalidParams "bad request"),
      ("a non-probe request", probeRequest .listWorkspaces, runAtResponse false)] do
    let actual ← hintOutput req resp
    require s!"{label} must print no hint, got {actual.quote}" actual.isEmpty

/-- A position printed by the CLI uses the public convention and converts back to the same LSP
position, so callers can paste it into a position argument. -/
private def checkPublicPositions : Except String Unit := do
  let diagnostic : Beam.Broker.StreamDiagnostic := {
    path := "A.lean", uri := "file:///w/A.lean", severity? := some .error, message := "boom"
    range := { start := { line := 2, character := 4 }, «end» := { line := 2, character := 9 } }
  }
  pureRequireSubstring "stderr diagnostics print 1-based lines and 0-based characters"
    "A.lean:3:4: boom" (Beam.Cli.formatStreamDiagnostic diagnostic)
  for line in [0, 1, 41] do
    pureRequire s!"public line round-trips for LSP line {line}"
      (Beam.LSP.Lib.PublicPosition.lineToLsp? (Beam.LSP.Lib.PublicPosition.lineOfLsp line) == some line)
  pureRequire "public line 0 is rejected" (Beam.LSP.Lib.PublicPosition.lineToLsp? 0).isNone

/-- The CLI hint as `callBrokerWithProgress` derives it: from the reply's projected error. -/
private def recoveryHintFor? (code : Beam.Broker.BrokerFailureCode) (data : Json) : Option String :=
  match Beam.Broker.errorResponseFor code "failed" (some data) with
  | .errorResult failure =>
      Beam.Cli.responseRecoveryHint? (Beam.Output.OutputError.fromOperationFailure (.broker .syncFile) failure)
  | .successResult .. => none

private def checkCliRecoveryHints : Except String Unit := do
  let staleData (plan : Json) := Json.mkObj [
    ("targetPath", toJson "SaveSmoke/A.lean"),
    ("staleDirectDeps", Json.arr #[]),
    ("saveDeps", toJson #["SaveSmoke/B.lean"]),
    ("completionBlockingDiagnostics", Json.arr #[]),
    ("recoveryPlan", plan)
  ]
  let plan := toJson (#[
    Beam.Broker.RecoveryStep.save "SaveSmoke/B.lean",
    .refresh "SaveSmoke/A.lean"
  ] : Array Beam.Broker.RecoveryStep)
  let some hint := recoveryHintFor? .syncBarrierIncomplete (staleData plan)
    | throw "syncBarrierIncomplete should produce a CLI recovery hint"
  pureRequireSubstring "syncBarrier recovery hint" "lean-beam save \"SaveSmoke/B.lean\"" hint
  pureRequireSubstring "syncBarrier recovery hint" "lean-beam refresh \"SaveSmoke/A.lean\"" hint
  pureRequire "syncBarrier recovery must not suggest an external build" (!hint.contains "lake build")
  pureRequireSubstring "syncBarrier recovery must stop on failure" "stop if a step fails" hint
  pureRequireSubstring "syncBarrier recovery must inspect readiness" "save readiness" hint

  -- Data the JSON reply cannot project gives no hint either: no guessed commands.
  pureRequire "syncBarrier missing plan must not invent fallback commands"
    (recoveryHintFor? .syncBarrierIncomplete (Json.mkObj [("targetPath", toJson "SaveSmoke/A.lean")])).isNone
  for malformed in [toJson (#[] : Array String), toJson #[toJson (1 : Nat)]] do
    pureRequire "empty or malformed plans must not produce guessed recovery commands"
      (recoveryHintFor? .syncBarrierIncomplete (staleData malformed)).isNone

  let workerData (recovery : Json) := Json.mkObj [("recovery", recovery)]
  let some workerHint := recoveryHintFor? .workerExited (workerData (json% {kind: "newBackend"}))
    | throw "a new-backend recovery should produce a CLI recovery hint"
  pureRequireSubstring "new-backend hint" "starts a fresh backend" workerHint
  let some syncHint := recoveryHintFor? .workerExited (workerData (json% {kind: "sync", uri: "file:///A.lean"}))
    | throw "a sync recovery should produce a CLI recovery hint"
  pureRequireSubstring "sync hint" "synchronize file:///A.lean" syncHint
  -- V1: a field another kind owns makes the reply a projection error, so there is no hint.
  for recovery in [json% {kind: "newBackend", uri: "file:///A.lean"}, json% {kind: "sync"}] do
    pureRequire s!"recovery {recovery.compress} is rejected by the decoder"
      (fromJson? (α := Beam.Broker.WorkerRecovery) recovery).toOption.isNone
    pureRequire s!"recovery {recovery.compress} gives no CLI hint"
      (recoveryHintFor? .workerExited (workerData recovery)).isNone

private def checkSyncWaitSpecs : Except String Unit := do
  let okResp :=
    (Beam.Broker.Response.success <| toJson ({
      path := "Demo.lean"
      version := 5
      : Beam.Broker.SyncFileResult
    })).withFileProgress { updates := 2, done := true }
  pureRequire "sync complete message should include version and progress"
    ((Beam.Cli.syncWaitSpec "Demo.lean").completeMsg okResp ==
      "beam: sync complete for Demo.lean (version 5, fp updates=2)")
  pureRequire "refresh complete message should share sync-like formatting"
    ((Beam.Cli.refreshWaitSpec "Demo.lean").completeMsg okResp ==
      "beam: refresh complete for Demo.lean (version 5, fp updates=2)")
  let publicTodoSpec := Beam.Cli.leanTodoWaitSpec "Demo.lean"
    (some { start := { line := 1, character := 0 }, «end» := { line := 2, character := 3 } }) "todo"
  pureRequire "todo wait action should accept public wrapper label"
    (publicTodoSpec.action == "todo")
  pureRequireSubstring "todo start message should use public wrapper label"
    "beam: querying todo for Demo.lean:2:0-3:3"
    publicTodoSpec.startMsg
  pureRequireSubstring "todo complete message should use public wrapper label"
    "beam: todo complete for Demo.lean:2:0-3:3"
    (publicTodoSpec.completeMsg okResp)
  let publicDefinitionSpec := Beam.Cli.leanDefinitionWaitSpec "Demo.lean" 1 2 "definition"
  pureRequire "definition wait action should accept public wrapper label"
    (publicDefinitionSpec.action == "definition")
  pureRequireSubstring "definition start message should use public wrapper label"
    "beam: running definition on Demo.lean:2:2"
    publicDefinitionSpec.startMsg
  let publicSignatureHelpSpec := Beam.Cli.leanSignatureHelpWaitSpec "Demo.lean" 1 2 "signature-help"
  pureRequire "signature-help wait action should accept public wrapper label"
    (publicSignatureHelpSpec.action == "signature-help")
  pureRequireSubstring "signature-help start message should use public wrapper label"
    "beam: running signature-help on Demo.lean:2:2"
    publicSignatureHelpSpec.startMsg
  let publicDocumentSymbolsSpec := Beam.Cli.leanDocumentSymbolsWaitSpec "Demo.lean" "document-symbols"
  pureRequire "document-symbols wait action should accept public wrapper label"
    (publicDocumentSymbolsSpec.action == "document-symbols")
  pureRequireSubstring "document-symbols complete message should use public wrapper label"
    "beam: document-symbols complete for Demo.lean"
    (publicDocumentSymbolsSpec.completeMsg okResp)
  let publicGoalsSpec := Beam.Cli.leanGoalsWaitSpec "Demo.lean" 1 2 .before (some "goals")
  pureRequire "goals wait action should accept public wrapper label"
    (publicGoalsSpec.action == "goals")
  pureRequireSubstring "goals start message should use public wrapper label"
    "beam: running goals on Demo.lean:2:2"
    publicGoalsSpec.startMsg

  let notReadyResp := Beam.Broker.Response.success <| toJson ({
      path := "Demo.lean"
      version := 6
      readiness := {
        blockingErrorCount := 1
        saveReady := false
        reason := "documentErrors"
      }
      : Beam.Broker.SyncFileResult
    })
  pureRequireSubstring "sync not-ready message"
    "saveReady=false (documentErrors, blockingErrorCount=1)"
    ((Beam.Cli.syncWaitSpec "Demo.lean").completeMsg notReadyResp)

/-- Global selectors parse before any path is resolved; command text stays opaque. -/
private def checkGlobalArgs : Except String Unit := do
  let selectors ← parsed <| Beam.Cli.parseGlobalArgs {} [
    "--root", "relative-root", "--session-dir", "/beam-fixture/session", "stats"]
  pureRequire "global selectors are kept as written for resolution"
    (selectors == { root? := some "relative-root", sessionDir? := some "/beam-fixture/session", args := ["stats"] })
  let literal := [
    "run-at", "Demo.lean", "1", "0", "0", "--",
    "--root", "/beam-fixture/literal-root", "--session-dir", "/beam-fixture/literal-session", "--pretty"]
  pureRequire "command-level text is opaque to global parsing"
    ((← parsed <| Beam.Cli.parseGlobalArgs {} literal) == { args := literal })
  for args in [["sync", "Demo.lean", "--pretty"], ["sync", "--pretty"]] do
    let failure ← refusedWith s!"misplaced --pretty in {args}" "place it before the command"
      (Beam.Cli.parseGlobalArgs {} args)
    pureRequireSubstring "placement names the command" "lean-beam --pretty sync ..." failure.failure.error.message
  expectRefused "relative session directory" "--session-dir requires an absolute path"
    (Beam.Cli.parseGlobalArgs {} ["--session-dir", "relative-session", "status"])
  for (option, args) in [("--root", ["--root", "/a", "--root", "/b", "status"]),
      ("--session-dir", ["--session-dir", "/a", "--session-dir", "/b", "status"])] do
    expectRefused s!"repeated {option}" s!"{option} was specified more than once" (Beam.Cli.parseGlobalArgs {} args)
  -- A failure keeps the format selected before it, and only that.
  for (args, detail, format) in [
      (["--pretty", "--root"], "--root requires PATH", Beam.Cli.JsonOutputFormat.pretty),
      (["--root"], "--root requires PATH", .compact),
      (["--root", "/r", "--pretty", "--session-dir", "relative"], "--session-dir requires an absolute path", .pretty),
      (["--root", "/r", "--session-dir", "relative", "--pretty"], "--session-dir requires an absolute path", .compact)] do
    let failure ← refusedWith s!"{args}" detail (Beam.Cli.parseGlobalArgs {} args)
    pureRequire s!"{args} selects its format" (failure.jsonOutputFormat == format)

/-- Explicit roots and session directories resolve to distinct, typed errors. -/
private def checkCliRootParsing : IO Unit := withScratchDir fun scratch => do
  let missing := scratch / "missing-root"
  require "a missing root has concise wording"
    ((← expectCliErrorMessage "missing root" (Beam.Cli.parseCliOptions ["--root", missing.toString, "serve"])) ==
      s!"workspace root does not exist: {missing}")
  let file := scratch / "root-file"
  IO.FS.writeFile file "not a workspace"
  expectUsageContains "a file root" s!"workspace root is not a directory: {file}"
    (Beam.Cli.parseCliOptions ["--root", file.toString, "status"])
  let loop := scratch / "root-loop"
  BeamTest.Broker.TestUtil.makeSymlink loop loop
  require "a root loop is not reported as missing"
    ((← expectCliErrorMessage "root loop" (Beam.Cli.parseCliOptions ["--root", loop.toString, "status"])) ==
      s!"workspace root cannot be resolved: {loop}")
  let ancestor := scratch / "unreadable-root-ancestor"
  let requested := ancestor / "workspace"
  IO.FS.createDirAll requested
  IO.setAccessRights ancestor {}
  try
    if ← requested.pathExists then
      IO.println "host skip cli.args.root-parsing: host privileges bypass the mode-000 ancestor"
    else
      require "an unreadable ancestor is not reported as missing"
        ((← expectCliErrorMessage "unreadable ancestor"
          (Beam.Cli.parseCliOptions ["--pretty", "--root", requested.toString, "status"])) ==
          s!"permission denied while resolving workspace root: {requested}")
  finally
    IO.setAccessRights ancestor { user := { read := true, write := true, execution := true } }
  match ← (Beam.Cli.parseCliOptions ["--pretty", "--root", missing.toString, "status"]).run with
  | .ok _ => throw <| IO.userError "a missing root resolved"
  | .error failure => require "a resolution failure keeps the selected format" (failure.jsonOutputFormat == .pretty)
  let root := scratch / "cli-root"
  let control := root / "shared-control"
  IO.FS.createDirAll control
  let opts ← cliValue <| Beam.Cli.parseCliOptions ["--root", root.toString, "--session-dir", control.toString, "stats"]
  require "explicit CLI root should be canonicalized" (opts.explicitRoot? == some (← Beam.resolveExistingPath root))
  require "explicit session directory should remain an exact selection"
    (opts.explicitControlDir? == some (← Beam.resolveExistingPath control))
  require "global selectors should not leak into command arguments" (opts.args == ["stats"])
  -- The exact session selection is checked at parse time, before any command reads through it.
  let linkedControl := root / "linked-control"
  makeSymlink control linkedControl
  require "a symbolic-link session directory leaf is refused at parse time"
    ((← expectCliErrorMessage "symbolic-link session directory"
      (Beam.Cli.parseCliOptions ["--root", root.toString, "--session-dir", linkedControl.toString, "stats"])) ==
      s!"--session-dir does not accept a symbolic-link leaf: '{linkedControl}'")
  require "a refused session directory link writes nothing through it" (← control.readDir).isEmpty

/-- Number and enum errors name the field, and echo a bounded, escaped preview. -/
private def checkArgumentErrors : Except String Unit := do
  expectRefused "a negative number" "-1" (Beam.Cli.parseNatArg "character" "-1")
  expectRefused "a word number" "one" (Beam.Cli.parseNatArg "version" "one")
  expectRefused "a zero line" "1-based positive integer" (Beam.Cli.parseLineArg "line" "0")
  expectRefused "an unknown todo kind" "alien" (Beam.Cli.parseLeanTodoArgs ["--kind", "alien"])
  expectRefused "an unknown goals mode" "unknown" (Beam.Cli.parseLeanGoalsModeArg "unknown")
  for (character, preview) in [('x', "".pushn 'x' 128), ('\x1b', String.join (List.replicate 128 "\\u001b"))] do
    let value := "".pushn character 100000
    let failure ← refusedWith "a large argument" "99872 characters omitted" (Beam.Cli.parseNatArg "version" value)
    let argument := failure.failure.error.data?.bind (·.getObjVal? "argument" |>.toOption)
    pureRequire s!"a large argument echo is bounded with its field and omitted length: {argument.map (·.compress)}"
      (argument == some (json% {field: "version", preview: $(preview), omittedChars: 99872}))
  let failure ← refusedWith "a control-bearing argument" "Ω-bad"
    (Beam.Cli.parseNatArg "version" "Ω-bad\n\r\t\x1b[31m\x7f\u0085")
  for control in ['\n', '\r', '\t', '\x1b', '\x7f', '\u0085'] do
    pureRequire s!"control {control.toNat} is escaped" !(failure.failure.error.message.contains control)

private def checkProjectRootSelection : IO Unit := withScratchDir fun scratch => do
  let root := scratch / "cli-root-selection"
  let leanRoot := root / "lean"
  let rocqRoot := leanRoot / "rocq"
  let nested := rocqRoot / "src"
  try
    IO.FS.createDirAll nested
    IO.FS.writeFile (leanRoot / "lean-toolchain") "leanprover/lean4:stable\n"
    IO.FS.writeFile (rocqRoot / "_RocqProject") "\n"
    let expectedLeanRoot ← Beam.resolveExistingPath leanRoot
    require "Rocq project markers should not affect Lean root inference"
      ((← cliValue <| Beam.Cli.inferInspectionRoot nested) == expectedLeanRoot)
    let explicitLean ← Beam.resolveExistingPath leanRoot
    require "an explicit root should select the requested Lean workspace"
      ((← cliValue <| Beam.Cli.inspectionRoot { explicitRoot? := some explicitLean }) == explicitLean)

    IO.FS.writeFile (rocqRoot / "lean-toolchain") "leanprover/lean4:stable\n"
    let sharedRoot ← Beam.resolveExistingPath rocqRoot
    require "root inference should select the nearest Lean project"
      ((← cliValue <| Beam.Cli.inferInspectionRoot rocqRoot) == sharedRoot)
    -- Session control never infers its project from the working directory.
    for action in ["stop", "recover"] do
      expectUsageContains s!"{action} without --root is a usage error"
        s!"{action} requires an explicit --root PATH" (Beam.Cli.explicitProjectRoot {} action)
    -- A served or attached root must carry a Lean project marker.
    let unmarked := root / "unmarked"
    IO.FS.createDirAll unmarked
    let unmarked ← Beam.resolveExistingPath unmarked
    expectUsageContains "a directory without project markers is a usage error"
      ("workspace root is not a Lean/Lake project: expected lean-toolchain, " ++
        s!"lakefile.toml, or lakefile.lean in {unmarked}")
      (Beam.Cli.requireLeanProjectRoot unmarked)
  finally
    if ← root.pathExists then
      IO.FS.removeDirAll root

private def checkProfileArgumentParsing : Except String Unit := do
  for (selector, args) in [
      ("stdin", ["--stdin"]),
      ("text-file", ["--text-file", "ProfileProof.lean"]),
      ("raw text", ["--", "exact h"]),
      ("argv text", ["exact", "h"])] do
    let (enabled, remaining) ← parsed <|
      Beam.Cli.parseProfileArg ("--profile" :: args)
    pureRequire s!"--profile before {selector} should enable profiling" enabled
    pureRequire s!"--profile before {selector} should preserve the text selector" (remaining == args)

  for (selector, args) in [
      ("stdin", ["--stdin"]),
      ("text-file", ["--text-file", "ProfileProof.lean"]),
      ("raw text", ["--", "exact h"]),
      ("argv text", ["exact", "h"])] do
    let (enabled, remaining) ← parsed <| Beam.Cli.parseProfileArg args
    pureRequire s!"profiling should default off before {selector}" (!enabled)
    pureRequire s!"profiling should leave {selector} unchanged when absent" (remaining == args)

  for args in [["--", "ring", "--profile"], ["ring", "--profile"],
      ["--", "--profile"], ["--stdin", "--profile"],
      ["--text-file", "Proof.lean", "--profile"]] do
    expectRefused "misplaced profiling flag should explain its position"
      "place it before the Lean text selector" <| Beam.Cli.parseProfileArg args

  for text in ["exact h --profile", "--profile\nexact h", "trace \"--profile\""] do
    let args := ["--", text]
    let (enabled, remaining) ← parsed <| Beam.Cli.parseProfileArg args
    pureRequire "profiling flag guard must not scan complete Lean text" (!enabled && remaining == args)
    let literal ← parsed <| Beam.Cli.parseTextArgInput "run-at ProfileProof.lean 1 0 0" remaining
    pureRequire "complete Lean text must be preserved" (literal == .argv text)

  let (fileEnabled, fileArgs) ← parsed <| Beam.Cli.parseProfileArg ["--text-file", "--profile"]
  pureRequire "a profiling-looking file name must not be interpreted as a flag"
    (!fileEnabled && fileArgs == ["--text-file", "--profile"])
  let (enabled, literalArgs) ← parsed <|
    Beam.Cli.parseProfileArg ["--profile", "--", "exact h", "--profile"]
  pureRequire "an enabled profile must leave subsequent Lean arguments unchanged"
    (enabled && literalArgs == ["--", "exact h", "--profile"])

  expectRefused "duplicate profiling selector should fail" "duplicate --profile" <|
    Beam.Cli.parseProfileArg ["--profile", "--profile", "--stdin"]

/-- The envelope fields that the project-daemon client seals in later. -/
private def requireUnsealed (label : String) (request : Beam.Broker.Request) : Except String Unit :=
  pureRequire s!"{label} leaves routing to the daemon client"
    (request.workspaceId?.isNone && request.clientRequestId?.isNone && request.daemonCapability?.isNone)

private def requirePosition (label : String) (request : Beam.Broker.RequestPosition)
    (version line character : Nat) : Except String Unit :=
  pureRequire s!"{label} carries the path, accepted version and position"
    (request.path == "Demo.lean" && request.version? == some version &&
      request.line == line && request.character == character)

/-- Typed builder decisions only. Wire names belong to `RequestProtocolTest.flatRequestEncoding`. -/
private def checkLeanOperationRequests : Except String Unit := do
  let path := "Demo.lean"

  -- The CLI builds typed broker requests directly; MCP input adapters are not shared with it.
  for (label, request, storeHandle?, profile?) in [
      ("runAt", Beam.Cli.leanRunAtRequest path 12 4 2 "exact h", none, none),
      ("runAt --profile", Beam.Cli.leanRunAtRequest path 12 4 2 "exact h" (profile := true), none, some true),
      ("runAt handle", Beam.Cli.leanRunAtRequest path 12 4 2 "exact h" (storeHandle := true), some true, none),
      ("runAt handle --profile",
        Beam.Cli.leanRunAtRequest path 12 4 2 "exact h" (storeHandle := true) (profile := true),
        some true, some true)] do
    requireUnsealed label request
    let .runAt runAt := request.payload | throw s!"{label} built another operation"
    requirePosition label runAt.toRequestPosition 12 4 2
    pureRequire s!"{label} omits unselected options and sets selected ones"
      (runAt.text == "exact h" && runAt.storeHandle? == storeHandle? && runAt.profile? == profile?)
  expectRefused "runAt missing text should fail at the CLI boundary"
    "usage: lean-beam" (Beam.Cli.parseTextArgInput "run-at Demo.lean 12 4 2" [])

  for (label, request) in [
      ("hover", Beam.Cli.leanHoverRequest path 13 7 3),
      ("signature help", Beam.Cli.leanSignatureHelpRequest path 13 7 3),
      ("definition", Beam.Cli.leanDefinitionRequest path 13 7 3)] do
    requireUnsealed label request
    match label, request.payload with
    | "hover", .hover position | "signature help", .signatureHelp position
    | "definition", .definition position => requirePosition label position 13 7 3
    | _, _ => throw s!"{label} built another operation"
  -- The CLI has no reference limit (MCP defaults to 50) and includes the declaration by default.
  for (includeDeclaration, request) in [
      (true, Beam.Cli.leanReferencesRequest path 13 7 3),
      (false, Beam.Cli.leanReferencesRequest path 13 7 3 false)] do
    let label := s!"references includeDeclaration={includeDeclaration}"
    requireUnsealed label request
    let .references references := request.payload | throw s!"{label} built another operation"
    requirePosition label references.toRequestPosition 13 7 3
    pureRequire s!"{label} sends the explicit choice and no limit"
      (references.includeDeclaration? == some includeDeclaration && references.limit?.isNone)
  let .documentSymbols symbols := (Beam.Cli.leanDocumentSymbolsRequest path 13).payload
    | throw "document symbols built another operation"
  pureRequire "document symbols carry the path and version" (symbols.path == path && symbols.version? == some 13)
  let .workspaceSymbols query := (Beam.Cli.leanWorkspaceSymbolsRequest "Demo").payload
    | throw "workspace symbols built another operation"
  pureRequire "workspace symbols carry the query" (query.query == "Demo")
  let .goals goals := (Beam.Cli.leanGoalsRequest path 13 7 3 .before).payload
    | throw "goals built another operation"
  requirePosition "goals" goals.toRequestPosition 13 7 3
  pureRequire "goals request carries an explicit mode" (goals.mode? == some .before)

  -- CLI run-with always stores a follow-up handle and sends `linear` explicitly.
  for (label, request, linear, profile?) in [
      ("runWith", Beam.Cli.leanRunWithRequest path sampleBrokerHandle "simp", false, none),
      ("runWith --profile", Beam.Cli.leanRunWithRequest path sampleBrokerHandle "simp" (profile := true),
        false, some true),
      ("runWith --linear --profile",
        Beam.Cli.leanRunWithRequest path sampleBrokerHandle "simp" (linear := true) (profile := true),
        true, some true)] do
    requireUnsealed label request
    let .runWith runWith := request.payload | throw s!"{label} built another operation"
    pureRequire s!"{label} carries path, text, handle and selectors"
      (runWith.path == path && runWith.text == "simp" &&
        runWith.handle.session == sampleBrokerHandle.session && runWith.handle.epoch == sampleBrokerHandle.epoch &&
        runWith.storeHandle? == some true && runWith.linear? == some linear && runWith.profile? == profile?)
  expectRefused "runWith missing text should fail at the CLI boundary"
    "usage: lean-beam" (Beam.Cli.parseTextArgInput "run-with Demo.lean HANDLE" [])

  let .release release := (Beam.Cli.leanReleaseRequest path sampleBrokerHandle).payload
    | throw "release built another operation"
  pureRequire "release carries the path and handle"
    (release.path == path && release.handle.session == sampleBrokerHandle.session)
  let .updateFile update := (Beam.Cli.leanUpdateRequest path).payload
    | throw "update built another operation"
  pureRequire "update carries the path" (update.path == path)
  let .close close := (Beam.Cli.leanCloseRequest path).payload
    | throw "close built another operation"
  pureRequire "close closes without saving or a diagnostic scope"
    (close.path == path && close.saveArtifacts?.isNone && close.diagnosticScope?.isNone)

  let .syncFile sync := (Beam.Cli.leanSyncRequest path .all).payload
    | throw "sync built another operation"
  pureRequire "sync carries diagnosticScope and no replay request"
    (sync.path == path && sync.diagnosticScope? == some .all && sync.diagnosticsInResult?.isNone)
  let .refreshFile refresh := (Beam.Cli.leanRefreshRequest path .all).payload
    | throw "refresh built another operation"
  pureRequire "refresh carries diagnosticScope" (refresh.path == path && refresh.diagnosticScope? == some .all)
  let .saveOlean save := (Beam.Cli.leanSaveRequest path .all).payload
    | throw "save built another operation"
  pureRequire "save carries diagnosticScope" (save.path == path && save.diagnosticScope? == some .all)
  let .close closeSave := (Beam.Cli.leanCloseSaveRequest path .all).payload
    | throw "close-save should use the close operation"
  pureRequire "close-save requests artifact save with its diagnostic scope"
    (closeSave.path == path && closeSave.saveArtifacts? == some true && closeSave.diagnosticScope? == some .all)

private def checkDiagnosticScopeArgs : Except String Unit := do
  let parsers : Array (String × (List String → Beam.Cli.CliParse Beam.Broker.DiagnosticScope)) := #[
    ("sync", Beam.Cli.parseLeanSyncArgs),
    ("refresh", Beam.Cli.parseLeanRefreshArgs),
    ("save", Beam.Cli.parseLeanSaveArgs),
    ("close-save", Beam.Cli.parseLeanCloseSaveArgs)
  ]
  for (label, parse) in parsers do
    pureRequire s!"{label} diagnostic scope should default to errors"
      ((← parsed <| parse []) == .errors)
    pureRequire s!"{label} diagnostic scope should accept +all-diagnostics"
      ((← parsed <| parse ["+all-diagnostics"]) == .all)
    expectRefused s!"{label} diagnostic scope should reject obsolete +full"
      "+all-diagnostics" (parse ["+full"])

private def checkDaemonFailureContext : IO Unit := withScratchDir fun scratch => do
  let root := scratch / "daemon-failure-context"
  try
    IO.FS.createDirAll root
    discard <| ensureTestControlDir root
    let registryPath ← Beam.Daemon.registryPath root
    let entry : Beam.Daemon.SessionDescriptor := {
      schemaVersion := Beam.Daemon.registrySchemaVersion
      lifecycle := .live
      daemonId := "daemon-test"
      capability := "test-capability"
      pid := 999999999
      ownerPid := 999999999
      port := 42424
      workspace := {
        workspaceId := Beam.Cli.projectDaemonWorkspaceId
        root := root.toString
        leanCmd := "lean --server"
        plugin := "/beam-fixture/beam-plugin"
        toolchain := "leanprover/lean4:test"
        bundleId := "bundle-test"
      }
      configHash := "config-test"
      daemonBin := "/beam-fixture/beam-daemon-test"
      installationRoot := root.toString
      startedAt := "2026-07-02T00:00:00Z"
    }
    IO.FS.writeFile registryPath ((toJson entry).pretty ++ "\n")
    let startupLog ← Beam.Daemon.daemonStartupLogPath root
    IO.FS.writeFile startupLog "line 1\nline 2\n"
    let detail := "synthetic broker transport failure"
    let failure := brokerTransportFailure detail
    let msg ← Beam.Cli.daemonFailureMessage root failure
    requireSubstring "daemon failure context should include registry path" "Beam daemon registry" msg
    requireSubstring "daemon failure context should include daemon id" "daemonId: daemon-test" msg
    requireSubstring "daemon failure context should mark persisted pids as diagnostic"
      "pid: 999999999 (diagnostic only)" msg
    requireSubstring "daemon failure context should include endpoint" "endpoint: tcp://127.0.0.1:42424" msg
    requireSubstring "daemon failure context should include toolchain" "toolchain: leanprover/lean4:test" msg
    requireSubstring "daemon failure context should include bundle id" "bundleId: bundle-test" msg
    requireSubstring "daemon failure context should include daemon log tail" "Beam daemon log tail" msg
    requireSubstring "daemon failure context should include log contents" "line 2" msg
    requireSubstring "daemon failure context should include incident path" "Beam daemon incident:" msg

    let incidentJson ← readSingleDaemonFailureIncidentJson root
    requireJsonNat "daemon failure incident should use schema version" "schemaVersion" 1 incidentJson
    requireJsonString "daemon failure incident should classify the typed transport failure"
      "kind" "brokerTransportFailure" incidentJson
    requireJsonString "daemon failure incident should retain typed operation context"
      "detail" failure.detail incidentJson
    requireJsonString "daemon failure incident should include root"
      "root" root.toString incidentJson
    requireJsonString "daemon failure incident should include registry path"
      "registryPath" registryPath.toString incidentJson
    let incidentRegistryJson ← IO.ofExcept <| incidentJson.getObjVal? "registry"
    let incidentRegistry ← IO.ofExcept <| fromJson? (α := Beam.Daemon.SessionDescriptor) incidentRegistryJson
    require "daemon failure incident should include daemon id"
      (incidentRegistry.daemonId == "daemon-test")
    require "daemon failure incident must redact the per-generation capability"
      (incidentRegistry.capability == "<redacted>")
    requireJsonString "daemon failure incident should include endpoint summary"
      "registryEndpoint" "tcp://127.0.0.1:42424" incidentJson
    requireJsonString "daemon failure incident should include startup log path"
      "startupLogPath" startupLog.toString incidentJson
    requireJsonString "daemon failure incident should include startup log tail"
      "startupLogTail" "line 1\nline 2" incidentJson
  finally
    try
      let control ← Beam.Daemon.controlDir root
      if ← control.pathExists then
        IO.FS.removeDirAll control
    catch _ =>
      pure ()
    try
      if ← root.pathExists then
        IO.FS.removeDirAll root
    catch _ =>
      pure ()

private def checkDaemonFailureUnreadableStartupLog : IO Unit := withScratchDir fun scratch => do
  let root := scratch / "daemon-unreadable-startup-log"
  try
    IO.FS.createDirAll root
    discard <| ensureTestControlDir root
    let startupLog ← Beam.Daemon.daemonStartupLogPath root
    IO.FS.createDir startupLog
    let msg ← Beam.Cli.daemonFailureMessage root <|
      brokerTransportFailure "Beam daemon connection closed"
    requireSubstring "unreadable startup log should preserve original daemon failure"
      "Beam daemon connection closed" msg
    requireSubstring "unreadable startup log should still write incident path"
      "Beam daemon incident:" msg
    require "unreadable startup log should not print daemon log tail"
      (!Beam.Cli.hasSubstring msg "Beam daemon log tail")

    let incidentJson ← readSingleDaemonFailureIncidentJson root
    requireJsonString "unreadable startup log incident should classify transport failure"
      "kind" "brokerTransportFailure" incidentJson
    requireJsonNull "unreadable startup log incident should omit startup log path"
      "startupLogPath" incidentJson
    requireJsonNull "unreadable startup log incident should omit startup log tail"
      "startupLogTail" incidentJson
  finally
    try
      let control ← Beam.Daemon.controlDir root
      if ← control.pathExists then
        IO.FS.removeDirAll control
    catch _ =>
      pure ()
    try
      if ← root.pathExists then
        IO.FS.removeDirAll root
    catch _ =>
      pure ()

private def checkTypedDaemonFailureClassification : IO Unit := withScratchDir fun scratch => do
  let root := scratch / "daemon-typed-failure"
  try
    IO.FS.createDirAll root
    discard <| ensureTestControlDir root
    let callbackDetail := "synthetic stream callback failure"
    let callbackMsg ← Beam.Cli.daemonFailureMessage root <|
      { cause := .streamCallback (IO.userError callbackDetail) }
    require "stream callback failure should preserve its detail" (callbackMsg == callbackDetail)
    require "stream callback failure should not create a daemon incident"
      (← sortedIncidentEntries root).isEmpty

    let invalidDetail := "synthetic invalid response"
    let invalidMsg ← Beam.Cli.daemonFailureMessage root <|
      { cause := .invalidResponse invalidDetail }
    requireSubstring "invalid response should include incident path" "Beam daemon incident:" invalidMsg
    let incidentJson ← readSingleDaemonFailureIncidentJson root
    requireJsonString "invalid response incident should retain its typed classification"
      "kind" "invalidBrokerResponse" incidentJson
    requireJsonString "invalid response incident should retain its detail"
      "detail" invalidDetail incidentJson
  finally
    try
      let control ← Beam.Daemon.controlDir root
      if ← control.pathExists then
        IO.FS.removeDirAll control
    catch _ =>
      pure ()
    try
      if ← root.pathExists then
        IO.FS.removeDirAll root
    catch _ =>
      pure ()

private def testDescriptor (root : System.FilePath) (port : UInt16 := 42424) :
    Beam.Daemon.SessionDescriptor := {
    schemaVersion := Beam.Daemon.registrySchemaVersion
    lifecycle := .live
    daemonId := "daemon-test"
    capability := "test-capability"
    pid := 999999999
    ownerPid := 999999999
    port
    workspace := {
      workspaceId := Beam.Cli.projectDaemonWorkspaceId
      root := root.toString
      leanCmd := "lean --server"
      plugin := "/beam-fixture/beam-plugin"
      toolchain := "leanprover/lean4:test"
      bundleId := "bundle-test"
    }
    configHash := "config-test"
    daemonBin := "/beam-fixture/beam-daemon-test"
    installationRoot := root.toString
    startedAt := "2026-07-05T00:00:00Z"
  }

private def writeTestRegistryEntry
    (root : System.FilePath)
    (port : UInt16 := 42424) : IO Unit := do
  let registryPath ← Beam.Daemon.registryPath root
  discard <| ensureTestControlDir root
  IO.FS.writeFile registryPath ((toJson (testDescriptor root port)).pretty ++ "\n")

private def checkProbeFailureDispositions
    (root : System.FilePath) (entry : Beam.Daemon.SessionDescriptor) : IO Unit := do
  let error := IO.userError "probe fixture failure"
  let samples : List (Beam.Broker.BrokerClientFailureCause × Beam.Cli.ProbeFailureDisposition) := [
    (.transport .connect error, .manualRecoveryRequired),
    (.transport .send error, .unresponsive),
    (.transport .receive error, .unresponsive),
    (.invalidResponse "malformed greeting", .unresponsive),
    (.streamCallback error, .unresponsive),
    (.requestTimeout 2000, .unresponsive),
    (.interrupted, .unresponsive)]
  let control ← Beam.Daemon.controlDir root
  let deliveries : List (String × Beam.Broker.BrokerRequestDelivery) := [
    ("not sent", .notSent),
    ("send attempted", .unconfirmed),
    ("response received", .responseReceived (Beam.Broker.Response.success Json.null))]
  for (cause, beforeSendExpected) in samples do
    for (deliveryLabel, delivery) in deliveries do
      let failure : Beam.Broker.BrokerClientFailure := { cause, delivery }
      let expected := match delivery with
        | .notSent => beforeSendExpected
        | .unconfirmed | .responseReceived _ => .unresponsive
      require s!"probe disposition for {repr failure} ({deliveryLabel})"
        (Beam.Cli.probeFailureDisposition failure == expected)
      let blocker := Beam.Cli.RegistryBlocker.unusable entry (.endpointProbeFailed failure)
      let cli := blocker.cliFailure root control (some "original incident context")
      let some data := cli.failure.error.data? | throw <| IO.userError "missing probe failure data"
      requireJsonString "probe failure preserves generation" "generation" entry.daemonId data
      let detail ← IO.ofExcept <| data.getObjValAs? String "detail"
      requireSubstring "probe failure preserves detail" failure.detail detail
      requireJsonString "probe failure preserves incident context" "diagnostics" "original incident context" data
      require "probe failures exit 1" (cli.exitCode == 1)
      match expected with
      | .manualRecoveryRequired =>
          require "manual recovery is conditional, not proof of settlement"
            (cli.failure.error.code == "sessionRecoveryRequired" && cli.remedyCommand?.isSome)
          let precondition ← IO.ofExcept <| data.getObjValAs? String "recoveryPrecondition"
          requireSubstring "all producer lifetimes remain an operator prerequisite" "all other producers" precondition
      | .unresponsive =>
          require "uncertain probes never advertise recovery"
            (cli.failure.error.code == "sessionUnresponsive" && cli.remedyCommand?.isNone &&
              (data.getObjVal? "remedyCommand").toOption.isNone)

private def failureCode (result : Except Beam.Cli.CliFailure α) : String :=
  match result with
  | .ok _ => "ok"
  | .error failure => failure.failure.error.code

private def selectionName : Beam.Cli.RegistrySelection → String
  | .absent => "absent" | .selected _ => "selected" | .draining _ => "draining"
  | .selectorMismatch _ => "selectorMismatch" | .invalid _ => "invalid"

private def observationName : Beam.Cli.RegistryObservation → String
  | .absent => "absent" | .live _ => "live" | .selectorMismatch _ => "selectorMismatch"
  | .unresponsive .. => "unresponsive"
  | .recoveryRequired (.invalid _) => "invalid"
  | .recoveryRequired (.unusable _ (.endpointProbeFailed _)) => "endpointProbeFailed"
  | .recoveryRequired (.unusable _ (.wrongEndpointRoot _)) => "wrongEndpointRoot"
  | .recoveryRequired (.unusable _ (.wrongGeneration _)) => "wrongGeneration"
  | .recoveryRequired (.unusable _ .shutdownUnconfirmed) => "shutdownUnconfirmed"

/-- Session selection, observation, stop, recovery and attachment decide from what was read or
probed; none of these rows needs a registry file, endpoint or lock. -/
private def checkSessionDecisions : Except String Unit := do
  let root : System.FilePath := "/beam-fixture/root"
  let dir : System.FilePath := "/beam-fixture/session"
  let entry := testDescriptor root
  let draining := { entry with lifecycle := .draining }
  let connect : Beam.Broker.BrokerClientFailure :=
    { cause := .transport .connect (IO.userError "refused"), delivery := .notSent }
  let sent : Beam.Broker.BrokerClientFailure :=
    { cause := .transport .receive (IO.userError "closed"), delivery := .unconfirmed }
  for (label, read, rootMatches, expected) in [
      ("absent", Beam.Daemon.RegistryRead.absent, true, "absent"),
      ("invalid", .invalid (.unsupportedSchema 999), true, "invalid"),
      ("another root", .current entry, false, "selectorMismatch"),
      ("another root while draining", .current draining, false, "selectorMismatch"),
      ("draining", .current draining, true, "draining"),
      ("live", .current entry, true, "selected")] do
    let selection := Beam.Cli.selectRegistry read rootMatches
    pureRequire s!"{label} selects {expected}" (selectionName selection == expected)
    -- Only a selected descriptor is probed, exactly once.
    let probe : Beam.Daemon.SessionDescriptor → StateM Nat Beam.Daemon.DaemonGenerationStatus :=
      fun _ => modify (· + 1) *> pure .exact
    let (_, probes) := (selection.observe probe).run 0
    pureRequire s!"{label} probes {probes} times" (probes == if expected == "selected" then 1 else 0)
  for (status, expected) in [(Beam.Daemon.DaemonGenerationStatus.exact, "live"),
      (.probeFailed connect, "endpointProbeFailed"), (.probeFailed sent, "unresponsive"),
      (.wrongRoot "/elsewhere", "wrongEndpointRoot"), (.wrongGeneration "/beam-fixture/root", "wrongGeneration")] do
    pureRequire s!"probe status observes {expected}" (observationName (Beam.Cli.observeGeneration entry status) == expected)
  -- Stop fences only a live generation; every other observation is typed.
  for (observation, expected) in [(Beam.Cli.RegistryObservation.absent, "ok"), (.live entry, "ok"),
      (.recoveryRequired (.unusable entry .shutdownUnconfirmed), "sessionShutdownUnconfirmed"),
      (.unresponsive entry sent, "sessionUnresponsive"),
      (.recoveryRequired (.unusable entry (.endpointProbeFailed connect)), "sessionRecoveryRequired")] do
    pureRequire s!"stop of {observationName observation} is {expected}"
      (failureCode (Beam.Cli.stopTarget root dir observation) == expected)
  pureRequire "stop of an absent session is no transition" ((Beam.Cli.stopTarget root dir .absent).toOption == some none)
  pureRequire "stop of a live session targets it" ((Beam.Cli.stopTarget root dir (.live entry)).toOption == some (some entry))
  pureRequire "stop of another root refuses" (failureCode (Beam.Cli.stopTarget root dir (.selectorMismatch entry)) != "ok")
  -- The fence is written only over the same, still-live generation.
  pureRequire "the fence drains the exact generation"
    ((Beam.Cli.drainFence root dir entry (.current entry)).toOption == some draining)
  pureRequire "an existing fence is unconfirmed shutdown"
    (failureCode (Beam.Cli.drainFence root dir entry (.current draining)) == "sessionShutdownUnconfirmed")
  for (label, read) in [("replaced", Beam.Daemon.RegistryRead.current { entry with daemonId := "replacement" }),
      ("removed", .absent), ("unreadable", .invalid (.malformed "fixture"))] do
    match Beam.Cli.drainFence root dir entry read with
    | .ok _ => throw s!"a {label} descriptor was fenced"
    | .error failure => pureRequireSubstring s!"a {label} descriptor sends no shutdown" "was not sent" failure.failure.error.message
  -- After the fence commits, delivery is a typed transition, never a failure.
  pureRequire "acknowledged delivery"
    (match Beam.Cli.ProjectDaemonStopDelivery.ofReply (.ok (.successResult Json.null)) with | .acknowledged => true | _ => false)
  pureRequire "failed delivery stays a stop transition"
    (match Beam.Cli.ProjectDaemonStopDelivery.ofReply (.error sent) with | .failed _ => true | _ => false)
  -- Recovery quarantines only a descriptor whose endpoint connection was never established.
  pureRequire "recovery names the recorded generation" (failureCode (Beam.Cli.recoveryGeneration "other" entry) == "invalidParams")
  pureRequire "recovery accepts the recorded generation" (failureCode (Beam.Cli.recoveryGeneration entry.daemonId entry) == "ok")
  pureRequire "recovery refuses another root's session" (failureCode (Beam.Cli.recoveryRoot root entry false) != "ok")
  for (status, expected) in [(Beam.Daemon.DaemonGenerationStatus.probeFailed connect, "ok"),
      (.probeFailed sent, "sessionUnresponsive"), (.exact, "setupError"),
      (.wrongRoot "/elsewhere", "setupError"), (.wrongGeneration "/beam-fixture/root", "setupError")] do
    pureRequire s!"recovery after {repr status} is {expected}"
      (failureCode (Beam.Cli.recoveryDecision root dir entry status) == expected)
  -- A responding generation sends the operator to its owner, never into a stop/recover loop.
  let .error responding := Beam.Cli.recoveryDecision root dir entry .exact
    | throw "recovered a responding generation"
  pureRequire "a responding generation names its owner and supervisor, and offers no command"
    (responding.remedyCommand?.isNone && responding.failure.error.message ==
      "Beam session daemon-test still responds. Let its original owner finish cleanup, " ++
        "or use its supervisor to stop the original generation. Independently verify that " ++
        "the owner, daemon, and all other producers have stopped before manual recovery")
  -- Attachment uses only a selected generation built for the current target.
  match Beam.Cli.attachTarget root dir .absent with
  | .ok _ => throw "attached to an absent session"
  | .error failure =>
      pureRequire "an absent owner has its own exit and exact serve remedy"
        (failure.failure.error.code == "noLiveSession" && failure.exitCode == 3 &&
          failure.remedyCommand? == some (Beam.Cli.wrapperSessionCommand root dir .serve))
  for (selection, expected) in [(Beam.Cli.RegistrySelection.selected entry, "ok"),
      (.draining draining, "sessionShutdownUnconfirmed"), (.invalid (.unsupportedSchema 999), "sessionRecoveryRequired")] do
    pureRequire s!"attach to {selectionName selection} is {expected}"
      (failureCode (Beam.Cli.attachTarget root dir selection) == expected)
  pureRequire "attach to another root refuses" (failureCode (Beam.Cli.attachTarget root dir (.selectorMismatch entry)) != "ok")
  pureRequire "attach requires the current target's configuration"
    (failureCode (Beam.Cli.attachConfig root dir entry "another-config") != "ok" &&
      failureCode (Beam.Cli.attachConfig root dir entry entry.configHash) == "ok")
  -- A configuration mismatch stops the recorded owner through its own installation.
  let owned := { entry with installationRoot := "/beam-fixture/old installation" }
  let .error mismatch := Beam.Cli.attachConfig root dir owned "another-config"
    | throw "attached with another configuration"
  pureRequire "configuration mismatch names the owning installation's stop"
    (mismatch.failure.error.code == "setupError" && mismatch.remedyCommand? == some {
      executable := "/beam-fixture/old installation/bin/lean-beam"
      arguments := #["--root", "/beam-fixture/root", "--session-dir", "/beam-fixture/session", "stop"] })
  let some data := mismatch.failure.error.data? | throw "configuration mismatch lost its data"
  for (field, value) in [("root", "/beam-fixture/root"), ("sessionDir", "/beam-fixture/session"),
      ("generation", "daemon-test"), ("installationRoot", "/beam-fixture/old installation"),
      ("recordedConfigHash", "config-test"), ("requestedConfigHash", "another-config")] do
    pureRequire s!"configuration mismatch keeps {field}" ((data.getObjValAs? String field).toOption == some value)
  pureRequire "configuration mismatch waits for every producer before serve"
    ((data.getObjValAs? String "recoveryPrecondition").toOption == some
      ("Use the original Beam installation at /beam-fixture/old installation to stop its foreground owner. " ++
        "Wait until that owner, its daemon, and all other producers have stopped before starting " ++
        "serve with the desired configuration."))
  pureRequireSubstring "configuration mismatch has a fallback without the owning executable"
    "If the owning installation's executable no longer exists, interrupt the original foreground owner or use its supervisor."
    mismatch.failure.error.message
  -- An unusable descriptor has unknown ownership: it names the exact file and offers no command.
  let .error invalid := Beam.Cli.attachTarget root dir (.invalid (.unsupportedSchema 999))
    | throw "attached to an unusable descriptor"
  pureRequire "an unusable descriptor offers no command"
    (invalid.failure.error.code == "sessionRecoveryRequired" && invalid.remedyCommand?.isNone)
  let some data := invalid.failure.error.data? | throw "an unusable descriptor lost its data"
  for (field, value) in [("root", "/beam-fixture/root"), ("sessionDir", "/beam-fixture/session"),
      ("descriptorPath", "/beam-fixture/session/beam-daemon.json"),
      ("recoveryPrecondition",
        "Independently establish that the original owner, daemon, and all other producers have stopped.")] do
    pureRequire s!"an unusable descriptor keeps {field}" ((data.getObjValAs? String field).toOption == some value)
  pureRequire "an unusable descriptor has no generation" (data.getObjVal? "generation").toOption.isNone
  pureRequireSubstring "an unusable descriptor is archived only by the operator"
    "Only then archive this exact descriptor to a distinct, unused path; otherwise leave it in place."
    invalid.failure.error.message
  -- A mismatched recovery generation names the recorded one and offers no command.
  let .error generation := Beam.Cli.recoveryGeneration "requested ' generation" entry
    | throw "recovered another generation"
  pureRequire "a mismatched generation is a usage error without a command"
    (generation.exitCode == 2 && generation.remedyCommand?.isNone &&
      ((generation.failure.error.data?.getD Json.null).getObjValAs? String "generation").toOption == some "daemon-test")
  pureRequireSubstring "a mismatched generation names the recorded one"
    "recovery generation 'requested ' generation' does not match recorded generation 'daemon-test'"
    generation.failure.error.message

/-- With no owner, attaching, stopping, recovering and observing write nothing; an exact session
path that is not private, or is a symbolic link, is refused without writing through it. -/
private def checkAbsentSessionCommands : IO Unit := withScratchDir fun scratch => do
  let root := scratch / "absent-session"
  IO.FS.createDirAll root
  let control := scratch / "session"
  let selection := some control
  let admit := fun (_ : Beam.Cli.WrapperSessionCommand) (_ _ : System.FilePath) (_ : Beam.Daemon.SessionDescriptor) =>
    (pure () : Beam.Cli.CliM Unit)
  let commands : IO Unit := do
    let .error failure ← (Beam.Cli.withProjectDaemon (fun _ => pure "config") root (fun _ => pure ())
        (explicitControlDir? := selection)).run
      | throw <| IO.userError "attached without an owner"
    require "attachment without an owner is noLiveSession" (failure.failure.error.code == "noLiveSession")
    let .absent ← cliValue <| Beam.Cli.shutdownRegisteredProjectDaemon admit root selection
      | throw <| IO.userError "stop without an owner changed state"
    let .absent ← cliValue <| Beam.Cli.recoverProjectDaemon admit root "absent-generation" selection
      | throw <| IO.userError "recovery without an owner changed state"
    let .absent ← Beam.Cli.observeProjectRegistry root selection
      | throw <| IO.userError "status without an owner is not absent"
  commands
  require "absent commands create no session directory" !(← control.pathExists)
  IO.FS.createDirAll control
  IO.setAccessRights control { user := { read := true, write := true, execution := true } }
  commands
  require "absent commands create no lock or descriptor" (← control.readDir).isEmpty
  IO.setAccessRights control
    { user := { read := true, write := true, execution := true },
      group := { read := true, execution := true }, other := { read := true, execution := true } }
  let message ← failureMessage "a non-private session directory"
    (cliValue <| Beam.Cli.recoverProjectDaemon admit root "absent-generation" selection)
  requireSubstring "a non-private session directory names its mode" "existing mode is 0755, expected 0700" message
  let attached ← failureMessage "attach over a non-private session directory"
    (cliValue <| Beam.Cli.withProjectDaemon (fun _ => pure "config") root (fun _ => pure ())
      (explicitControlDir? := selection))
  requireSubstring "attach over a non-private session directory names its mode"
    "existing mode is 0755, expected 0700" attached
  require "a refused non-private session directory keeps its mode"
    ((← Beam.observePrivateDir control) == .nonPrivate (.posixMode 0o755))
  require "a refused non-private session directory stays empty" (← control.readDir).isEmpty
  IO.FS.removeDir control
  let target := scratch / "symlink-target"
  IO.FS.createDirAll target
  makeSymlink target control
  let message ← failureMessage "a symlinked session path"
    (cliValue <| Beam.Cli.recoverProjectDaemon admit root "absent-generation" selection)
  requireSubstring "a symlinked session path explains the exact-path boundary" "symbolic links are not accepted" message
  require "a refused symlinked session path writes nothing through it" (← target.readDir).isEmpty

/-- Every session command over a descriptor it cannot act on fails with that descriptor's typed
failure and changes nothing in the exact session directory: unusable leaves (undecodable,
directory, symbolic link), a configuration mismatch, an unconfirmed shutdown, and a recovery
generation mismatch, which is refused before ownership admission. -/
private def checkDescriptorRemedies : IO Unit := withScratchDir fun scratch => do
  let root := scratch / "project ' with spaces"
  IO.FS.createDirAll root
  let control := scratch / "session ' with spaces"
  let registry := control / "beam-daemon.json"
  let selection := some control
  let linked := scratch / "linked-descriptor"
  let admitted ← IO.mkRef 0
  let admit := fun (_ : Beam.Cli.WrapperSessionCommand) (_ _ : System.FilePath) (_ : Beam.Daemon.SessionDescriptor) =>
    (do admitted.modify (· + 1); throw <| Beam.Cli.CliFailure.make "fixtureAdmission" "fixture admission" : Beam.Cli.CliM Unit)
  let desired : Beam.Cli.DesiredConfig := { root, runtime := {
    command := "/missing/lean", plugin := "/missing/plugin", toolchain := "test"
    identity := ⟨"/missing/installation", "test-bundle"⟩, daemonBin := "/missing/beam-daemon" } }
  let attach := Beam.Cli.withProjectDaemon (fun _ => pure "requested-config") root (fun _ => pure ()) selection
  let serve := Beam.Cli.withProjectDaemonOwner (fun _ => pure desired) root selection (fun _ => pure ())
  let stop := discard <| Beam.Cli.shutdownRegisteredProjectDaemon admit root selection
  let recover (generation : String) := discard <| Beam.Cli.recoverProjectDaemon admit root generation selection
  let doctor := Beam.Cli.doctor "." (fun _ => attach.map fun _ => [])
    { explicitRoot? := some root, explicitControlDir? := selection }
  -- Each scenario starts from a fresh private directory holding a lock sentinel and one leaf.
  let prepare (leaf : IO Unit) : IO (Array (String × ByteArray)) := do
    if ← control.pathExists then IO.FS.removeDirAll control
    IO.FS.createDirAll control
    IO.setAccessRights control { user := { read := true, write := true, execution := true } }
    IO.FS.writeFile (control / "lock") "fixture lock sentinel"
    leaf
    snapshot control
  let expect (label code : String) (before : Array (String × ByteArray)) (command : Beam.Cli.CliM Unit) :
      IO Beam.Cli.CliFailure := do
    let .error failure ← command.run | throw <| IO.userError s!"{label} succeeded"
    require s!"{label} is {code}, not {failure.failure.error.code}" (failure.failure.error.code == code)
    require s!"{label} changed the session directory" ((← snapshot control) == before)
    pure failure
  let entry := testDescriptor root
  let unusable : List (String × IO Unit) := [
    ("unsupported schema", IO.FS.writeFile registry "{\"schemaVersion\":999}"),
    ("malformed", IO.FS.writeFile registry "{"),
    ("schema-less", IO.FS.writeFile registry "{}"),
    ("directory", do IO.FS.createDirAll registry; IO.FS.writeFile (registry / "keep") "evidence"),
    ("symbolic link", do IO.FS.writeFile linked "do not follow"; makeSymlink linked registry)]
  for (leaf, write) in unusable do
    let before ← prepare write
    for (command, code, action) in [("attach", "sessionRecoveryRequired", attach),
        ("serve", "sessionRecoveryRequired", serve), ("stop", "sessionRecoveryRequired", stop),
        ("recover", "setupError", recover "daemon-test"), ("doctor", "sessionRecoveryRequired", doctor)] do
      let failure ← expect s!"{command} over a {leaf} descriptor" code before action
      let some data := failure.failure.error.data? | throw <| IO.userError s!"{command} lost descriptor data"
      requireJsonString s!"{command} names the exact {leaf} descriptor" "descriptorPath" registry.toString data
      if command == "doctor" then
        require "doctor keeps the registry line" (failure.contextLines.contains s!"registry: {registry}")
  require "no unusable descriptor reached ownership admission" ((← admitted.get) == 0)
  require "a linked descriptor is never written through" ((← IO.FS.readFile linked) == "do not follow")
  -- Attachment and doctor refuse another configuration without touching the recorded session.
  let before ← prepare (IO.FS.writeFile registry ((toJson entry).pretty ++ "\n"))
  let stopOwner : Beam.CommandInvocation := {
    executable := (root / "bin" / "lean-beam").toString
    arguments := #["--root", root.toString, "--session-dir", control.toString, "stop"] }
  for (command, action) in [("attach", attach), ("doctor", doctor)] do
    let failure ← expect s!"{command} with another configuration" "setupError" before action
    require s!"{command} with another configuration stops the recorded owner"
      (failure.remedyCommand? == some stopOwner)
  -- Recovery validates the generation before ownership admission, then admits before acting.
  let failure ← expect "recovery of another generation" "invalidParams" before (recover "other-generation")
  require "recovery of another generation offers no command" failure.remedyCommand?.isNone
  require "a mismatched generation never reaches admission" ((← admitted.get) == 0)
  discard <| expect "recovery of the recorded generation" "fixtureAdmission" before (recover entry.daemonId)
  require "the recorded generation reaches admission once" ((← admitted.get) == 1)
  -- Serve never replaces an unconfirmed shutdown fence.
  let before ← prepare (IO.FS.writeFile registry ((toJson { entry with lifecycle := .draining }).pretty ++ "\n"))
  discard <| expect "serve over an unconfirmed shutdown" "sessionShutdownUnconfirmed" before serve
  -- Another root's session through this selection: commands name its recorded selector, never
  -- probe it, and change nothing. Recovery admits ownership, then refuses the foreign root.
  let other ← do
    IO.FS.createDirAll (scratch / "other project")
    Beam.resolveExistingPath (scratch / "other project")
  let foreign := testDescriptor other
  let before ← prepare (IO.FS.writeFile registry ((toJson foreign).pretty ++ "\n"))
  let .selectorMismatch observed ← Beam.Cli.observeProjectRegistry root selection
    | throw <| IO.userError "status of another root's session is not a selector mismatch"
  require "status keeps the recorded generation" (observed.daemonId == foreign.daemonId)
  require "status changed the session directory" ((← snapshot control) == before)
  let recordedStatus := Beam.Cli.wrapperSessionCommand other control .status
  for (command, action) in [("attach", attach), ("serve", serve), ("stop", stop)] do
    let failure ← expect s!"{command} through another root's session" "setupError" before action
    requireSubstring s!"{command} names the recorded workspace"
      s!"Beam session daemon-test in {control} belongs to workspace {other}" failure.failure.error.message
    require s!"{command} offers the recorded exact selector" (failure.remedyCommand? == some recordedStatus)
  let admitAny := fun (_ : Beam.Cli.WrapperSessionCommand) (_ _ : System.FilePath) (_ : Beam.Daemon.SessionDescriptor) =>
    (pure () : Beam.Cli.CliM Unit)
  let failure ← expect "recovery through another root" "setupError" before
    (discard <| Beam.Cli.recoverProjectDaemon admitAny root foreign.daemonId selection)
  require "recovery through another root names the generation and the recorded root"
    (failure.failure.error.message ==
      s!"selected root {root} is not the workspace in session daemon-test; recorded workspace root: {other}")
  -- Serve refuses a symbolic-link startup log before it spawns a daemon or publishes a descriptor:
  -- the configured daemon binary does not exist, so any later failure would read differently.
  let logTarget := scratch / "startup-log-target"
  IO.FS.writeFile logTarget "keep these bytes"
  let before ← prepare (makeSymlink logTarget (control / "beam-daemon-startup.log"))
  let refused ← failureMessage "serve over a symbolic-link startup log" (cliValue serve)
  requireSubstring "serve names the unsafe startup log"
    s!"unsafe Beam daemon startup log {control / "beam-daemon-startup.log"}: symbolic links are not accepted"
    refused
  require "a refused startup log leaves the session directory unchanged" ((← snapshot control) == before)
  require "a refused startup log is never written through" ((← IO.FS.readFile logTarget) == "keep these bytes")

private def checkRecoveryGenerationRecheck : IO Unit := withScratchDir fun scratch => do
  let root := scratch / "recovery-generation-test"
  try
    IO.FS.createDirAll root
    let endpoint ← withBrokerListener fun _ endpoint => pure endpoint
    let .tcp port := endpoint
    writeTestRegistryEntry root port
    let registry ← Beam.Daemon.registryPath root
    let .current entry ← Beam.Daemon.readRegistry root
      | throw <| IO.userError "missing recovery fixture descriptor"
    let replacements : List (String × Beam.Daemon.SessionDescriptor) := [
      ("generation", { entry with daemonId := "replacement-generation", capability := "replacement-capability" }),
      ("capability", { entry with capability := "replacement-capability" }),
      ("root", { entry with workspace := { entry.workspace with root := (root / "different-workspace").toString } }),
      ("installation", { entry with installationRoot := (root / "different-installation").toString })]
    for (label, replacement) in replacements do
      IO.FS.writeFile registry ((toJson entry).pretty ++ "\n")
      let replacementText := (toJson replacement).pretty ++ "\n"
      let admit := fun (_ : Beam.Cli.WrapperSessionCommand) (_ _ : System.FilePath) (_ : Beam.Daemon.SessionDescriptor) =>
        (show Beam.Cli.CliM Unit from do IO.FS.writeFile registry replacementText)
      let failure ← expectCliErrorMessage s!"recovery must recheck the {label}" <|
        Beam.Cli.recoverProjectDaemon admit root entry.daemonId
      requireSubstring "recovery descriptor recheck" "descriptor changed" failure
      require "recovery must preserve the replacement descriptor"
        ((← IO.FS.readFile registry) == replacementText)
    let control ← Beam.Daemon.controlDir root
    for leaf in ← control.readDir do
      require "recovery must not quarantine a replacement generation"
        (!leaf.fileName.startsWith "beam-daemon.recovered-")
  finally
    if ← root.pathExists then IO.FS.removeDirAll root

private def checkServeDoesNotProbe : IO Unit := withScratchDir fun scratch => do
  let root := scratch / "serve-no-probe ' "
  let runtime : Beam.Runtime.Description := {
    command := "/missing/lean", plugin := "/missing/plugin", toolchain := "test"
    identity := ⟨"/missing/installation", "test-bundle"⟩
    daemonBin := "/missing/beam-daemon"
  }
  let desired : Beam.Cli.DesiredConfig := { root, runtime }
  try
    for matching in [true, false] do
      withBrokerListener (fun listener endpoint => do
        let .tcp port := endpoint
        writeTestRegistryEntry root port
        let registry ← Beam.Daemon.registryPath root
        let .current entry ← Beam.Daemon.readRegistry root
          | throw <| IO.userError "missing serve admission fixture"
        let entry := { entry with configHash := if matching then desired.configHash else "different-config" }
        let original := (toJson entry).pretty ++ "\n"
        IO.FS.writeFile registry original
        let result ← (Beam.Cli.withProjectDaemonOwner (fun _ => pure desired) root none
          (fun _ => pure ())).run
        -- Only our marker may be queued on this otherwise silent listener. A hidden probe would
        -- leave an earlier connection here, even if its timeout or failure were later ignored.
        let marker ← Beam.Broker.Transport.connect endpoint
        try
          Beam.Broker.Transport.sendMsg marker "no-serve-probe"
          let accepted ← Beam.Broker.Transport.accept listener
          try
            let deadline := (← IO.monoNanosNow) + 5000000000
            require "serve must not connect to the recorded endpoint"
              ((← Beam.Broker.Transport.recvMsgUntil accepted deadline) == some "no-serve-probe")
          finally
            Beam.Broker.Transport.closeConnection accepted
        finally
          Beam.Broker.Transport.closeConnection marker
        let .error failure := result | throw <| IO.userError "serve replaced an existing descriptor"
        require "existing descriptors produce setupError" (failure.failure.error.code == "setupError")
        let control ← Beam.Daemon.controlDir root
        require "serve gives the exact status selector"
          (failure.remedyCommand? == some (Beam.Cli.wrapperSessionCommand root control .status))
        let some data := failure.failure.error.data? | throw <| IO.userError "missing serve failure data"
        requireJsonString "serve preserves recorded generation" "generation" entry.daemonId data
        requireJsonString "serve identifies recorded configuration" "recordedConfigHash" entry.configHash data
        requireJsonString "serve identifies requested configuration" "requestedConfigHash" desired.configHash data
        require "serve preserves descriptor bytes" ((← IO.FS.readFile registry) == original)
      ) (backlog := 3)
  finally
    if ← root.pathExists then IO.FS.removeDirAll root

private def checkUnconfirmedShutdown : IO Unit := withScratchDir fun scratch => do
  let root := scratch / "unconfirmed-shutdown ' "
  try
    let endpoint ← withBrokerListener fun _ endpoint => pure endpoint
    let .tcp port := endpoint
    writeTestRegistryEntry root port
    let registry ← Beam.Daemon.registryPath root
    let control ← Beam.Daemon.controlDir root
    let .current original ← Beam.Daemon.readRegistry root
      | throw <| IO.userError "missing shutdown fixture descriptor"
    let entry := { original with lifecycle := .draining }
    let bytes := (toJson entry).pretty ++ "\n"
    IO.FS.writeFile registry bytes
    match ← Beam.Cli.observeProjectRegistry root with
    | .recoveryRequired (.unusable observed .shutdownUnconfirmed) =>
        require "shutdown observation preserves the generation" (observed == entry)
    | _ => throw <| IO.userError "unfinished shutdown must not promise an active owner"
    require "status preserves the unconfirmed shutdown descriptor" ((← IO.FS.readFile registry) == bytes)
    let .error doctorFailure ← (Beam.Cli.doctor root
        (fun _ => throw <| Beam.Cli.CliFailure.setup "fixture inspection unavailable")
        { explicitRoot? := some root }).run
      | throw <| IO.userError "doctor fixture inspection unexpectedly succeeded"
    let diagnostics := doctorFailure.contextLines
    require "doctor reports unconfirmed shutdown without prescribing recovery"
      (diagnostics.contains "daemon status: shutdown completion unconfirmed")
    require "doctor retains the exact shutdown generation"
      (diagnostics.contains s!"daemon generation: {entry.daemonId}")
    require "doctor preserves the unconfirmed shutdown descriptor" ((← IO.FS.readFile registry) == bytes)
    let actions : List (String × Beam.Cli.CliM Unit) := [
      ("repeated stop", do
        discard <| Beam.Cli.shutdownRegisteredProjectDaemon (fun _ _ _ _ => pure ()) root),
      ("attachment", Beam.Cli.withProjectDaemon (fun _ => pure entry.configHash) root
        (fun _ => throw <| Beam.Cli.CliFailure.internal (IO.userError "unexpected attachment")))]
    for (label, action) in actions do
      let .error failure ← action.run | throw <| IO.userError s!"{label} ignored the shutdown fence"
      require label (failure.exitCode == 1 && failure.failure.error.code == "sessionShutdownUnconfirmed")
      requireSubstring "shutdown does not infer owner death" "completion is unconfirmed" failure.failure.error.message
      require "shutdown remedy observes the exact session instead of recovering it"
        (failure.remedyCommand? == some (Beam.Cli.installationSessionCommand
          (System.FilePath.mk entry.installationRoot) root control .status))
      let some data := failure.failure.error.data? | throw <| IO.userError "missing shutdown recovery data"
      requireJsonString "shutdown recovery generation" "generation" entry.daemonId data
      require "conditional shutdown recovery selects the owning installation"
        ((data.getObjValAs? Beam.CommandInvocation "recoveryCommand").toOption ==
          some (Beam.Cli.installationSessionCommand (System.FilePath.mk entry.installationRoot)
            root control (.recoverGeneration entry.daemonId)))
      let precondition ← IO.ofExcept <| data.getObjValAs? String "recoveryPrecondition"
      requireSubstring "all producers must stop before recovery" "all other producers" precondition
      require "observation preserves the shutdown fence" ((← IO.FS.readFile registry) == bytes)
    -- This fixture owns no processes. Its closed endpoint and complete lack of producers are
    -- independently established here; the observation above does not establish those facts.
    match ← cliValue <| Beam.Cli.recoverProjectDaemon (fun _ _ _ _ => pure ()) root entry.daemonId with
    | .recoveredGeneration generation archived =>
        require "manual recovery retains the exact shutdown generation" (generation == entry.daemonId)
        require "manual recovery preserves shutdown evidence" ((← IO.FS.readFile archived) == bytes)
    | _ => throw <| IO.userError "explicit shutdown recovery did not quarantine the fixture"
    require "explicit recovery removes the original fence" (!(← registry.pathExists))
  finally
    if ← root.pathExists then IO.FS.removeDirAll root

/-- A descriptor whose authenticated endpoint answers for another root: `stop` and recovery each
probe it with `stats` only, refuse with their typed failure, and preserve the descriptor bytes. -/
private def checkWrongRootEndpoint : IO Unit := withScratchDir fun scratch => do
  let root := scratch / "wrong-root-endpoint"
  let elsewhere := scratch / "served-elsewhere"
  IO.FS.createDirAll root
  IO.FS.createDirAll elsewhere
  let elsewhere ← Beam.resolveExistingPath elsewhere
  withBrokerListener fun listener endpoint => do
    let .tcp port := endpoint
    writeTestRegistryEntry root port
    let registry ← Beam.Daemon.registryPath root
    let .current entry ← Beam.Daemon.readRegistry root
      | throw <| IO.userError "missing wrong-root fixture descriptor"
    let bytes ← IO.FS.readBinFile registry
    let stats := Json.mkObj [("root", toJson elsewhere.toString), ("daemonIdentity", toJson entry.identity)]
    -- Answer one connection as the recorded generation, serving `elsewhere`, and return its request.
    let answerOnce : IO (Task (Except IO.Error String)) := IO.asTask (prio := .dedicated) do
      let conn ← Beam.Broker.Transport.accept listener
      try
        Beam.Broker.Transport.sendMsg conn <| (toJson <| Beam.Broker.ServerHello.current entry.identity).compress
        let request ← Beam.Broker.Transport.recvMsg conn
        Beam.Broker.Transport.sendMsg conn <|
          (toJson <| Beam.Broker.StreamMessage.response none (Beam.Broker.Response.success stats)).compress
        pure request
      finally Beam.Broker.Transport.closeConnection conn
    let actions : List (String × String × String × Beam.Cli.CliM Unit) := [
      ("stop", "sessionRecoveryRequired", s!"the recorded endpoint serves another root: {elsewhere}",
        discard <| Beam.Cli.shutdownRegisteredProjectDaemon (fun _ _ _ _ => pure ()) root),
      ("recovery", "setupError",
        s!"Beam session {entry.daemonId} has an authenticated endpoint that serves another root " ++
          s!"({elsewhere}); recovery preserved the descriptor",
        discard <| Beam.Cli.recoverProjectDaemon (fun _ _ _ _ => pure ()) root entry.daemonId)]
    for (label, code, message, action) in actions do
      let answered ← answerOnce
      let .error failure ← action.run | throw <| IO.userError s!"{label} accepted another root's endpoint"
      let request ← IO.ofExcept (← IO.wait answered)
      let request ← IO.ofExcept <| Json.parse request >>= fromJson? (α := Beam.Broker.Request)
      require s!"{label} only probes the endpoint" (request.payload.op.key == "stats")
      require s!"{label} is {code}, not {failure.failure.error.code}" (failure.failure.error.code == code)
      requireSubstring s!"{label} names the root the endpoint serves" message failure.failure.error.message
      require s!"{label} preserves the descriptor bytes" ((← IO.FS.readBinFile registry) == bytes)

private def checkTypedRegistryReads : IO Unit := withScratchDir fun scratch => do
  let root := scratch / "typed-registry-test"
  try
    IO.FS.createDirAll root
    discard <| ensureTestControlDir root
    let registryPath ← Beam.Daemon.registryPath root

    match ← Beam.Daemon.readRegistry root with
    | .absent => pure ()
    | state => throw <| IO.userError s!"missing registry was classified as {state.status}"

    IO.FS.writeFile registryPath "{\"daemonId\":\"legacy\"}\n"
    match ← Beam.Daemon.readRegistry root with
    | .invalid .missingSchema => pure ()
    | state => throw <| IO.userError s!"schema-less descriptor was classified as {state.status}"

    IO.FS.writeFile registryPath "{\"schemaVersion\":999}\n"
    match ← Beam.Daemon.readRegistry root with
    | .invalid (.unsupportedSchema 999) => pure ()
    | state => throw <| IO.userError s!"unsupported registry was classified as {state.status}"

    IO.FS.writeFile registryPath "{\"schemaVersion\":2}\n"
    match ← Beam.Daemon.readRegistry root with
    | .invalid (.unsupportedSchema 2) => pure ()
    | state => throw <| IO.userError s!"superseded multi-workspace registry was classified as {state.status}"

    IO.FS.writeFile registryPath "{\"schemaVersion\":\"one\"}\n"
    match ← Beam.Daemon.readRegistry root with
    | .invalid (.malformed detail) =>
        require "mistyped registry schemaVersion should be malformed"
          (detail.contains "invalid registry schemaVersion")
    | state => throw <| IO.userError s!"mistyped registry version was classified as {state.status}"

    IO.FS.writeFile registryPath "{"
    match ← Beam.Daemon.readRegistry root with
    | .invalid (.malformed detail) =>
        require "malformed registry should preserve parse context" (detail.contains "invalid registry JSON")
    | state => throw <| IO.userError s!"malformed registry was classified as {state.status}"

    IO.FS.writeFile registryPath
      ("{\"schemaVersion\":" ++ toString Beam.Daemon.registrySchemaVersion ++ "}\n")
    match ← Beam.Daemon.readRegistry root with
    | .invalid (.malformed detail) =>
        require "incomplete current registry should preserve schema context"
          (detail.contains "invalid registry schema")
    | state => throw <| IO.userError s!"incomplete registry was classified as {state.status}"

    writeTestRegistryEntry root
    match ← Beam.Daemon.readRegistry root with
    | .current entry =>
        require "current registry should preserve its generation capability"
          (entry.capability == "test-capability")
        checkProbeFailureDispositions root entry
    | state => throw <| IO.userError s!"current registry was classified as {state.status}"

    let longGeneration := String.ofList <| List.replicate 100000 'x'
    match ← (Beam.Cli.recoverProjectDaemon
        (fun _ _ _ _ => throw <| Beam.Cli.CliFailure.internal
          (IO.userError "mismatched generation reached ownership admission")) root longGeneration).run with
    | .ok _ => throw <| IO.userError "long mismatched generation unexpectedly recovered"
    | .error failure =>
        require "long recovery generation is a bounded usage failure"
          (failure.exitCode == 2 && failure.failure.error.code == "invalidParams" &&
            failure.failure.error.message.length < 1024)
        let some data := failure.failure.error.data? | throw <| IO.userError "missing recovery argument data"
        let argument ← IO.ofExcept <| data.getObjVal? "argument"
        requireJsonString "recovery argument field" "field" "generation" argument
        let omitted ← IO.ofExcept <| argument.getObjValAs? Nat "omittedChars"
        require "long recovery generation keeps omitted length" (omitted == 99872)
        require "local response must not echo the complete recovery generation" ((toJson (Beam.Broker.Response.errorResult failure.failure)).compress.length < 2048)

    let validText ← IO.FS.readFile registryPath
    let validJson ← IO.ofExcept <| Json.parse validText
    let eraseObjectField (json : Json) (field : String) : Json :=
      match json with
      | .obj fields => .obj (fields.erase field)
      | other => other
    let expectMalformedRegistry (label needle : String) (json : Json) : IO Unit := do
      IO.FS.writeFile registryPath json.compress
      match ← Beam.Daemon.readRegistry root with
      | .invalid (.malformed detail) =>
          require label (detail.contains needle)
      | state => throw <| IO.userError s!"{label}: descriptor was classified as {state.status}"
      require s!"{label}: malformed descriptor should be preserved"
        ((← IO.FS.readFile registryPath) == json.compress)

    expectMalformedRegistry "missing daemon binary should fail the typed boundary"
      "invalid registry schema" (eraseObjectField validJson "daemonBin")
    expectMalformedRegistry "missing installation ownership should fail the typed boundary"
      "invalid registry schema" (eraseObjectField validJson "installationRoot")
    expectMalformedRegistry "relative installation ownership should fail the typed boundary"
      "owning installation root must be absolute"
      (validJson.setObjVal! "installationRoot" (toJson "relative/installation"))
    let previous := eraseObjectField (validJson.setObjVal! "schemaVersion" (toJson (4 : Nat)))
      "installationRoot"
    IO.FS.writeFile registryPath previous.compress
    match ← Beam.Daemon.readRegistry root with
    | .invalid (.unsupportedSchema 4) => pure ()
    | state => throw <| IO.userError s!"descriptor without typed ownership was classified as {state.status}"
    require "superseded descriptor remains preserved" ((← IO.FS.readFile registryPath) == previous.compress)

    let workspaceJson ← IO.ofExcept <| validJson.getObjVal? "workspace"
    for field in #["rocqCmd", "unexpected"] do
      expectMalformedRegistry s!"workspace descriptor rejects undeclared field {field}"
        field <| validJson.setObjVal! "workspace" <|
          workspaceJson.setObjVal! field (toJson "coq-lsp")
    expectMalformedRegistry "session descriptor rejects undeclared fields"
      "unexpected" (validJson.setObjVal! "unexpected" (toJson true))
    expectMalformedRegistry "missing bundle id should fail the typed boundary"
      "invalid registry schema" <|
        validJson.setObjVal! "workspace" (eraseObjectField workspaceJson "bundleId")
    for field in #["leanCmd", "plugin", "toolchain"] do
      expectMalformedRegistry s!"workspace descriptor requires {field}"
        field <| validJson.setObjVal! "workspace" (eraseObjectField workspaceJson field)
      expectMalformedRegistry s!"workspace descriptor rejects null {field}"
        "invalid registry schema" <| validJson.setObjVal! "workspace" <|
          workspaceJson.setObjVal! field Json.null
    expectMalformedRegistry "empty bundle id should fail descriptor validation"
      "bundle id must not be empty" <|
        validJson.setObjVal! "workspace" <| workspaceJson.setObjVal! "bundleId" (toJson "")
    expectMalformedRegistry "empty daemon binary should fail descriptor validation"
      "daemon binary must not be empty" <| validJson.setObjVal! "daemonBin" (toJson "")
    expectMalformedRegistry "empty Lean command should fail descriptor validation"
      "Lean command must not be empty" <|
        validJson.setObjVal! "workspace" <| workspaceJson.setObjVal! "leanCmd" (toJson "")
    expectMalformedRegistry "empty Lean plugin should fail descriptor validation"
      "Lean plugin must not be empty" <|
        validJson.setObjVal! "workspace" <| workspaceJson.setObjVal! "plugin" (toJson "")
    expectMalformedRegistry "empty Lean toolchain should fail descriptor validation"
      "Lean toolchain must not be empty" <|
        validJson.setObjVal! "workspace" <| workspaceJson.setObjVal! "toolchain" (toJson "")

    let missingPortJson :=
      eraseObjectField validJson "port"
    IO.FS.writeFile registryPath missingPortJson.compress
    match ← Beam.Daemon.readRegistry root with
    | .invalid (.malformed detail) =>
        require "missing current endpoint should fail the typed boundary"
          (detail.contains "invalid registry schema")
    | state => throw <| IO.userError s!"endpoint-less registry was classified as {state.status}"

    IO.FS.writeFile registryPath <|
      (validJson.setObjVal! "port" (toJson 65536)).compress
    match ← Beam.Daemon.readRegistry root with
    | .invalid (.malformed detail) =>
        require "out-of-range current endpoint should fail the typed boundary"
          (detail.contains "invalid registry schema")
    | state => throw <| IO.userError s!"out-of-range endpoint was classified as {state.status}"

    expectMalformedRegistry "port zero should fail descriptor validation"
      "port must be in range 1-65535" <| validJson.setObjVal! "port" (toJson 0)

    IO.FS.writeFile registryPath <|
      (validJson.setObjVal! "workspace" (Json.mkObj [])).compress
    match ← Beam.Daemon.readRegistry root with
    | .invalid (.malformed detail) =>
        require "incomplete workspace descriptors should fail the typed boundary"
          (detail.contains "invalid registry schema")
    | state => throw <| IO.userError s!"empty workspace descriptor was classified as {state.status}"

    IO.FS.writeFile registryPath validText
    let debug ← Beam.Daemon.daemonDebugContextJson root
    let debugRegistry ← IO.ofExcept <| debug.getObjVal? "registry"
    requireJsonString "daemon debug context must redact its capability"
      "capability" "<redacted>" debugRegistry

    let symlinkTarget := root / "registry-symlink-target.json"
    let targetText := validText
    IO.FS.writeFile symlinkTarget targetText
    IO.FS.removeFile registryPath
    makeSymlink symlinkTarget registryPath
    match ← Beam.Daemon.readRegistry root with
    | .invalid (.unsafeLeaf detail) =>
        requireSubstring "symlinked registry detail" "symbolic links are not accepted" detail
    | state => throw <| IO.userError s!"symlinked registry was classified as {state.status}"
    requireSubstring "stop should reject a symlinked registry"
      "symbolic links are not accepted"
      (← expectCliErrorMessage "symlinked stop" <| Beam.Cli.shutdownRegisteredProjectDaemon (fun _ _ _ _ => pure ()) root)
    requireSubstring "recovery should reject a symlinked registry"
      "symbolic links are not accepted"
      (← expectCliErrorMessage "symlinked recover" <| Beam.Cli.recoverProjectDaemon (fun _ _ _ _ => pure ()) root "fixture-generation")
    require "registry operations must not mutate a symlink target"
      ((← IO.FS.readFile symlinkTarget) == targetText)
  finally
    try
      if ← root.pathExists then
        IO.FS.removeDirAll root
    catch _ =>
      pure ()

private def checkBrokerConnectionClosedIncident : IO Unit := withScratchDir fun scratch => do
  let root := scratch / "broker-connection-closed-incident"
  try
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
  finally
    try
      let control ← Beam.Daemon.controlDir root
      if ← control.pathExists then
        IO.FS.removeDirAll control
    catch _ =>
      pure ()
    try
      if ← root.pathExists then
        IO.FS.removeDirAll root
    catch _ =>
      pure ()

private def checkDaemonFailureIncidentRetention : IO Unit := withScratchDir fun scratch => do
  let root := scratch / "daemon-incident-retention"
  try
    IO.FS.createDirAll root
    discard <| ensureTestControlDir root
    let incidentDir ← Beam.Daemon.daemonFailureIncidentDir root
    Beam.ensurePrivateDir "test Beam daemon incident directory" incidentDir
    for i in [0:55] do
      IO.FS.writeFile (incidentDir / s!"000000000000000000{i}.json") "{}\n"
    let msg ← Beam.Cli.daemonFailureMessage root <|
      brokerTransportFailure "Beam daemon connection closed"
    requireSubstring "retention failure should include incident path" "Beam daemon incident:" msg
    let entries ← sortedIncidentEntries root
    require s!"daemon incident retention should keep 50 files, got {entries.size}" (entries.size == 50)
    let newIncidents := entries.filter (fun entry => entry.fileName.contains "brokerTransportFailure")
    require "daemon incident retention should keep newly written incident"
      (newIncidents.size == 1)
    let some newIncident := newIncidents[0]?
      | throw <| IO.userError "expected retained daemon failure incident entry"
    require "daemon incident filename should use sortable timestamp prefix"
      (newIncident.fileName.startsWith "incident-")
  finally
    try
      let control ← Beam.Daemon.controlDir root
      if ← control.pathExists then
        IO.FS.removeDirAll control
    catch _ =>
      pure ()
    try
      if ← root.pathExists then
        IO.FS.removeDirAll root
    catch _ =>
      pure ()

private def checkDoctorDaemonFailureIncidentLines : IO Unit := withScratchDir fun scratch => do
  let root := scratch / "doctor-daemon-incidents"
  try
    IO.FS.createDirAll root
    let absentLines ← Beam.Cli.daemonFailureIncidentDoctorLines root
    require "doctor should report no daemon incidents when directory is absent"
      (absentLines == ["daemon incidents: none"])

    discard <| ensureTestControlDir root
    discard <| Beam.Cli.daemonFailureMessage root <|
      brokerTransportFailure "Beam daemon connection closed"
    let lines ← Beam.Cli.daemonFailureIncidentDoctorLines root
    require s!"doctor should report one recent daemon incident, got {lines}"
      (lines.head? == some "daemon incidents: 1 recent")
    let some incidentLine := lines.tail?.bind (·.head?)
      | throw <| IO.userError s!"doctor should include daemon incident path line, got {lines}"
    requireSubstring "doctor daemon incident line should include prefix"
      "daemon incident: " incidentLine
    requireSubstring "doctor daemon incident line should include incident directory"
      "daemon-failures" incidentLine
  finally
    try
      let control ← Beam.Daemon.controlDir root
      if ← control.pathExists then
        IO.FS.removeDirAll control
    catch _ =>
      pure ()
    try
      if ← root.pathExists then
        IO.FS.removeDirAll root
    catch _ =>
      pure ()

/-- Project doctor keeps the session report when Lean setup cannot be inspected, never writes,
and reports the same diagnostics as text and JSON. -/
private def checkProjectDoctorReport : IO Unit := withScratchDir fun scratch => do
  let project := scratch / "project"
  IO.FS.createDirAll project
  let opts : Beam.Cli.CliOptions := { explicitRoot? := some project }
  let doctor (opts : Beam.Cli.CliOptions) (inspect : System.FilePath → Beam.Cli.CliM (List String))
      (json : Bool) : IO (String × Except Beam.Cli.CliFailure Unit) :=
    IO.FS.withIsolatedStreams (Beam.Cli.doctor "/beam-home" inspect opts json).run
  let failed (label : String) (result : Except Beam.Cli.CliFailure Unit) : IO Beam.Cli.CliFailure := do
    let .error failure := result | throw <| IO.userError s!"{label}: doctor succeeded"
    pure failure
  let defaultControl ← Beam.Daemon.controlDirFor project none
  let (out, result) ← doctor opts (fun _ => throw <| .setup "fixture target is unavailable locally") true
  let failure ← failed "unavailable target" result
  require "doctor keeps the inspection failure" (failure.failure.error.message == "fixture target is unavailable locally")
  require s!"an unavailable target keeps the session report: {failure.contextLines}"
    (failure.contextLines.contains "daemon status: absent" && failure.contextLines.contains "daemon incidents: none")
  require "a failed inspection prints nothing itself" (out == "")
  -- The selected session holds an unsupported descriptor and an incident; Lean markers are missing.
  let control := scratch / "selected-session"
  let registry ← Beam.Daemon.registryPathFor project (some control)
  let incident := control / "daemon-failures" / "20261016-fixture.json"
  BeamTest.Broker.TestUtil.writeFixtureFile control (registry.fileName.getD "") "{\"schemaVersion\":999}"
  BeamTest.Broker.TestUtil.writeFixtureFile control "daemon-failures/20261016-fixture.json" "{}\n"
  for dir in [control, control / "daemon-failures"] do
    IO.setAccessRights dir { user := { read := true, write := true, execution := true } }
  IO.setAccessRights registry { user := { read := true, write := true } }
  let before ← BeamTest.Broker.TestUtil.snapshot control
  let selected := { opts with explicitControlDir? := some control }
  let unresolved : System.FilePath → Beam.Cli.CliM (List String) := fun root =>
    throw <| .setup s!"could not resolve Lean project at {root}"
  let failure ← failed "missing markers" (← doctor selected unresolved true).2
  require "doctor keeps the inspection failure"
    (failure.failure.error.message == s!"could not resolve Lean project at {project}")
  let lines := failure.contextLines
  for line in [s!"registry: {registry}", "daemon status: recovery required", s!"daemon incident: {incident}"] do
    require s!"missing markers keep {line}: {lines}" (lines.contains line)
  require s!"missing markers keep the descriptor problem: {lines}"
    (lines.any (·.contains "unsupported session descriptor schemaVersion 999"))
  -- Text and JSON carry the same diagnostics, in either JSON format.
  let present : System.FilePath → Beam.Cli.CliM (List String) := fun _ => pure ["target membership: present"]
  let (text, result) ← doctor selected present false
  let .ok () := result | throw <| IO.userError "doctor failed with a present target"
  let textLines := (text.splitOn "\n").filter (!·.isEmpty)
  require s!"text diagnostics end with the inspection: {textLines}" (textLines.getLast? == some "target membership: present")
  for format in [Beam.Cli.JsonOutputFormat.compact, .pretty] do
    let (json, result) ← doctor { selected with jsonOutputFormat := format } present true
    let .ok () := result | throw <| IO.userError "doctor --json failed with a present target"
    let diagnostics := (Json.parse json >>= (·.getObjVal? "result") >>=
      (·.getObjValAs? (List String) "diagnostics")).toOption
    require s!"JSON diagnostics equal the text report: {json}" (diagnostics == some textLines)
    require "the JSON format follows the selection" (decide ((json.trimAscii.toString.splitOn "\n").length > 1) == (format == .pretty))
  require "doctor never writes the selected session" ((← BeamTest.Broker.TestUtil.snapshot control) == before)
  require "doctor never creates the default session" !(← defaultControl.pathExists)

private def checkDaemonFailureIncidentDoesNotRecreateRoot : IO Unit := withScratchDir fun scratch => do
  let root := scratch / "daemon-incident-deleted-root"
  try
    IO.FS.createDirAll root
    let control ← ensureTestControlDir root
    IO.FS.removeDirAll root
    let msg ← Beam.Cli.daemonFailureMessage root
      (brokerTransportFailure "Beam daemon connection closed") (some control)
    require "incident logging should preserve the original transport detail"
      (msg.contains "Beam daemon connection closed")
    require "incident logging must not recreate a deleted project root"
      (!(← root.pathExists))
  finally
    try
      if ← root.pathExists then
        IO.FS.removeDirAll root
    catch _ =>
      pure ()

private def checkPathCanonicalization : IO Unit := withScratchDir fun scratch => do
  let root := scratch / "canonical-root"
  let alias := scratch / "canonical-alias"
  let dotdotAlias := scratch / "dotdot-alias"
  let missingUnderRoot := root / "missing" / "session"
  let missingUnderAlias := alias / "missing" / "session"
  try
    IO.FS.createDirAll root
    makeSymlink root alias
    IO.FS.createDir (root / "existing")
    makeSymlink (root / "existing") dotdotAlias
    require "canonical path equality should treat symlinked workspace roots as the same path"
      (← Beam.sameFilePath root alias)
    require "missing paths should fall back to exact text equality"
      (!(← Beam.sameFilePath missingUnderRoot missingUnderAlias))
    let resolvedBeforeCreation ← Beam.resolvePathForCreation missingUnderAlias
    let expectedBeforeCreation := (← Beam.resolveExistingPath root) / "missing" / "session"
    require "creation-path resolution should canonicalize the longest existing ancestor"
      (resolvedBeforeCreation == expectedBeforeCreation)
    IO.FS.createDirAll missingUnderAlias
    let resolvedAfterCreation ← Beam.resolveExistingPath missingUnderAlias
    require "creation-path identity should remain stable after creating the missing suffix"
      (resolvedAfterCreation == resolvedBeforeCreation)
    let missingAfterSymlinkDotdot := dotdotAlias / ".." / "dotdot-missing" / "session"
    let resolvedAfterSymlinkDotdot ← Beam.resolvePathForCreation missingAfterSymlinkDotdot
    let expectedAfterSymlinkDotdot :=
      ((← Beam.resolveExistingPath root) / "dotdot-missing" / "session").normalize
    require "creation-path resolution should preserve filesystem semantics for symlink followed by dotdot"
      (resolvedAfterSymlinkDotdot == expectedAfterSymlinkDotdot)
    IO.FS.createDirAll missingAfterSymlinkDotdot
    require "symlink-dotdot path identity should remain stable after creation"
      ((← Beam.resolveExistingPath missingAfterSymlinkDotdot) == resolvedAfterSymlinkDotdot)
  finally
    try
      if ← dotdotAlias.pathExists then
        IO.FS.removeFile dotdotAlias
    catch _ =>
      pure ()
    try
      if ← alias.pathExists then
        IO.FS.removeFile alias
    catch _ =>
      pure ()
    try
      if ← root.pathExists then
        IO.FS.removeDirAll root
    catch _ =>
      pure ()

private def checkLockLifecycle : IO Unit := withScratchDir fun scratch => do
  let root := scratch / "cli-lock-test"
  let lockPath := root / "lock"
  try
    Beam.Cli.withLock lockPath do
      require "lock file should exist while lock is held" (← lockPath.pathExists)
      expectIoErrorContains "contended kernel lock timeout" "timed out after" <|
        Beam.Cli.withLockTimeout lockPath 100 do
          pure ()
    require "stable lock file should remain after release" (← lockPath.pathExists)

    Beam.Cli.withLockTimeout lockPath 100 do
      require "released kernel lock should be immediately reusable" true

    Beam.Cli.withLock lockPath do
      expectIoErrorContains "second contended kernel lock timeout" "timeout: 100 ms" <|
        Beam.Cli.withLockTimeout lockPath 100 do
          pure ()
  finally
    try
      if ← root.pathExists then
        IO.FS.removeDirAll root
    catch _ =>
      pure ()

private def checkSdkRuntimeAdmission : Except String Unit := do
  let layout : Beam.Installation.Bundled.Layout := { root := "/sdk" }
  let p : Beam.Installation.Bundled.Provenance := {
    schemaVersion := 3
    sourceCommit := "beam-source"
    buildId := "build-one"
    payloadHash := "payload-one"
    components := {
      frontends := {
        cli := "bin/lean-beam"
        mcp := "bin/lean-beam-mcp"
        compilerRevision := Lean.githash
      }
      license := "LICENSE"
      targets := #[{
        lean := "bin/lean", daemon := "bin/beam-daemon", plugin := "lib/beam-plugin"
        toolchain := "SDK compiler version", compilerRevision := Lean.githash
        leanVersion := "SDK compiler version", lakeVersion := "Lake version"
      }]
    }
    artifacts := #["bin/lean-beam", "bin/lean-beam-mcp", "bin/beam-daemon", "lib/beam-plugin", "LICENSE"].map
      fun path => { source := path, destination := path, hash := String.ofList (List.replicate 64 'a') }
  }
  let compiled : Beam.BuildInfo.Identity := {
    compilerRevision := Lean.githash, sourceRevision := p.sourceCommit, buildId := p.buildId
  }
  let validate := Beam.Installation.Bundled.validateProvenance (layout.home / "provenance.json") compiled Lean.githash
  discard <| (validate p).mapError (·.message)
  for invalid in [{ p with schemaVersion := 0 }, { p with payloadHash := "" },
      { p with buildId := "replacement-build" }] do
    pureRequire "invalid native construction record must fail" (!(validate invalid).isOk)
  for revision in ["stale-compiler", ""] do
    pureRequire "compiled compiler identity must be independently checked"
      (!(Beam.Installation.Bundled.validateProvenance (layout.home / "provenance.json")
        { compiled with compilerRevision := revision } Lean.githash p).isOk)

private def checkClientDoctorFailureIsolation : IO Unit := do
  let failed ← Beam.Cli.ClientDoctor.inspectSafely .codex false do
    throw <| IO.userError "DOCTOR_SECRET_SENTINEL"
  require "client inspection faults must not expose exception contents"
    (failed.findings.size == 1 && failed.findings[0]?.any (·.code == "inspection.failed") &&
      !Beam.Cli.hasSubstring ((toJson failed).compress) "DOCTOR_SECRET_SENTINEL")
  require "client inspection faults are incomplete, not absent"
    (failed.mcp == .unverified && failed.skill == .unverified && failed.discovered)
  let explicit ← Beam.Cli.ClientDoctor.inspectSafely .pi true do
    throw <| IO.userError "DOCTOR_SECRET_SENTINEL"
  require "inspection faults retain explicit scope and Pi's lack of MCP"
    (explicit.mcp == .notApplicable && explicit.skill == .outOfScope)

private def clientReport (severity : String) : Beam.Cli.ClientDoctor.Report := {
  workspace := "fixture"
  clients := #[{
    client := .codex
    findings := match severity with
      | "0" => #[]
      | "1" => #[{ code := "fixture.error", status := .error, message := "fixture" }]
      | _ => #[{ code := "fixture.incomplete", status := .unknown, message := "fixture" }]
  }]
}

private def checkClientReportOutput : IO Unit := do
  for severity in ["0", "1", "2"] do
    let report := clientReport severity
    for format in [Beam.Cli.JsonOutputFormat.compact, .pretty] do
      for stream in ["write", "flush"] do
        let attempts ← IO.mkRef 0
        let fail := do
          attempts.modify (· + 1)
          throw <| IO.userError "fixture report output failed"
        let stdout ← IO.getStdout
        let failing := if stream == "write" then { stdout with putStr := fun _ => fail }
          else { stdout with putStr := fun _ => pure (), flush := fail }
        let .error failure ← IO.withStdout failing <|
            (Beam.Cli.ClientDoctor.emitReport report { json := true } format).run
          | throw <| IO.userError "report output failure was ignored"
        require "report output attempted once" ((← attempts.get) == 1)
        require "report output suppresses fallback JSON" failure.responseStarted
        require "report output retains selected JSON format" (failure.jsonOutputFormat == format)
        require "report output retains diagnostic exit status"
          (failure.exitCode == max 1 report.exitCode)
        let some data := failure.failure.error.data?
          | throw <| IO.userError "report output lost its completed inspection"
        require "report output retains the typed report at the output boundary"
          ((data.getObjVal? "inspection").toOption == some (toJson report))

/-! Fast case entry points grouped by contract. The registry assigns each a suite by its
prerequisites, including loopback for daemon-control checks that use a TCP endpoint. -/

def caseArgsRootParsing : IO Unit := checkCliRootParsing
def caseArgsGlobalArgs : Except String Unit := checkGlobalArgs
def caseArgsArgumentErrors : Except String Unit := checkArgumentErrors
def caseArgsProjectRootSelection : IO Unit := checkProjectRootSelection
def caseArgsProfileArgumentParsing : Except String Unit := checkProfileArgumentParsing
def caseArgsLeanOperationRequests : Except String Unit := checkLeanOperationRequests
def caseArgsDiagnosticScope : Except String Unit := checkDiagnosticScopeArgs
def caseArgsPublicPositions : Except String Unit := checkPublicPositions
def caseArgsSyncWaitSpecs : Except String Unit := checkSyncWaitSpecs
def caseArgsRequestSealing : Except String Unit := checkProjectDaemonRequestSealing

def casePresentationSdkRuntimeAdmission : Except String Unit := checkSdkRuntimeAdmission
def casePresentationClientDoctorIsolation : IO Unit := checkClientDoctorFailureIsolation
def casePresentationClientReportOutput : IO Unit := checkClientReportOutput
def casePresentationClientResponse : Except String Unit := checkClientResponsePresentation
def casePresentationFinalResponseWrite : IO Unit := checkFinalResponseWriteEvidence
def casePresentationWorkspaceOutput : Except String Unit := checkWorkspaceOutputPresentation
def casePresentationRecoveryHints : Except String Unit := checkCliRecoveryHints
def casePresentationWaitReminders : Except String Unit := checkWaitReminders
def casePresentationStreamDiagnostics : Except String Unit := checkStreamDiagnosticLines
def casePresentationProbeFailureNotes : IO Unit := checkProbeFailureNotes

def caseDaemonControlConfigLowering : Except String Unit := checkLeanConfigLowering
def caseDaemonControlSessionDecisions : Except String Unit := checkSessionDecisions
def caseDaemonControlAbsentSessionCommands : IO Unit := checkAbsentSessionCommands
def caseDaemonControlDescriptorRemedies : IO Unit := checkDescriptorRemedies
def caseDaemonControlFailureContext : IO Unit := checkDaemonFailureContext
def caseDaemonControlUnreadableStartupLog : IO Unit := checkDaemonFailureUnreadableStartupLog
def caseDaemonControlTypedFailureClassification : IO Unit := checkTypedDaemonFailureClassification
def caseDaemonControlServeDoesNotProbe : IO Unit := checkServeDoesNotProbe
def caseDaemonControlUnconfirmedShutdown : IO Unit := checkUnconfirmedShutdown
def caseDaemonControlWrongRootEndpoint : IO Unit := checkWrongRootEndpoint
def caseDaemonControlTypedRegistryReads : IO Unit := checkTypedRegistryReads
def caseDaemonControlRecoveryGenerationRecheck : IO Unit := checkRecoveryGenerationRecheck
def caseDaemonControlIncidentRetention : IO Unit := checkDaemonFailureIncidentRetention
def caseDaemonControlDoctorIncidentLines : IO Unit := checkDoctorDaemonFailureIncidentLines
def caseDaemonControlProjectDoctorReport : IO Unit := checkProjectDoctorReport
def caseDaemonControlIncidentDoesNotRecreateRoot : IO Unit := checkDaemonFailureIncidentDoesNotRecreateRoot
def caseDaemonControlPathCanonicalization : IO Unit := checkPathCanonicalization
def caseDaemonControlLockLifecycle : IO Unit := checkLockLifecycle

def caseBrokerClientRequestDeliveryEvidence : IO Unit := checkRequestDeliveryEvidence
def caseBrokerClientSilentEndpointProbeTimeout : IO Unit := checkSilentEndpointProbeTimeout
def caseBrokerClientSilentShutdownTimeout : IO Unit := checkSilentShutdownTimeout
def caseBrokerClientPlainTaskCancellation : IO Unit := checkPlainBrokerTaskCancellation
def caseBrokerClientSendInterruption : IO Unit := checkBrokerSendInterruption
def caseBrokerClientWrongGreeting : IO Unit := checkWrongGreetingProtectsRequest
def caseBrokerClientConnectionClosedIncident : IO Unit := checkBrokerConnectionClosedIncident

def caseStderrCaptureSinkFailure : IO Unit := checkStderrCaptureSurvivesSinkFailure
def caseStderrCaptureDisableSynchronization : IO Unit := checkStderrSinkDisableIsSynchronized
def caseStderrCaptureInheritedPipe : IO Unit := checkStderrCaptureDoesNotJoinInheritedPipe

end BeamTest.Broker.CliDaemonTest
