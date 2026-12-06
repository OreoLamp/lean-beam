/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import BeamTest.Case
import Beam.Broker.Errors
import Beam.Broker.Lean
import Beam.Broker.Server
import BeamTest.Broker.FixtureUtil
import BeamTest.Broker.FixtureChild
import BeamTest.Broker.JsonAssert
import BeamTest.Broker.DocumentFixture

/-! Own runtime workspace lifecycle, metrics, and isolation across generations. -/
namespace BeamTest.Broker.WorkspaceLifecycleTest

open Lean
open Lean.Lsp
open Beam.Broker
open BeamTest.Broker.JsonAssert
open BeamTest.Broker.TestUtil (withFixtureCleanup withScratchDir)
open BeamTest.Broker.DocumentFixture (heldSourceRead)
open BeamTest.Broker.FixtureChild (withFixtureChild)

private def checkWorkspaceLifecycleProtocol : IO Unit := do
  let root := System.FilePath.mk "/workspace"
  let emptyRuntimeIdRejected ←
    try
      discard <| Beam.Broker.ServerRuntime.create ({ root } : Beam.Broker.BrokerConfig) ""
      pure false
    catch err =>
      pure <| err.toString.contains "workspace id must be non-empty"
  require "broker runtime constructor should reject an empty workspace id" emptyRuntimeIdRejected

  let runtime ← Beam.Broker.ServerRuntime.create
    ({ root } : Beam.Broker.BrokerConfig) "fixture"
  withFixtureCleanup (cleanup := runtime.close) do
    require "broker workspace query should expose the constructor workspace"
      ((← runtime.workspaceRoot? "fixture") == some root)
    require "broker workspace query should reject an unknown workspace"
      ((← runtime.workspaceRoot? "unknown") == none)
    for request in #[Request.ensure, { payload := .initWorkspace { root := root.toString } },
        { payload := .dropWorkspace }] do
      discard <| requireError s!"{request.op.key} rejects omitted workspace identity"
        "invalidParams" "workspaceId is required" (← runtime.dispatchRequest request)
    let processStatsResp ← runtime.dispatchRequest Request.stats
    let some processStats := processStatsResp.result?
      | throw <| IO.userError s!"process-wide stats failed: {(toJson processStatsResp).compress}"
    requireFieldAbsent "process-wide stats" "root" processStats
    requireFieldAbsent "process-wide stats" "session" processStats
    requireFieldAbsent "process-wide stats" "metrics" processStats
    discard <| IO.ofExcept <| processStats.getObjVal? "workspaces"
    let scopedStatsResp ← runtime.dispatchRequest { Request.stats with workspaceId? := some "fixture" }
    let some scopedStats := scopedStatsResp.result?
      | throw <| IO.userError s!"workspace stats failed: {(toJson scopedStatsResp).compress}"
    requireFieldAbsent "workspace stats" "sessions" scopedStats
    requireFieldAbsent "workspace stats" "byBackend" scopedStats
    let session ← requireObjVal "workspace stats" "session" scopedStats
    requireJsonBool "workspace session" "active" false session
    let metrics ← requireObjVal "workspace stats" "metrics" scopedStats
    let starts ← IO.ofExcept <| metrics.getObjValAs? Nat "sessionStarts"
    require "inspection should not start a session" (starts == 0)

    let seedMetrics := runtime.state.atomically do
      let state ← get
      let some workspace := state.workspaces.get? "fixture"
        | throw <| IO.userError "metrics fixture workspace is missing"
      let metrics : WorkspaceMetrics := {
        sessionStarts := 2
        sessionRestarts := 1
        requestCount := 1
        successCount := 1
        ops := ({} : Std.TreeMap String OpStats).insert "run_at" {
          count := 1, successCount := 1
        }
      }
      set { state with workspaces := state.workspaces.insert "fixture" { workspace with metrics } }
    let requireFreshMetrics := fun label => do
      let response ← runtime.dispatchRequest { Request.stats with workspaceId? := some "fixture" }
      let some payload := response.result?
        | throw <| IO.userError s!"{label}: stats failed: {(toJson response).compress}"
      let metrics ← requireObjVal label "metrics" payload
      for field in #["sessionStarts", "sessionRestarts", "requestCount", "successCount",
          "errorCount", "cancelledCount", "workerExitedCount", "invalidParamsCount"] do
        let count ← IO.ofExcept <| metrics.getObjValAs? Nat field
        require s!"{label} clears {field}" (count == 0)
      let ops ← requireObjVal label "ops" metrics
      require s!"{label} clears per-operation counters" (ops == Json.mkObj [])
    seedMetrics
    match ← runtime.initWorkspaceWithConfig "fixture" ({ root } : BrokerConfig) (some .reset) with
    | .error failure =>
        throw <| IO.userError s!"metrics fixture reset failed: {failure.error.message}"
    | .ok _ => pure ()
    requireFreshMetrics "workspace reset"
    seedMetrics

    let dropResult ← runtime.dropWorkspace "fixture"
    match dropResult with
    | .error failure =>
        throw <| IO.userError s!"broker workspace drop failed: {failure.error.message}"
    | .ok dropped =>
        require "broker workspace drop should succeed" dropped.dropped
        require "broker workspace drop should invalidate handles" dropped.invalidatedHandles
    require "broker workspace query should observe a dropped workspace"
      ((← runtime.workspaceRoot? "fixture") == none)

    match ← runtime.initWorkspaceWithConfig "fixture" ({ root } : Beam.Broker.BrokerConfig) with
    | .error failure =>
        throw <| IO.userError s!"typed broker workspace initialization failed: {failure.error.message}"
    | .ok initialized =>
        require "typed broker workspace initialization should return its workspace"
          (initialized.workspaceId == "fixture" && initialized.root == root)
        require "typed broker workspace initialization should report a new runtime"
          (!initialized.runtimeReused && !initialized.invalidatedHandles)
    requireFreshMetrics "workspace recreation after drop"

