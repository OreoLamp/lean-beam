/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import BeamTest.Case
import Beam.Broker.Errors
import Beam.Broker.Lean
import Beam.Broker.Protocol
import Beam.Broker.Server
import BeamTest.Broker.DocumentFixture
import BeamTest.Broker.FixtureChild
import BeamTest.Fixture
import BeamTest.Assert
import Lean
import Beam.Task

open Lean
open Lean.Lsp
open Beam.Broker
open BeamTest.Broker.FixtureChild
open BeamTest.Assert
open BeamTest.Fixture

/-! Broker shutdown, process-settlement, and teardown failure contracts. -/

namespace BeamTest.Broker.TeardownTest

private inductive LifecycleTeardown where
  | reset
  | drop

private def LifecycleTeardown.label : LifecycleTeardown → String
  | .reset => "reset"
  | .drop => "drop"

private partial def waitForTaskBefore
    (task : Task α)
    (blockedBy : Task β)
    (tries : Nat := 300) : IO (Option α) := do
  if ← IO.hasFinished blockedBy then
    pure none
  else if ← IO.hasFinished task then
    pure <| some (← IO.wait task)
  else if tries == 0 then
    pure none
  else
    IO.sleep 10
    waitForTaskBefore task blockedBy (tries - 1)

@[beam_case inprocess "broker.teardown.fixture-cleanup-rejects-wait-failure"]
private def checkFixtureCleanupRejectsWaitFailure : IO Unit := do
  let process ← BackendProcess.create 0
    (throw <| IO.userError "controlled fixture wait failure") (pure ())
  let outcome : Except IO.Error Unit ←
    try
      cleanupFixtureChild process
      pure (.ok ())
    catch err => pure (.error err)
  match outcome with
  | .error (.userError "controlled fixture wait failure") => pure ()
  | _ => throw <| IO.userError "fixture cleanup accepted an unverified process reap"

@[beam_case inprocess "broker.teardown.fixture-child-cleanup-on-failure"]
private def checkFixtureChildCleanupOnFailure : IO Unit := do
  let childRef ← IO.mkRef (none : Option BackendProcess)
  let exitConfirmed ← IO.mkRef false
  try
    let outcome : Except IO.Error Unit ←
      try
        withFixtureChild (exitConfirmed? := some exitConfirmed) #["hang"] fun _ process => do
          childRef.set (some process)
          -- Fail before constructing a Session or adopting the child into broker state.
          throw <| IO.userError "fixture setup failed"
        pure (.ok ())
      catch err => pure (.error err)
    match outcome with
    | .error (.userError "fixture setup failed") => pure ()
    | _ => throw <| IO.userError "fixture cleanup changed the setup failure"
    unless (← childRef.get).isSome do
      throw <| IO.userError "fixture setup did not spawn its child"
    require "failed fixture setup confirms its child's exit before returning" (← exitConfirmed.get)
  finally
    if let some child ← childRef.get then
      cleanupFixtureChild child

private inductive LateWriteFailure where
  | open
  | closed
  | cancelled
  deriving BEq

/-- A write admitted before closure must retain the channel's typed failure and cancellation. -/
private def checkLateWriteFailure (kind : LateWriteFailure) : IO Unit := withScratchDir fun scratch => do
  let base := scratch / "late-write-failure"
  let workspaceId := "late-write-failure"
  IO.FS.createDirAll base
  let runtime ← ServerRuntime.create { root := base } workspaceId
  let failure := BrokerFailure.toResponseFailure {
    code := .workerExited
    message := "controlled channel failure before write error"
    data? := some <| Json.mkObj [("source", toJson ("reader" : String))]
  }
  withFixtureCleanup (cleanup := runtime.close) do
    withShutdownObservedSession workspaceId base (base / "shutdown") .stall fun initial => do
      let writes ← IO.mkRef (0 : Nat)
      let admitted ← IO.mkRef false
      let cancelled ← IO.mkRef false
      let session := { initial with
        stdin := { initial.stdin with putStr := fun text => do
          if text.contains "\"method\":\"workspace/symbol\"" then
            writes.modify (· + 1)
            admitted.set (!(← PendingRequestStore.snapshot initial.pending).isEmpty)
            if kind == .cancelled then
              if let some active ← ActiveRequestRegistry.markCancelled runtime.activeRequests
                  (some workspaceId) "late-write" then
                cancelled.set (← active.cancelRef.get)
            if kind != .open then
              PendingRequestStore.close initial.pending failure
            throw <| IO.userError "controlled broken pipe"
          else initial.stdin.putStr text
        }
      }
      runtime.state.atomically do
        let state ← get
        let some workspace := state.workspaces.get? workspaceId
          | throw <| IO.userError "late-write fixture workspace is missing"
        let workspace := { workspace with lean := { nextEpoch := 2, session? := some session } }
        set { state with workspaces := state.workspaces.insert workspaceId workspace }
      let task ← Beam.dedicatedTask <| runtime.dispatchRequest {
        workspaceId? := some workspaceId
        clientRequestId? := some "late-write"
        payload := .workspaceSymbols { query := "late-write" }
      }
      try
        let some (.ok response) ← Beam.waitTaskWithTimeout task 3000
          | throw <| IO.userError "late write failure left its caller blocked"
        require "late write fixture fails an admitted request" ((← admitted.get) && (← writes.get) == 1)
        match kind with
        | .open =>
            require "open-channel write errors retain their existing internal error"
              (response.error?.any fun error =>
                error.code == "internalError" && error.message.contains "controlled broken pipe")
        | .closed =>
            require "late write failure preserves the typed reader failure and data"
              (response.error?.any fun error => toJson error == toJson failure.error)
        | .cancelled =>
            require "late write fixture marked the exact active cancellation identity" (← cancelled.get)
            require "cancelled late write keeps cancellation precedence"
              (response.error?.any (·.code == "requestCancelled"))
        require "late write failure removes its pending request"
          ((← PendingRequestStore.snapshot initial.pending).isEmpty)
        let retained ← PendingRequestStore.failure? initial.pending
        require "late write failure preserves channel admission state"
          (if kind == .open then retained.isNone
           else retained.any fun actual => toJson actual.error == toJson failure.error)
      finally
        PendingRequestStore.close initial.pending failure
        discard <| IO.wait task

private inductive ShutdownReply where
  | success
  | error
  | timeout
  | writeFailure
  deriving BEq

