/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import BeamTest.Case
import BeamTest.Assert
import BeamTest.Broker.WorkerFixture
import Beam.Task

open Lean Beam.Broker BeamTest.Assert BeamTest.Fixture BeamTest.Broker.ClientUtil BeamTest.Broker.ProcessUtil

namespace BeamTest.Broker.SyncConcurrencyProbe

private def writeHeldSource (root : System.FilePath) (name : String) :
    IO (System.FilePath × System.FilePath) := do
  let started := root / s!"{name}.started"
  let release := root / s!"{name}.release"
  let lines := [
    "import Lean.Elab.Command",
    "open Lean Elab Command",
    "elab \"hold_worker_probe\" : command => do",
    s!"  IO.FS.writeFile {toJson started.toString |>.compress} \"started\"",
    s!"  let releasePath := System.FilePath.mk {toJson release.toString |>.compress}",
    "  let deadline := (← IO.monoMsNow) + 30000",
    "  while !(← releasePath.pathExists) do",
    "    if (← IO.monoMsNow) >= deadline then throwError \"test release gate timed out\"",
    "    IO.sleep 10",
    "hold_worker_probe",
    "def heldProbeValue : Nat := 1",
    ""
  ]
  IO.FS.writeFile (root / s!"{name}.lean") (String.intercalate "\n" lines)
  pure (started, release)

private def waitForMarker (path : System.FilePath)
    (request : Task (Except IO.Error Response)) : IO Unit := do
  let deadline := (← IO.monoMsNow) + 15000
  while !(← path.pathExists) do
    if ← IO.hasFinished request then
      let response ← IO.ofExcept request.get
      throw <| IO.userError s!"worker request finished before gate {path}: {(toJson response).compress}"
    unless (← IO.monoMsNow) < deadline do
      throw <| IO.userError s!"Lean worker did not reach the held-command gate: {path}"
    IO.sleep 10

private def settled (label : String) (task : Task (Except IO.Error Response)) : IO Response := do
  match ← Beam.waitTaskWithTimeout task 10000 with
  | some (.ok response) => pure response
  | some (.error error) => throw <| IO.userError s!"{label} failed: {error}"
  | none => throw <| IO.userError s!"{label} did not settle within 10 seconds"

private abbrev RequestTask := Task (Except IO.Error Response)