private def checkWorkspaceSnapshotResetIsolation : IO Unit := withScratchDir fun base => do
  let workspaceId := "snapshot-reset"
  let oldRoot := base / "old"
  let newRoot := base / "new"
  let path := oldRoot / "Slow.lean"
  IO.FS.createDirAll oldRoot
  IO.FS.createDirAll newRoot
  IO.FS.writeFile path "def slowSnapshot : Nat := 1\n"
  let (readSource, readEntered, releaseRead) ← heldSourceRead path
  let runtime ← ServerRuntime.create ({ root := oldRoot } : BrokerConfig) workspaceId
    (readSource := readSource)
  let requestTask ← IO.asTask (prio := Task.Priority.dedicated) <|
    runtime.dispatchRequest {
      payload := .updateFile { path := "Slow.lean" }
      workspaceId? := some workspaceId
    }
  let cleanup := do
    releaseRead
    let some _ ← Beam.waitTaskWithTimeout requestTask 5000
      | throw <| IO.userError "snapshot-reset fixture left a source read running"
    runtime.close
  withFixtureCleanup (cleanup := cleanup) do
    let some (some ()) ← Beam.waitTaskWithTimeout readEntered 5000
      | throw <| IO.userError "snapshot-reset read did not capture its admitted contents"
    let oldGeneration ← runtime.state.atomically do
      let state ← get
      let some workspace := state.workspaces.get? workspaceId
        | throw <| IO.userError "snapshot-reset workspace disappeared before reset"
      pure workspace.generation
    match ← runtime.initWorkspaceWithConfig workspaceId { root := newRoot } (some .reset) with
    | .error failure =>
        throw <| IO.userError s!"snapshot-reset workspace reset failed: {failure.error.message}"
    | .ok result =>
        require "snapshot-reset should invalidate the previous workspace generation"
          result.invalidatedHandles
    let newGeneration ← runtime.state.atomically do
      let state ← get
      let some workspace := state.workspaces.get? workspaceId
        | throw <| IO.userError "snapshot-reset workspace disappeared after reset"
      pure workspace.generation
    require "workspace reset should allocate a fresh generation" (newGeneration != oldGeneration)
    releaseRead
    let some (.ok response) ← Beam.waitTaskWithTimeout requestTask 5000
      | throw <| IO.userError "snapshot-reset request did not settle"
    require "an old-generation source snapshot should be rejected as stale"
      (response.error?.any fun err =>
        err.code == "contentModified" && err.message.contains "changed while")
    let leanSessionActive ← runtime.state.atomically do
      let state ← get
      pure <| state.workspaces.get? workspaceId |>.bind (fun workspace => workspace.lean.session?)
        |>.isSome
    require "a stale snapshot should not start a backend in the replacement workspace"
      !leanSessionActive

private def withPendingOnlySession
    (workspaceId : WorkspaceId) (root exit : System.FilePath)
    (act : Session → IO Unit) : IO Unit :=
  withFixtureChild {
    toStdioConfig := brokerStdio
    cmd := "python3"
    args := #[
      "-c",
      "import pathlib, sys, time\nwhile not pathlib.Path(sys.argv[1]).exists(): time.sleep(0.01)",
      exit.toString
    ]
  } fun child proc => do
    let pending ← PendingRequestStore.create
    let stderrCapture ← startBackendStderrCapture child.stderr
    act {
      workspaceId
      workspaceGeneration := 1
      root
      epoch := 1
      sessionToken := s!"pending-only-{workspaceId}"
      proc
      stdin := IO.FS.Stream.ofHandle child.stdin
      stdout := IO.FS.Stream.ofHandle child.stdout
      stderrCapture
      pending
    }