/-- A failed graceful attempt must reach mandatory cleanup without another synchronous write. -/
private def checkShutdownReplyCleanup (reply : ShutdownReply) : IO Unit := withScratchDir fun scratch => do
  let base := scratch / "shutdown-reply"
  let workspaceId := "shutdown-reply"
  IO.FS.createDirAll base
  let runtime ← ServerRuntime.create { root := base } workspaceId
  withFixtureCleanup (cleanup := runtime.close) do
    withShutdownObservedSession workspaceId base (base / "shutdown") .stall fun initial => do
      let releaseExit ← IO.Promise.new
      let shutdownWrites ← IO.mkRef (0 : Nat)
      let exitWrites ← IO.mkRef (0 : Nat)
      let ordinary : PendingRequest := {
        promise := ← IO.Promise.new
        progressRef := ← IO.mkRef none
        diagnosticsRef := ← IO.mkRef #[]
        diagnosticsSeenRef := ← IO.mkRef false
        seenDiagnosticKeysRef := ← IO.mkRef {}
      }
      discard <| PendingRequestStore.register initial.pending 0 ordinary
      let session := { initial with
        stdin := { initial.stdin with
          putStr := fun text => do
            if text.contains "\"method\":\"shutdown\"" then
              shutdownWrites.modify (· + 1)
              if reply == .writeFailure then
                throw <| IO.userError "controlled shutdown write failure"
              initial.stdin.putStr text
              if reply == .success || reply == .error then
                let id : Lean.JsonRpc.RequestID := initial.nextId
                let some pending ← PendingRequestStore.remove initial.pending id
                  | throw <| IO.userError "controlled shutdown request was not registered"
                if reply == .success then
                  PendingRequest.resolveResponse pending Json.null
                else
                  pending.promise.resolve (.error <|
                    responseFailureFor .internalError "controlled shutdown reply failure")
            else if text.contains "\"method\":\"exit\"" then
              -- Count before blocking: an assertion thrown here could be swallowed by cleanup.
              exitWrites.modify (· + 1)
              if reply != .success then
                discard <| IO.wait releaseExit.result?
              initial.stdin.putStr text
            else initial.stdin.putStr text
        }
      }
      runtime.state.atomically do
        let state ← get
        let some workspace := state.workspaces.get? workspaceId
          | throw <| IO.userError "shutdown-reply fixture workspace is missing"
        let workspace := { workspace with lean := { nextEpoch := 2, session? := some session } }
        set { state with workspaces := state.workspaces.insert workspaceId workspace }
      let closeTask ← Beam.dedicatedTask runtime.close
      try
        let some (some (.error failure)) ← Beam.waitTaskWithTimeout ordinary.promise.result? 4000
          | throw <| IO.userError "shutdown cleanup left ordinary pending work behind an exit write"
        require "shutdown cleanup settles ordinary pending work with a typed worker exit"
          (failure.error.code == "workerExited")
        awaitTask "shutdown-reply runtime close" closeTask
        require "shutdown cleanup attempts exactly one shutdown request" ((← shutdownWrites.get) == 1)
        require "only a successful shutdown reply permits an exit notification"
          ((← exitWrites.get) == if reply == .success then 1 else 0)
        require "shutdown cleanup settles every pending request"
          ((← PendingRequestStore.snapshot session.pending).isEmpty)
        let some (.exited _) ← session.proc.observe
          | throw <| IO.userError "shutdown cleanup did not confirm termination of its stalled child"
      finally
        -- A broken implementation may be held inside the forbidden notification write.
        releaseExit.resolve ()
        discard <| Beam.waitTaskWithTimeout closeTask 5000

private inductive CleanupOrder where
  | readerFirst
  | closeFirst

/-- Hold both callers inside their I/O boundaries, then release each completion order explicitly. -/
private def checkReaderFailureOverlapsClose (order : CleanupOrder) : IO Unit := withScratchDir fun scratch => do
  let base := scratch / "reader-close"
  let workspaceId := "reader-close"
  IO.FS.createDirAll base
  let runtime ← ServerRuntime.create { root := base } workspaceId
  let exitConfirmed ← IO.mkRef false
  withFixtureCleanup (cleanup := runtime.close) do
    withShutdownObservedSession workspaceId base (base / "shutdown") .stall (exitConfirmed? := some exitConfirmed) fun initial => do
      let readerStarted ← IO.Promise.new
      let failReader ← IO.Promise.new
      let shutdownStarted ← IO.Promise.new
      let releaseShutdown ← IO.Promise.new
      let writes ← IO.mkRef (0 : Nat)
      let session := { initial with
        stdin := { initial.stdin with
          putStr := fun text => do
            let count ← writes.get
            writes.set (count + 1)
            if count == 0 then
              shutdownStarted.resolve ()
              discard <| IO.wait releaseShutdown.result?
            initial.stdin.putStr text
        }
        stdout := { initial.stdout with
          getLine := do
            readerStarted.resolve ()
            discard <| IO.wait failReader.result?
            throw <| IO.userError "controlled reader failure"
        }
      }
      runtime.state.atomically do
        let state ← get
        let some workspace := state.workspaces.get? workspaceId
          | throw <| IO.userError "reader-close fixture workspace is missing"
        let workspace := { workspace with lean := { nextEpoch := 2, session? := some session } }
        set { state with workspaces := state.workspaces.insert workspaceId workspace }
      let readerTask ← Beam.dedicatedTask <| sessionReaderLoop session
      let closeTask ← Beam.dedicatedTask runtime.close
      try
        awaitSignal "reader-close reader" readerStarted
        awaitSignal "reader-close shutdown" shutdownStarted
        let entries ← PendingRequestStore.snapshotEntries session.pending
        require "overlapping close has exactly one pending shutdown" (entries.size == 1)
        let some (id, pending) := entries[0]?
          | throw <| IO.userError "overlapping close did not publish its shutdown request"
        match order with
        | .readerFirst =>
            failReader.resolve ()
            awaitTask "reader cleanup before close" readerTask
            require "close remains inside its controlled write until reader cleanup completes"
              (!(← IO.hasFinished closeTask))
            releaseShutdown.resolve ()
        | .closeFirst =>
            discard <| PendingRequestStore.remove session.pending id
            PendingRequest.resolveResponse pending Json.null
            releaseShutdown.resolve ()
            awaitTask "close cleanup before reader" closeTask
            require "reader remains inside its controlled read until close cleanup completes"
              (!(← IO.hasFinished readerTask))
            failReader.resolve ()
        awaitTask "overlapping reader cleanup" readerTask
        awaitTask "overlapping runtime close" closeTask
        match order, ← pending.awaitOutcome with
        | .readerFirst, .error failure =>
            require "reader failure resolves the overlapping shutdown with its worker-exit cause"
              (failure.error.code == "workerExited" &&
                failure.error.message.contains "controlled reader failure")
        | .closeFirst, .ok _ => pure ()
        | _, _ => throw <| IO.userError "overlapping cleanup changed the pending shutdown outcome"
        require "overlapping cleanup leaves no pending requests"
          ((← PendingRequestStore.snapshot session.pending).isEmpty)
        runtime.state.atomically do
          let some workspace := (← get).workspaces.get? workspaceId
            | throw <| IO.userError "overlapping close removed its workspace"
          require "overlapping cleanup detaches its session exactly once"
            (workspace.lean.session?.isNone && workspace.lean.nextEpoch == 3)
        require "overlapping cleanup kills and reaps its child before returning" (← exitConfirmed.get)
        let writesBefore ← writes.get
        runtime.close
        require "repeated close after reader cleanup sends no additional messages"
          ((← writes.get) == writesBefore)
      finally
        failReader.resolve ()
        releaseShutdown.resolve ()
        discard <| Beam.waitTaskWithTimeout readerTask 5000
        discard <| Beam.waitTaskWithTimeout closeTask 5000