private def withHeldRequest (label : String) (started release : System.FilePath)
    (request : IO Response) (check : RequestTask → (String → IO Response → IO RequestTask) → IO α) :
    IO α := do
  let tasks ← IO.mkRef (#[] : Array (String × RequestTask))
  let start := fun name action => do
    let task ← Beam.dedicatedTask action
    tasks.modify (·.push (name, task))
    pure task
  withFixtureCleanup (cleanup := do
    IO.FS.writeFile release "release"
    let issues ← (← tasks.get).filterMapM fun (name, task) => do
      match ← (settled name task).toBaseIO with
      | .ok _ => pure none
      | .error error => pure (some error.toString)
    finishWithIssues (.ok ()) issues) do
    let task ← start label request
    waitForMarker started task
    check task start

private def checkIndependentOverlap (label : String) (payload : RequestPayload) : IO Unit :=
  WorkerFixture.withWorkerRuntime "lean-independent-overlap" (fun _ => pure ()) fun root server => do
    let (started, release) ← writeHeldSource root "Slow"
    IO.FS.writeFile (root / "Fast.lean") "def independentValue : Nat := 2\n"
    let slow ← withHeldRequest "held sync" started release
        (WorkerFixture.call server (.syncFile { path := "Slow.lean" })) fun slow start => do
      let peer ← start label (WorkerFixture.call server payload)
      discard <| requireResponseResult "settled" (← settled s!"{label} while another file is held" peer)
      require "slow elaboration remains held until the test releases it"
        (!(← IO.hasFinished slow) && !(← release.pathExists))
      pure slow
    discard <| requireResponseResult "IO" (← IO.ofExcept slow.get)

@[beam_case inprocess "broker.lean.independent-sync-overlap" needs "lean-worker"]
def independentSyncOverlap : IO Unit :=
  checkIndependentOverlap "independent sync" (.syncFile { path := "Fast.lean" })

@[beam_case inprocess "broker.lean.independent-hover-overlap" needs "lean-worker"]
def independentHoverOverlap : IO Unit :=
  checkIndependentOverlap "independent hover" (.hover { path := "Fast.lean", line := 0, character := 5 })

@[beam_case inprocess "broker.lean.same-file-supersession" needs "lean-worker"]
def sameFileSupersession : IO Unit :=
  WorkerFixture.withWorkerRuntime "lean-sync-supersession" (fun _ => pure ()) fun root server => do
    let (started, release) ← writeHeldSource root "Main"
    let request := WorkerFixture.call server (.syncFile { path := "Main.lean" })
    let old ← withHeldRequest "superseded same-file sync" started release request fun old start => do
      IO.FS.writeFile (root / "Main.lean") "def heldProbeValue : Nat := 2\n"
      let newer ← start "newer same-file sync" request
      let payload ← requireResponseResult "settled" (← settled "newer same-file sync" newer)
      let result ← requireSyncFileResult "newer same-file sync" payload
      require "new sync observes the second document version" (result.version == 2)
      pure old
    expectVersionMismatch "superseded same-file sync" (← IO.ofExcept old.get) 1 2

/-- Lose the entire Lean server while a file worker is busy, then exercise the replacement. -/
@[beam_case inprocess "broker.lean.backend-restart" needs "lean-worker"]
def backendRestart : IO Unit :=
  WorkerFixture.withWorkerRuntime "lean-backend-restart" (fun root =>
    IO.FS.writeFile (root / "Proof.lean") "example : True := by\n  trivial\n") fun root server => do
    let syncProof := WorkerFixture.call server (.syncFile { path := "Proof.lean" })
    let original ← requireSyncFileResult "before backend exit" (← requireResponseResult "syncProof" (← syncProof))
    let minted ← requireResponseResult "runAt" (← WorkerFixture.call server (.runAt {
      path := "Proof.lean", version? := some original.version, line := 1, character := 2,
      text := "skip", storeHandle? := some true
    }))
    let handle : Handle ← IO.ofExcept <| minted.getObjValAs? Handle "handle"
    let backend ← WorkerFixture.backendProcess server WorkerFixture.workspaceId
    let stats := WorkerFixture.callRequest server Request.stats
    let before ← requireObjVal "before backend exit" "metrics" (← requireResponseResult "stats" (← stats))

    let (started, release) ← writeHeldSource root "Slow"
    let failure ← withHeldRequest "sync during backend exit" started release
        (WorkerFixture.call server (.syncFile { path := "Slow.lean" })) fun pending _ => do
      require "sync is still held by the live backend"
        (!(← IO.hasFinished pending) && (← backend.observe).isNone)
      let .exited _ ← backend.terminate 5000
        | throw <| IO.userError "test could not confirm exit of the owned Lean server"
      settled "sync during backend exit" pending
    let error ← IO.ofExcept <| Pure.requireErrorCode "sync during backend exit" "workerExited" failure
    let data ← requireErrorData "sync during backend exit" error
    let recovery ← IO.ofExcept <| data.getObjValAs? WorkerRecovery "recovery"
    require s!"confirmed exit advertises a new backend, got {data.compress}" (recovery == .newBackend)
    require s!"backend failure reports the phase and stderr tail, got {error.message}"
      (error.message.contains "Lean backend failed after startup" &&
        error.message.contains "backend stderr tail (last 16384 bytes):")

    let reopened ← requireSyncFileResult "after backend restart" (← requireResponseResult "syncProof" (← syncProof))
    require "unchanged source reopens at the same document version" (reopened.version == original.version)
    discard <| requireError "old handle after backend restart" "contentModified"
      "handle belongs to a stale backend session" (← WorkerFixture.call server (.runWith {
        path := "Proof.lean", handle, text := "trivial"
      }))
    let afterStats ← requireResponseResult "stats" (← stats)
    let session ← requireObjVal "after backend restart" "session" afterStats
    requireJsonBool "replacement backend" "active" true session
    let after ← requireObjVal "after backend restart" "metrics" afterStats
    -- The interrupted sync, the replacement sync, and the stale-handle request all count.
    for (field, increment) in [("sessionStarts", 1), ("sessionRestarts", 1), ("requestCount", 3)] do
      let baseline ← IO.ofExcept <| before.getObjValAs? Int field
      requireJsonInt "backend replacement accounting" field (baseline + increment) after

@[beam_case inprocess "broker.lean.active-cancellation-settles" needs "lean-worker"]
def activeCancellationSettles : IO Unit :=
  WorkerFixture.withWorkerRuntime "lean-active-cancel" (fun _ => pure ()) fun root server => do
    let (started, release) ← writeHeldSource root "Cancel"
    IO.FS.writeFile (root / "After.lean") "def afterCancel : Nat := 7\n"
    let handleRef ← IO.mkRef (none : Option RequestHandle)
    let request := server.dispatchRequestWithHandle {
      payload := .syncFile { path := "Cancel.lean" }
      workspaceId? := some WorkerFixture.workspaceId
      clientRequestId? := some "active-cancel"
    } (fun handle => do
      handleRef.set (some handle)
      pure true)
    let pending ← withHeldRequest "cancelled worker sync" started release request fun pending _ => do
      let some handle ← handleRef.get | throw <| IO.userError "active request did not publish its handle"
      require "cancellation starts while elaboration is active" (!(← IO.hasFinished pending))
      require "cancel capability is attached to the active worker request" (← handle.cancel)
      pure pending
    -- Cancellation is cooperative. The gate is released and the producer settled before
    -- the cancellation outcome is required.
    discard <| requireErrorCode "pending" "requestCancelled" (← IO.ofExcept pending.get)
    discard <| requireResponseResult "syncFile" (← WorkerFixture.call server (.syncFile { path := "After.lean" }))

end BeamTest.Broker.SyncConcurrencyProbe