private partial def takePendingRequests
    (store : PendingRequestStore)
    (count : Nat)
    (tries : Nat := 200) : IO (Array PendingRequest) := do
  let entries ← PendingRequestStore.snapshotEntries store
  if entries.size >= count then
    let mut pending := #[]
    for (id, _) in entries.take count do
      if let some request ← PendingRequestStore.remove store id then
        pending := pending.push request
    pure pending
  else if tries == 0 then
    throw <| IO.userError s!"timed out waiting for {count} pending backend request(s)"
  else
    IO.sleep 10
    takePendingRequests store count (tries - 1)

private partial def waitForWorkspaceRoot
    (runtime : ServerRuntime)
    (workspaceId : WorkspaceId)
    (expected : System.FilePath)
    (tries : Nat := 200) : IO Bool := do
  if (← runtime.workspaceRoot? workspaceId) == some expected then
    pure true
  else if tries == 0 then
    pure false
  else
    IO.sleep 10
    waitForWorkspaceRoot runtime workspaceId expected (tries - 1)

private def checkCompletedRequestResetIsolation : IO Unit := withScratchDir fun base => do
  let nonce ← IO.monoNanosNow
  let workspaceId := s!"completed-reset-{nonce}"
  let oldRoot := base / "old"
  let newRoot := base / "new"
  let exit := oldRoot / "exit-backend"
  IO.FS.createDirAll oldRoot
  IO.FS.createDirAll newRoot
  IO.FS.writeFile (oldRoot / "Demo.lean") "def demo : Nat := 1\n"
  withPendingOnlySession workspaceId oldRoot exit fun session => do
    let runtime ← ServerRuntime.create ({ root := oldRoot } : BrokerConfig) workspaceId
    let cleanup := do
      try
        if !(← exit.pathExists) then
          IO.FS.writeFile exit "exit"
      finally runtime.close
    withFixtureCleanup (cleanup := cleanup) do
      let documentHandle ← IO.mkRef (none : Option RequestHandle)
      runtime.state.atomically do
        let state ← get
        let some workspace := state.workspaces.get? workspaceId
          | throw <| IO.userError "completed-reset workspace disappeared"
        let workspace := { workspace with
          lean := { nextEpoch := 2, session? := some session }
        }
        set { state with workspaces := state.workspaces.insert workspaceId workspace }
      let documentTask ← IO.asTask (prio := Task.Priority.dedicated) <| runtime.dispatchRequestWithHandle {
        payload := .runAt {
          path := "Demo.lean"
          version? := some 1
          line := 0
          character := 0
          text := "rfl"
        }
        workspaceId? := some workspaceId
      } fun handle => do
        documentHandle.set (some handle)
        pure true
      let symbolsTask ← IO.asTask (prio := Task.Priority.dedicated) <| runtime.dispatchRequest {
        payload := .workspaceSymbols { query := "demo" }
        workspaceId? := some workspaceId
      }
      let requests ← takePendingRequests session.pending 2
      try
        let resetTask ← IO.asTask (prio := Task.Priority.dedicated) <|
          runtime.initWorkspaceWithConfig workspaceId { root := newRoot } (some .reset)
        unless ← waitForWorkspaceRoot runtime workspaceId newRoot do
          throw <| IO.userError "completed-reset workspace reset did not commit"
        let some handle ← documentHandle.get
          | throw <| IO.userError "completed-reset document request has no cancellation handle"
        require "reset fixture marks cancellation before its successful backend reply" (← handle.cancel)
        for request in requests do
          PendingRequest.resolveResponse request (Json.mkObj [])
        for (label, task) in [("document request", documentTask), ("workspace symbols", symbolsTask)] do
          let response ← IO.ofExcept <| ← IO.wait task
          require s!"{label}: an old-session result should be rejected after reset"
            (response.error?.any fun err => err.code == "workerExited")
        let shutdownRequests ← takePendingRequests session.pending 1
        for request in shutdownRequests do
          PendingRequest.resolveResponse request Json.null
        IO.FS.writeFile exit "exit"
        match ← IO.ofExcept <| ← IO.wait resetTask with
        | .ok result =>
            require "completed reset should invalidate the old session" result.invalidatedHandles
        | .error failure =>
            throw <| IO.userError s!"completed workspace reset failed: {failure.error.message}"
      finally
        -- These promises were removed from the store, so runtime closure cannot settle them.
        for request in requests do
          request.resolveFailure (responseFailureFor .internalError "completed-reset fixture cleanup")

def cases : Array (Case (IO Unit)) := #[
  ⟨"broker.workspace.workspace-lifecycle-protocol", checkWorkspaceLifecycleProtocol⟩,
  ⟨"broker.workspace.workspace-snapshot-reset-isolation", checkWorkspaceSnapshotResetIsolation⟩,
  ⟨"broker.workspace.completed-request-reset-isolation", checkCompletedRequestResetIsolation⟩
]

end BeamTest.Broker.WorkspaceLifecycleTest