/-- Model an exited worker whose descendant keeps the session pipes open during bounded cleanup. -/
private def exitedSessionWithInheritedStdio
    (workspaceId : WorkspaceId)
    (root pipesReady release done : System.FilePath) : IO Session := do
  -- The leader exits at once; its descendant holds the inherited pipes until released.
  let child ← BeamTest.Fixture.spawn (← BeamTest.Fixture.Program.peer) (stdio := brokerStdio) #[
    "spawn", "write", pipesReady.toString, "pipes-open", "await", release.toString, "30000",
    "remove", release.toString, "write", done.toString, "done"]
  let pending ← PendingRequestStore.create
  let stderrCapture ← startBackendStderrCapture child.stderr
  let proc ← BackendProcess.create (Beam.processChildPid child) child.tryWait child.kill
  let some (.exited _) ← proc.waitForExit 1000
    | throw <| IO.userError "inherited-stdio fixture leader did not exit"
  pure {
    workspaceId
    workspaceGeneration := 1
    root
    epoch := 1
    sessionToken := s!"exited-{workspaceId}"
    proc
    stdin := IO.FS.Stream.ofHandle child.stdin
    stdout := IO.FS.Stream.ofHandle child.stdout
    stderrCapture
    pending
    shutdownTimeoutMs := 25
  }

private def runLifecycleTeardown
    (kind : LifecycleTeardown)
    (runtime : ServerRuntime)
    (workspaceId : WorkspaceId)
    (replacement : BrokerConfig) : IO (Except ResponseFailure Bool) := do
  match kind with
  | .reset =>
      match ← runtime.initWorkspaceWithConfig workspaceId replacement (some .reset) with
      | .ok result => pure <| .ok result.invalidatedHandles
      | .error failure => pure <| .error failure
  | .drop =>
      match ← runtime.dropWorkspace workspaceId with
      | .ok result => pure <| .ok result.invalidatedHandles
      | .error failure => pure <| .error failure

private def checkLifecycleTeardownReleasesStateMutex
    (kind : LifecycleTeardown) : IO Unit := withScratchDir fun scratch => do
  let nonce ← IO.monoNanosNow
  let targetId := "teardown-target"
  let observerId := "teardown-observer"
  let targetRoot := scratch / s!"{kind.label}-target-{nonce}"
  let replacementRoot := scratch / s!"{kind.label}-replacement-{nonce}"
  let observerRoot := scratch / s!"{kind.label}-observer-{nonce}"
  let sentinel := scratch / s!"{kind.label}-shutdown-{nonce}"
  let targetConfig : BrokerConfig := { root := targetRoot }
  let replacementConfig : BrokerConfig := { root := replacementRoot }
  let observerConfig : BrokerConfig := { root := observerRoot }
  let runtime ← ServerRuntime.create targetConfig targetId
  try
    withShutdownObservedSession targetId targetRoot sentinel .stall fun session => do
      runtime.state.atomically do
        let state ← get
        let targetWorkspace : WorkspaceState := {
          generation := 1
          config := targetConfig
          lean := { nextEpoch := 2, session? := some session }
        }
        let observerWorkspace : WorkspaceState := { generation := 2, config := observerConfig }
        let workspaces := state.workspaces.insert targetId targetWorkspace
        let workspaces := workspaces.insert observerId observerWorkspace
        set { state with workspaces }
      let teardownTask ← Beam.dedicatedTask <|
        runLifecycleTeardown kind runtime targetId replacementConfig
      unless ← waitForPath sentinel do
        throw <| IO.userError s!"{kind.label}: backend did not enter shutdown"
      require s!"{kind.label}: teardown fixture should still be waiting for the backend"
        (!(← IO.hasFinished teardownTask))

      let queryTask ← Beam.dedicatedTask <|
        runtime.workspaceRoot? observerId
      let some queryOutcome ← waitForTaskBefore queryTask teardownTask
        | throw <| IO.userError s!"{kind.label}: unrelated workspace query blocked on teardown"
      let queryRoot ←
        match queryOutcome with
        | .ok queryRoot => pure queryRoot
        | .error err => throw err
      require s!"{kind.label}: unrelated workspace query should retain its root"
        (queryRoot == some observerRoot)
      require s!"{kind.label}: unrelated workspace query should finish before teardown"
        (!(← IO.hasFinished teardownTask))

      let teardownOutcome ← IO.wait teardownTask
      let teardownResult ←
        match teardownOutcome with
        | .ok result => pure result
        | .error err => throw err
      match teardownResult with
      | .error failure =>
          throw <| IO.userError s!"{kind.label}: lifecycle transition failed: {failure.error.message}"
      | .ok invalidatedHandles =>
          require s!"{kind.label}: lifecycle transition should invalidate handles" invalidatedHandles
  finally
    if ← sentinel.pathExists then
      IO.FS.removeFile sentinel

private def failedStderrCapture
    (path : System.FilePath)
    (mode : IO.FS.Mode) : IO (BackendStderrCapture × IO.Error) :=
  IO.FS.withFile path mode fun source => do
    let capture ← startBackendStderrCapture source
    match ← capture.awaitCompletion with
    | .sourceFailed err => pure (capture, err)
    | .drained | .pipeStillOpen => throw <| IO.userError "stderr source failure fixture did not fail"

private inductive UnconfirmedProcess where
  | signalFailure
  | exitNotObserved
  | waitFailure
  deriving BEq

private inductive CleanupConsumer where
  | runtimeClose
  | readerFailure
  | reset
  | drop
  deriving BEq

private def cleanupPending (cancelRef? : Option (IO.Ref Bool) := none) : IO PendingRequest := do
  pure {
    cancelRef?
    promise := ← IO.Promise.new
    progressRef := ← IO.mkRef none
    diagnosticsRef := ← IO.mkRef #[]
    diagnosticsSeenRef := ← IO.mkRef false
    seenDiagnosticKeysRef := ← IO.mkRef {}
  }

/-- The failure lines this module's cleanup fixtures inject on purpose: an unconfirmed exit, a
controlled signal or wait failure, and a write-only stderr source. -/
private def injectedCleanupFailure (line : String) : Bool :=
  ["backend process exit was not confirmed", "backend process termination signal failed: controlled",
    "backend process exit observation failed: controlled", "backend stderr source failed while draining:"].any
    (line.startsWith ·)

/-- Close a runtime holding a session whose cleanup this case left failing on purpose. The runtime
retains that failure, so the final close may repeat injected lines; any other line is new. -/
private def closeInjected (runtime : ServerRuntime) : IO Unit := do
  match ← runtime.close.toBaseIO with
  | .ok () => pure ()
  | .error error =>
      unless (error.toString.splitOn "\n").all injectedCleanupFailure do throw error

/-- An unconfirmed process result must not skip pending settlement or independent stderr cleanup.
Each cleanup consumer routes an unconfirmed backend exit through the `BackendProcess` owner and
shows its caller the same outcome: pending work settled with a typed worker failure, the retained
cause, and no automatic replacement. The owner classifies each cause
(`broker.backend-process.termination-outcomes`, `retained-wait-failure`), so the table runs each
consumer once and each cause at least once, not their cross product. -/
private def checkUnconfirmedCleanup
    (consumer : CleanupConsumer)
    (scenario : UnconfirmedProcess)
    (stderrFails : Bool := false) : IO Unit := withScratchDir fun scratch => do
  let base := scratch / "unconfirmed-cleanup"
  let workspaceId := "unconfirmed"
  IO.FS.createDirAll base
  let runtime ← ServerRuntime.create { root := base } workspaceId
  BeamTest.Fixture.withFixtureCleanup (cleanup := closeInjected runtime) do
    withShutdownObservedSession workspaceId base (base / "shutdown") .stall fun initial => do
      let polls ← IO.mkRef (0 : Nat)
      let signals ← IO.mkRef (0 : Nat)
      let writes ← IO.mkRef (0 : Nat)
      -- This owner uses controlled operations only. The fixture retains its independent real
      -- child owner, which always kills and reaps the child when this scope finishes.
      let process ← BackendProcess.create 0
        (do
          polls.modify (· + 1)
          if scenario == .waitFailure then throw <| IO.userError "controlled cleanup wait failure"
          pure none)
        (do
          signals.modify (· + 1)
          if scenario == .signalFailure then throw <| IO.userError "controlled cleanup signal failure")
      let capture ←
        if stderrFails then
          Prod.fst <$> failedStderrCapture (base / "write-only-stderr") .write
        else pure initial.stderrCapture
      let session := { initial with
        proc := process
        stderrCapture := capture
        stdin := { initial.stdin with putStr := fun _ => do
          writes.modify (· + 1)
          throw <| IO.userError "controlled cleanup shutdown write failure"
        }
        stdout := { initial.stdout with
          getLine := throw <| IO.userError "controlled cleanup reader failure"
        }
      }
      let ordinary ← cleanupPending
      let cancelled ← cleanupPending (some (← IO.mkRef true))
      discard <| PendingRequestStore.register session.pending 0 ordinary
      discard <| PendingRequestStore.register session.pending 99 cancelled
      runtime.state.atomically do
        let state ← get
        let some workspace := state.workspaces.get? workspaceId
          | throw <| IO.userError "unconfirmed cleanup workspace is missing"
        let workspace := { workspace with lean := { nextEpoch := 2, session? := some session } }
        set { state with workspaces := state.workspaces.insert workspaceId workspace }
      let act := match consumer with
        | .runtimeClose => runtime.close
        | .readerFailure => sessionReaderLoop session
        | .reset => discard <| runtime.initWorkspaceWithConfig workspaceId { root := base / "new" } (some .reset)
        | .drop => discard <| runtime.dropWorkspace workspaceId
      let outcome : Except IO.Error Unit ← try act *> pure (.ok ()) catch error => pure (.error error)
      let some (some (.error pendingFailure)) ← Beam.waitTaskWithTimeout ordinary.promise.result? 1000
        | throw <| IO.userError "incomplete cleanup skipped ordinary pending settlement"
      require "unconfirmed cleanup settles pending work with a typed worker failure"
        (pendingFailure.error.code == "workerExited")
      require "unconfirmed cleanup empties the pending store"
        ((← PendingRequestStore.snapshot session.pending).isEmpty)
      match ← cancelled.awaitOutcome with
      | .error failure =>
          require "cleanup preserves cancellation precedence"
            (failure.error.code == "requestCancelled")
      | .ok _ => throw <| IO.userError "cleanup changed cancellation into success"
      let message ← match consumer, outcome with
        | .readerFailure, .ok () => pure pendingFailure.error.message
        | .readerFailure, .error error => throw error
        | _, .error (.userError message) => pure message
        | _, _ => throw <| IO.userError "unconfirmed process cleanup returned success"
      require "all teardown paths report unconfirmed process exit"
        (message.contains "backend process exit was not confirmed")
      if consumer == .readerFailure then
        require "unconfirmed termination never advertises automatic backend replacement"
          (pendingFailure.error.data?.bind (fun data =>
            (data.getObjValAs? WorkerRecovery "recovery").toOption) == some .restartWorkspace)
        require "cleanup preserves the original reader failure"
          (message.contains "controlled cleanup reader failure")
      if scenario == .signalFailure then
        require "cleanup retains the signalling failure" (message.contains "controlled cleanup signal failure")
      if scenario == .waitFailure then
        require "cleanup retains the wait failure" (message.contains "controlled cleanup wait failure")
      if stderrFails then
        require "process failure does not hide an independent stderr failure"
          (message.contains "backend stderr source failed while draining:")
      let pollCount ← polls.get
      let signalCount ← signals.get
      require "a retained wait failure forbids further raw process operations"
        (if scenario == .waitFailure then pollCount == 1 && signalCount == 0
         else signalCount == 1)
      require "failed reader or wait never enters the graceful protocol"
        ((← writes.get) == if scenario == .waitFailure || consumer == .readerFailure then 0 else 1)
      match consumer with
      | .runtimeClose =>
          let repeated : Except IO.Error Unit ←
            try runtime.close *> pure (.ok ()) catch error => pure (.error error)
          match repeated with
          | .error (.userError actual) => require "repeated close retains incomplete cleanup" (actual == message)
          | _ => throw <| IO.userError "repeated close lost its cleanup failure"
      | .reset =>
          require "failed cleanup retains the committed replacement"
            ((← runtime.workspaceRoot? workspaceId) == some (base / "new"))
      | .drop =>
          require "failed cleanup retains the committed removal"
            ((← runtime.workspaceRoot? workspaceId).isNone)
      | .readerFailure => pure ()

/-- Failed readers reject both captured and runtime requests without fencing a healthy backend. -/
@[beam_case inprocess "broker.teardown.failed-reader-admission"]
private def checkFailedReaderAdmission : IO Unit := withScratchDir fun scratch => do
  let base := scratch / "failed-reader-admission"
  let failedId := "failed-reader"
  let healthyId := "healthy-reader"
  IO.FS.createDirAll base
  let runtime ← ServerRuntime.create { root := base } failedId
  BeamTest.Fixture.withFixtureCleanup (cleanup := runtime.close) do
    let text := "def openedBeforeReaderFailure := 1\n"
    let path := base / "Open.lean"
    IO.FS.writeFile path text
    let uri := sessionUri (← IO.FS.realPath path)
    let doc ← IO.ofExcept <| BeamTest.Broker.DocumentFixture.accepted (DocumentState.FileSnapshot.ofText text default)
    withShutdownObservedSession failedId base (base / "failed-shutdown") .stall fun initial => do
      withShutdownObservedSession healthyId (base / "healthy") (base / "healthy-shutdown") .stall fun healthy => do
        let exitCode ← IO.mkRef (none : Option UInt32)
        let failedWrites ← IO.mkRef (0 : Nat)
        let healthyRequests ← IO.mkRef (0 : Nat)
        let cancelOnObserve ← IO.mkRef (none : Option String)
        let observationCancelled ← IO.mkRef false
        let closeAfterReply ← IO.mkRef false
        let replyCancelled ← IO.mkRef false
        -- Controlled operations leave the real child with the fixture's independent owner.
        let process ← BackendProcess.create 0
          (do
            if let some clientRequestId ← cancelOnObserve.get then
              if let some active ← ActiveRequestRegistry.markCancelled runtime.activeRequests
                  (some failedId) clientRequestId then
                observationCancelled.set (← active.cancelRef.get)
            exitCode.get)
          (throw <| IO.userError "controlled reader termination failure")
        let failed := { initial with
          proc := process
          docs := initial.docs.insert uri doc
          stdin := { initial.stdin with putStr := fun _ => failedWrites.modify (· + 1) }
          stdout := { initial.stdout with
            getLine := throw <| IO.userError "controlled admission reader failure"
          }
        }
        let healthy := { healthy with
          stdin := { healthy.stdin with putStr := fun text => do
            unless text.contains "\"method\":\"workspace/symbol\"" do
              throw <| IO.userError "unexpected healthy-backend fixture write"
            healthyRequests.modify (· + 1)
            let request ← parseLspFrame "healthy-backend fixture" text
            let id ← IO.ofExcept <| request.getObjValAs? Lean.JsonRpc.RequestID "id"
            let some pending ← PendingRequestStore.remove healthy.pending id
              | throw <| IO.userError "healthy-backend request was not registered"
            PendingRequest.resolveResponse pending (Json.arr #[])
            if ← closeAfterReply.get then
              if let some active ← ActiveRequestRegistry.markCancelled runtime.activeRequests
                  (some healthyId) "cancel-after-reply" then
                replyCancelled.set (← active.cancelRef.get)
              PendingRequestStore.close healthy.pending
                (responseFailureFor .workerExited "controlled channel failure after reply")
          }
        }
        match ← runtime.initWorkspaceWithConfig healthyId { root := base / "healthy" } with
        | .ok _ => pure ()
        | .error failure => throw <| IO.userError failure.error.message
        runtime.state.atomically do
          for session in #[failed, healthy] do
            let state ← get
            let some workspace := state.workspaces.get? session.workspaceId
              | throw <| IO.userError "reader-admission fixture workspace is missing"
            let session := { session with workspaceGeneration := workspace.generation }
            let workspace := { workspace with lean := { nextEpoch := 2, session? := some session } }
            set { state with workspaces := state.workspaces.insert session.workspaceId workspace }
        let ordinary ← cleanupPending
        require "reader-admission fixture registers ordinary pending work"
          (← PendingRequestStore.register failed.pending 0 ordinary)
        sessionReaderLoop failed
        let some (some (.error failure)) ← Beam.waitTaskWithTimeout ordinary.promise.result? 1000
          | throw <| IO.userError "reader failure did not settle admitted work"
        require "reader failure retains its typed cause and incomplete cleanup"
          (failure.error.code == "workerExited" &&
            failure.error.message.contains "controlled admission reader failure" &&
            failure.error.message.contains "backend process exit was not confirmed")
        require "unconfirmed reader termination explains workspace recovery"
          (failure.error.message.contains "drop this workspace" &&
            failure.error.message.contains "lean-beam --root <workspace-root> stop" &&
            failure.error.message.contains "lean-beam --root <workspace-root> serve")
        require "failed-reader fixture still has unconfirmed process exit" ((← process.observe).isNone)
        let lateTask ← Beam.dedicatedTask <|
          sendRequestJsonTrackedDetailed failed "textDocument/hover" Json.null
        try
          let some (.ok (.error actual)) ← Beam.waitTaskWithTimeout lateTask 1000
            | throw <| IO.userError "failed reader admitted a request without a response consumer"
          require "captured session retains the typed reader failure"
            (toJson actual.error == toJson failure.error)
        finally
          PendingRequestStore.close failed.pending failure
          discard <| IO.wait lateTask
        -- A document close sends only a notification, so request registration cannot reject it.
        let rejectedClose ← runtime.dispatchRequest {
          workspaceId? := some failedId
          payload := .close { path := "Open.lean" }
        }
        require "failed reader rejects notification-only close with the retained failure"
          (rejectedClose.error?.any fun actual => toJson actual == toJson failure.error)
        require "rejected notification-only close does not write" ((← failedWrites.get) == 0)
        runtime.state.atomically do
          let some session := (← get).workspaces.get? failedId |>.bind (·.lean.session?)
            | throw <| IO.userError "rejected notification-only close detached the failed session"
          require "rejected notification-only close preserves the opened document"
            (session.docs.contains uri)
        let rejected ← runtime.dispatchRequest {
          workspaceId? := some failedId
          payload := .workspaceSymbols { query := "failed" }
        }
        require "runtime rejects reuse with the original typed reader failure"
          (rejected.error?.any fun actual => toJson actual == toJson failure.error)
        -- Cancellation can be marked while observation holds the broker state mutex, before
        -- cancellation forwarding can acquire that mutex. Both request kinds use the same policy.
        for (clientRequestId, payload) in #[
            ("cancel-query", RequestPayload.workspaceSymbols { query := "cancelled" }),
            ("cancel-close", RequestPayload.close { path := "Open.lean" })
          ] do
          observationCancelled.set false
          cancelOnObserve.set (some clientRequestId)
          let cancelled ← runtime.dispatchRequest {
            workspaceId? := some failedId
            clientRequestId? := some clientRequestId
            payload
          }
          cancelOnObserve.set none
          require "process observation marked the exact active cancellation identity"
            (← observationCancelled.get)
          require "marked cancellation wins retained-channel rejection"
            (cancelled.error?.any (·.code == "requestCancelled"))
        let unmarked ← runtime.dispatchRequest {
          workspaceId? := some failedId
          payload := .workspaceSymbols { query := "unmarked" }
        }
        require "cancelled callers do not change the shared reader failure"
          (unmarked.error?.any fun actual => toJson actual == toJson failure.error)
        runtime.state.atomically do
          let some session := (← get).workspaces.get? failedId |>.bind (·.lean.session?)
            | throw <| IO.userError "cancelled close detached the failed session"
          require "cancelled notification-only close preserves the opened document"
            (session.docs.contains uri)
        let answered ← runtime.dispatchRequest {
          workspaceId? := some healthyId
          payload := .workspaceSymbols { query := "healthy" }
        }
        let healthyRequestCount ← healthyRequests.get
        require "reader failure leaves an unrelated active backend usable"
          (answered.ok && healthyRequestCount == 1)
        -- A backend reply can succeed before a later channel failure rejects broker finalization.
        closeAfterReply.set true
        let cancelledAfterReply ← runtime.dispatchRequest {
          workspaceId? := some healthyId
          clientRequestId? := some "cancel-after-reply"
          payload := .workspaceSymbols { query := "answered-before-failure" }
        }
        require "reply fixture marked the active cancellation identity" (← replyCancelled.get)
        require "later session validation uses the same channel-failure cancellation policy"
          (cancelledAfterReply.error?.any (·.code == "requestCancelled"))
        require "later validation follows a completed backend exchange" ((← healthyRequests.get) == 2)
        let retained ← PendingRequestStore.failure? healthy.pending
        require "later cancellation preserves the shared channel failure"
          (retained.any fun actual => actual.error.code == "workerExited" &&
            actual.error.message == "controlled channel failure after reply")
        exitCode.set (some 0)
        let recovered ← runtime.dispatchRequest {
          workspaceId? := some failedId
          payload := .close { path := "Open.lean" }
        }
        require "confirmed exit permits detachment of a failed reader" recovered.ok
        runtime.state.atomically do
          let some workspace := (← get).workspaces.get? failedId
            | throw <| IO.userError "recovered reader-admission workspace is missing"
          require "confirmed exit clears the failed session and advances its epoch"
            (workspace.lean.session?.isNone && workspace.lean.nextEpoch == 3)
        require "terminally rejected requests and retained exit never write to the failed channel"
          ((← failedWrites.get) == 0)

private def checkLifecycleCleanupFailureCommits
    (kind : LifecycleTeardown)
    (behavior : ShutdownBehavior := .exit) : IO Unit := withScratchDir fun scratch => do
  let base := scratch / s!"{kind.label}-cleanup-failure"
  let workspaceId := "cleanup-failure"
  let oldRoot := base / "old"
  let replacement : BrokerConfig := { root := base / "replacement" }
  IO.FS.createDirAll base
  let runtime ← ServerRuntime.create { root := oldRoot } workspaceId
  let exitConfirmed ← IO.mkRef false
  withFixtureCleanup (cleanup := runtime.close) do
    let (capture, sourceFailure) ← failedStderrCapture (base / "write-only-source") .write
    withShutdownObservedSession workspaceId oldRoot (base / "shutdown") behavior (exitConfirmed? := some exitConfirmed) fun session => do
      runtime.state.atomically do
        let state ← get
        let some workspace := state.workspaces.get? workspaceId
          | throw <| IO.userError "cleanup failure fixture workspace is missing"
        let session := { session with stderrCapture := capture }
        let workspace := { workspace with lean := { nextEpoch := 2, session? := some session } }
        set { state with workspaces := state.workspaces.insert workspaceId workspace }
      let outcome ←
        try
          pure (.ok (← runLifecycleTeardown kind runtime workspaceId replacement) :
            Except IO.Error (Except ResponseFailure Bool))
        catch err => pure (.error err)
      match outcome with
      | .error (.userError message) =>
          require s!"{kind.label}: cleanup preserves its typed I/O failure"
            (message == s!"backend stderr source failed while draining: {sourceFailure}")
      | _ => throw <| IO.userError s!"{kind.label}: expected the cleanup I/O failure"
      match behavior with
      | .exit => pure ()
      | .stall =>
          require "forced cleanup kills and reaps a backend that ignores SIGTERM" (← exitConfirmed.get)
      runtime.state.atomically do
        let workspace? := (← get).workspaces.get? workspaceId
        match kind, workspace? with
        | .reset, some workspace =>
            require "failed reset cleanup retains the replacement root"
              (workspace.config.root == replacement.root)
            require "failed reset cleanup retains the fresh generation" (workspace.generation != 1)
            require "failed reset cleanup never restores the detached session"
              (workspace.lean.session?.isNone && workspace.lean.nextEpoch == 1)
        | .drop, none => pure ()
        | _, _ => throw <| IO.userError s!"{kind.label}: cleanup failure rolled back workspace state"

private def checkRuntimeCloseDetachesAllSessions (failShutdown : Bool) : IO Unit := withScratchDir fun scratch => do
  let base := scratch / "close-sessions"
  let shutdownLog := base / "shutdown-order"
  IO.FS.createDirAll base
  let runtime ← ServerRuntime.create { root := base / "first" } "first"
  BeamTest.Fixture.withFixtureCleanup (cleanup := closeInjected runtime) do
    for workspaceId in ["idle", "last"] do
      match ← runtime.initWorkspaceWithConfig workspaceId { root := base / workspaceId } with
      | .ok _ => pure ()
      | .error failure => throw <| IO.userError failure.error.message
    withShutdownObservedSession "first" (base / "first") shutdownLog .exit fun firstSession =>
      withShutdownObservedSession "last" (base / "last") shutdownLog .exit fun lastSession => do
        let mut firstFailure? : Option IO.Error := none
        for (workspaceId, initialSession) in [("first", firstSession), ("last", lastSession)] do
          let mut session := initialSession
          if failShutdown then
            -- A write-only file and a directory fail differently on read, without platform-specific
            -- errno assertions. Both captures finish before close so this test has no timing race.
            let (capture, sourceFailure) ←
              if workspaceId == "first" then
                failedStderrCapture (base / "write-only-source") .write
              else
                failedStderrCapture base .read
            let failureMessage := s!"backend stderr source failed while draining: {sourceFailure}"
            if let some (.userError firstMessage) := firstFailure? then
              require "shutdown failures must distinguish first from last"
                (failureMessage != firstMessage)
            firstFailure? := firstFailure? <|> some (IO.userError failureMessage)
            session := { session with stderrCapture := capture }
          runtime.state.atomically do
            let state ← get
            let some workspace := state.workspaces.get? workspaceId
              | throw <| IO.userError "close fixture workspace is missing"
            let session := { session with workspaceGeneration := workspace.generation }
            let workspace := { workspace with lean := { nextEpoch := 2, session? := some session } }
            set { state with workspaces := state.workspaces.insert workspaceId workspace }
        -- Both close calls must preserve the first typed failure instead of skipping a later session,
        -- replacing it with the last failure, or turning the repeated close into a success.
        for _ in [:2] do
          let outcome ←
            try
              runtime.close
              pure (.ok () : Except IO.Error Unit)
            catch err => pure (.error err)
          match firstFailure?, outcome with
          | none, .ok () => pure ()
          | some (.userError expected), .error (.userError actual) =>
              require "runtime close retains the first typed shutdown failure" (actual == expected)
          | _, _ => throw <| IO.userError "runtime close changed its typed shutdown outcome"
          require "runtime close shuts down sessions once in workspace order, including after a failure"
            ((← IO.FS.readFile shutdownLog) == "first\nlast\n")
        -- Repeated close must neither detach again nor advance an idle workspace's epoch.
        runtime.state.atomically do
          let state ← get
          for (workspaceId, expectedEpoch) in [("first", 3), ("idle", 1), ("last", 3)] do
            let some workspace := state.workspaces.get? workspaceId
              | throw <| IO.userError "runtime close erased a workspace"
            require s!"runtime close detaches {workspaceId}'s session" workspace.lean.session?.isNone
            require s!"runtime close advances {workspaceId}'s epoch exactly once"
              (workspace.lean.nextEpoch == expectedEpoch)

@[beam_case inprocess "broker.teardown.dead-session-cleanup-releases-state-mutex"]
private def checkDeadSessionCleanupReleasesStateMutex : IO Unit := withScratchDir fun scratch => do
  let nonce ← IO.monoNanosNow
  let targetId := "dead-session-target"
  let observerId := "dead-session-observer"
  let targetRoot := scratch / s!"dead-session-target-{nonce}"
  let replacementRoot := scratch / s!"dead-session-replacement-{nonce}"
  let observerRoot := scratch / s!"dead-session-observer-{nonce}"
  let pipesReady := scratch / s!"dead-session-pipes-{nonce}"
  let release := scratch / s!"dead-session-release-{nonce}"
  let done := scratch / s!"dead-session-done-{nonce}"
  let targetConfig : BrokerConfig := { root := targetRoot }
  let replacementConfig : BrokerConfig := { root := replacementRoot }
  let observerConfig : BrokerConfig := { root := observerRoot }
  let runtime ← ServerRuntime.create targetConfig targetId
  let session ← exitedSessionWithInheritedStdio targetId targetRoot pipesReady release done
  unless ← waitForPath pipesReady do
    throw <| IO.userError "dead-session fixture did not retain its inherited pipes"
  let cleanupPending : PendingRequest := {
    promise := ← IO.Promise.new
    progressRef := ← IO.mkRef none
    diagnosticsRef := ← IO.mkRef #[]
    diagnosticsSeenRef := ← IO.mkRef false
    seenDiagnosticKeysRef := ← IO.mkRef {}
  }
  discard <| PendingRequestStore.register session.pending 0 cleanupPending
  runtime.state.atomically do
    let state ← get
    let targetWorkspace : WorkspaceState := {
      generation := 1
      config := targetConfig
      lean := { nextEpoch := 2, session? := some session }
    }
    let observerWorkspace : WorkspaceState := { generation := 2, config := observerConfig }
    let workspaces := state.workspaces.insert targetId targetWorkspace
    let workspaces := workspaces.insert observerId observerWorkspace
    set { state with workspaces }
  let closeTask ← Beam.dedicatedTask <| runtime.dispatchRequest {
    payload := .close { path := "Dead.lean" }
    workspaceId? := some targetId
  }
  let cleanup := do
    if !(← release.pathExists) then
      IO.FS.writeFile release "release"
    discard <| waitForPath done
    runtime.close
    for path in [pipesReady, done] do
      if ← path.pathExists then
        IO.FS.removeFile path
  BeamTest.Fixture.withFixtureCleanup (cleanup := cleanup) do
    -- Pending settlement precedes stderr draining; no shutdown write is needed for an exited child.
    let some (some (.error failure)) ←
        Beam.waitTaskWithTimeout cleanupPending.promise.result? 5000
      | throw <| IO.userError "dead-session cleanup did not settle its pending request"
    require "dead-session cleanup settles pending work before waiting on inherited pipes"
      (failure.error.code == "workerExited")
    require "dead-session cleanup fixture should retain the inherited pipes"
      (!(← IO.hasFinished closeTask))

    match ← runtime.initWorkspaceWithConfig targetId replacementConfig (some .reset) with
    | .error failure =>
        throw <| IO.userError s!"dead-session workspace reset failed: {failure.error.message}"
    | .ok result =>
        require "dead-session workspace reset should invalidate the old generation"
          result.invalidatedHandles
    require "dead-session workspace reset should finish before cleanup"
      (!(← IO.hasFinished closeTask))
    require "dead-session workspace reset should retain its replacement root"
      ((← runtime.workspaceRoot? targetId) == some replacementRoot)

    let queryTask ← Beam.dedicatedTask <|
      runtime.workspaceRoot? observerId
    let some queryOutcome ← waitForTaskBefore queryTask closeTask
      | throw <| IO.userError "unrelated workspace query blocked on dead-session cleanup"
    let queryRoot ←
      match queryOutcome with
      | .ok queryRoot => pure queryRoot
      | .error err => throw err
    require "unrelated workspace query should retain its root"
      (queryRoot == some observerRoot)
    require "unrelated workspace query should finish before dead-session cleanup"
      (!(← IO.hasFinished closeTask))

    let response ← IO.ofExcept <| ← IO.wait closeTask
    require "an old-generation close should be rejected after reset"
      (response.error?.any fun err =>
        err.code == "contentModified" && err.message.contains "changed while")
    let replacement ← runtime.state.atomically do
      let state ← get
      let some workspace := state.workspaces.get? targetId
        | throw <| IO.userError "replacement workspace disappeared after old-generation close"
      pure workspace
    require "an old-generation close should not alter the replacement root"
      (replacement.config.root == replacementRoot)
    require "an old-generation close should not restore its detached session"
      replacement.lean.session?.isNone
    require "an old-generation close should not update replacement metrics"
      (replacement.metrics.requestCount == 0)

/-- Observe the child's exit without consuming its wait status; the owner must remain the first
observer. -/
private partial def waitForUnreapedExit
    {cfg : IO.Process.StdioConfig}
    (child : IO.Process.Child cfg)
    (tries : Nat := 200) : IO Unit := do
  if ← BeamTest.Fixture.exitedUnreaped (Beam.processChildPid child) then
    pure ()
  else if tries == 0 then
    throw <| IO.userError "owned fixture process did not exit before cleanup"
  else
    IO.sleep 10
    waitForUnreapedExit child (tries - 1)

private inductive ExitedSessionCleanup where
  | request
  | runtimeClose

private def checkExitedSessionCleanupFailure
    (alreadyObserved : Bool)
    (cleanup : ExitedSessionCleanup := .request) : IO Unit := withScratchDir fun scratch => do
  let base := scratch / "exited-cleanup"
  let workspaceId := "exited-cleanup"
  IO.FS.createDirAll base
  let runtime ← ServerRuntime.create { root := base } workspaceId
  let exitConfirmed ← IO.mkRef false
  BeamTest.Fixture.withFixtureCleanup (cleanup := closeInjected runtime) do
    let (capture, sourceFailure) ← failedStderrCapture (base / "write-only-source") .write
    withFixtureChild (exitConfirmed? := some exitConfirmed) #["exit", "23"] fun child proc => do
      waitForUnreapedExit child
      unless alreadyObserved do
        require "exited fixture stays unobserved until cleanup observes it" !(← exitConfirmed.get)
      if alreadyObserved then
        let some (.exited 23) ← proc.observe
          | throw <| IO.userError "fixture did not retain its distinct exit status"
      let writes ← IO.mkRef (0 : Nat)
      let stdin : IO.FS.Stream := { IO.FS.Stream.ofHandle child.stdin with
        putStr := fun _ => do
          writes.modify (· + 1)
          throw <| IO.userError "cannot write to an exited fixture"
      }
      let session : Session := {
        workspaceId
        workspaceGeneration := 1
        root := base
        epoch := 1
        sessionToken := "exited-cleanup"
        proc
        stdin
        stdout := IO.FS.Stream.ofHandle child.stdout
        stderrCapture := capture
        pending := ← PendingRequestStore.create
        shutdownTimeoutMs := 25
      }
      let pending : PendingRequest := {
        promise := ← IO.Promise.new
        progressRef := ← IO.mkRef none
        diagnosticsRef := ← IO.mkRef #[]
        diagnosticsSeenRef := ← IO.mkRef false
        seenDiagnosticKeysRef := ← IO.mkRef {}
      }
      discard <| PendingRequestStore.register session.pending 0 pending
      runtime.state.atomically do
        let state ← get
        let some workspace := state.workspaces.get? workspaceId
          | throw <| IO.userError "exited cleanup fixture workspace is missing"
        let workspace := { workspace with lean := { nextEpoch := 2, session? := some session } }
        set { state with workspaces := state.workspaces.insert workspaceId workspace }
      let expected := s!"backend stderr source failed while draining: {sourceFailure}"
      match cleanup with
      | .request =>
          let response ← runtime.dispatchRequest {
            workspaceId? := some workspaceId
            payload := .close { path := "Dead.lean" }
          }
          require "exited-session cleanup retains stderr source failures, including after an earlier reap"
            (response.error?.any fun error => error.code == "internalError" &&
              error.message.contains expected)
      | .runtimeClose =>
          let outcome : Except IO.Error Unit ←
            try
              runtime.close
              pure (.ok ())
            catch err => pure (.error err)
          match outcome with
          | .error (.userError actual) =>
              require "runtime close preserves an exited worker's stderr source failure" (actual == expected)
          | _ => throw <| IO.userError "exited-worker runtime close lost its stderr source failure"
      require "exited-session cleanup never writes shutdown or exit messages" ((← writes.get) == 0)
      require "exited-session cleanup leaves no pending requests without a reader"
        ((← PendingRequestStore.snapshot session.pending).isEmpty)
      let some (some (.error failure)) ← Beam.waitTaskWithTimeout pending.promise.result? 5000
        | throw <| IO.userError "exited-session cleanup did not resolve its pending request"
      require "exited-session cleanup reports a typed worker exit to its pending request"
        (failure.error.code == "workerExited")
      require "exited-session cleanup retains the original exit status after an earlier observation"
        (failure.error.message == "backend process exited with code 23")
      runtime.state.atomically do
        let some workspace := (← get).workspaces.get? workspaceId
          | throw <| IO.userError "exited cleanup removed its workspace"
        require "exited-session cleanup detaches exactly once"
          (workspace.lean.session?.isNone && workspace.lean.nextEpoch == 3)

private partial def waitForCancellation
    (cancelRef : IO.Ref Bool)
    (tries : Nat := 100) : IO Unit := do
  if ← cancelRef.get then
    pure ()
  else if tries == 0 then
    throw <| IO.userError "timed out waiting for runtime close cancellation"
  else
    IO.sleep 10
    waitForCancellation cancelRef (tries - 1)

/-- Closing admission cancels every active request, refuses new ones, and drains only once the last
admitted request is released. -/
@[beam_case inprocess "broker.teardown.admission-close-drains-active-requests"]
private def checkAdmissionCloseDrain : IO Unit := do
  let registry ← ActiveRequestRegistry.create
  let register := fun (label : String) (clientRequestId? : Option String) => do
    match ← ActiveRequestRegistry.register registry none clientRequestId? with
    | .ok active => pure active
    | .error failure => throw <| IO.userError s!"{label}: {failure.message}"
  let named ← register "named request before close" (some "closing-request")
  let anonymous ← register "anonymous request before close" none
  ActiveRequestRegistry.closeAdmission registry
  for active in #[named, anonymous] do
    match ← ensureRequestNotCancelled (some active.cancelRef) with
    | .ok _ => throw <| IO.userError "admission close did not cancel an active request"
    | .error failure =>
        require s!"admission close cancels with requestCancelled, got {failure.error.code}"
          (failure.error.code == "requestCancelled")
  match ← ActiveRequestRegistry.register registry none (some "after-close") with
  | .ok _ => throw <| IO.userError "closed admission accepted a new request"
  | .error failure => require "closed admission rejection is typed" (failure.code == .requestCancelled)
  let drainTask ← Beam.dedicatedTask <| ActiveRequestRegistry.awaitDrained registry
  ActiveRequestRegistry.unregister registry (some named)
  IO.sleep 10
  require "drain waits for every admitted request" (!(← IO.hasFinished drainTask))
  ActiveRequestRegistry.unregister registry (some anonymous)
  match ← IO.wait drainTask with
  | .ok () => pure ()
  | .error err => throw err
  ActiveRequestRegistry.closeAdmission registry
  require "repeated admission close preserves the drained state"
    ((← ActiveRequestRegistry.count registry) == 0)

@[beam_case inprocess "broker.teardown.session-close-admission"]
private def checkSessionCloseAdmission : IO Unit := withScratchProject "session-close-admission" fun root => do
  let runtime ← Beam.Broker.ServerRuntime.create
    ({ root } : Beam.Broker.BrokerConfig) "fixture"
  let beforeClose ← runtime.dispatchRequest Request.stats
  require "stats should be admitted before session close" beforeClose.ok
  let active ←
    match ← ActiveRequestRegistry.register runtime.activeRequests none (some "close-drain") with
    | .ok active => pure active
    | .error failure => throw <| IO.userError failure.message
  let closeTask ← Beam.dedicatedTask runtime.close
  waitForCancellation active.cancelRef
  let concurrentCloseTask ← Beam.dedicatedTask runtime.close
  IO.sleep 10
  require "runtime close should wait for admitted dispatch scopes"
    (!(← IO.hasFinished closeTask))
  require "concurrent runtime close should share the same drain"
    (!(← IO.hasFinished concurrentCloseTask))
  ActiveRequestRegistry.unregister runtime.activeRequests (some active)
  match ← IO.wait closeTask with
  | .ok () => pure ()
  | .error err => throw err
  match ← IO.wait concurrentCloseTask with
  | .ok () => pure ()
  | .error err => throw err
  runtime.close
  let afterClose ← runtime.dispatchRequest Request.stats
  require "ordinary requests should be rejected after session close"
    (afterClose.error?.any fun err => err.code == "requestCancelled")
  let shutdown ← runtime.dispatchRequest Request.shutdown
  require "shutdown remains idempotent after admission closes" shutdown.ok
  require "closed admission should leave no active request"
    ((← ActiveRequestRegistry.count runtime.activeRequests) == 0)
  require "closing admission must leave the absent workspace root uncreated" (!(← root.pathExists))

@[beam_cases inprocess]
def runtimeCases : Array (Case (IO Unit)) := #[
  ⟨"broker.teardown.late-write-failure-open", checkLateWriteFailure .open⟩,
  ⟨"broker.teardown.late-write-failure-closed", checkLateWriteFailure .closed⟩,
  ⟨"broker.teardown.late-write-failure-cancelled", checkLateWriteFailure .cancelled⟩,
  ⟨"broker.teardown.shutdown-reply-cleanup-timeout", checkShutdownReplyCleanup .timeout⟩,
  ⟨"broker.teardown.shutdown-reply-cleanup-success", checkShutdownReplyCleanup .success⟩,
  ⟨"broker.teardown.shutdown-reply-cleanup-error", checkShutdownReplyCleanup .error⟩,
  ⟨"broker.teardown.shutdown-reply-cleanup-write-failure", checkShutdownReplyCleanup .writeFailure⟩,
  ⟨"broker.teardown.reader-failure-before-close", checkReaderFailureOverlapsClose .readerFirst⟩,
  ⟨"broker.teardown.close-before-reader-failure", checkReaderFailureOverlapsClose .closeFirst⟩,
  ⟨"broker.teardown.runtime-close-reports-signal-and-stderr-failures", checkUnconfirmedCleanup .runtimeClose .signalFailure true⟩,
  ⟨"broker.teardown.reader-failure-reports-wait-failure", checkUnconfirmedCleanup .readerFailure .waitFailure⟩,
  ⟨"broker.teardown.reset-commits-after-signal-failure", checkUnconfirmedCleanup .reset .signalFailure⟩,
  ⟨"broker.teardown.drop-commits-with-unconfirmed-exit", checkUnconfirmedCleanup .drop .exitNotObserved⟩,
  ⟨"broker.teardown.lifecycle-teardown-releases-state-mutex-reset", checkLifecycleTeardownReleasesStateMutex .reset⟩,
  ⟨"broker.teardown.lifecycle-teardown-releases-state-mutex-drop", checkLifecycleTeardownReleasesStateMutex .drop⟩,
  ⟨"broker.teardown.lifecycle-cleanup-failure-commits-reset", checkLifecycleCleanupFailureCommits .reset⟩,
  ⟨"broker.teardown.lifecycle-cleanup-failure-commits-drop", checkLifecycleCleanupFailureCommits .drop⟩,
  ⟨"broker.teardown.lifecycle-cleanup-failure-commits-drop-stall", checkLifecycleCleanupFailureCommits .drop .stall⟩,
  ⟨"broker.teardown.runtime-close-detaches-all-sessions", checkRuntimeCloseDetachesAllSessions false⟩,
  ⟨"broker.teardown.runtime-close-detaches-all-sessions-and-retains-first-failure", checkRuntimeCloseDetachesAllSessions true⟩,
  ⟨"broker.teardown.request-reports-cleanup-failure-on-new-exit", checkExitedSessionCleanupFailure false⟩,
  ⟨"broker.teardown.runtime-close-reports-cleanup-failure-on-retained-exit", checkExitedSessionCleanupFailure true .runtimeClose⟩
]

end BeamTest.Broker.TeardownTest
