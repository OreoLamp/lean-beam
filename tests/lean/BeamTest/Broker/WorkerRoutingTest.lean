/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import BeamTest.Case
import Beam.Broker.Protocol
import BeamTest.Assert
import BeamTest.Broker.WorkerFixture

open Lean Beam.Broker BeamTest.Assert BeamTest.Fixture BeamTest.Broker.ClientUtil BeamTest.Broker.ProcessUtil

namespace BeamTest.Broker.WorkerRoutingTest

private def writeProject (root : System.FilePath) : IO Unit := do
  IO.FS.writeFile (root / "Main.lean") <| String.intercalate "\n" [
    "-- routing fixture",
    "def versionedAnswer : Nat := 42",
    "def versionedCall : Nat := Nat.add 1 2",
    "example : True := by",
    "  trivial",
    ""
  ]

@[beam_case inprocess "broker.lean.workspace-drop-worker-isolation" needs "lean-worker"]
def realWorkspaceDropStopsOnlyItsWorker : IO Unit :=
  WorkerFixture.withWorkerRuntime "worker-routing-drop" writeProject fun root server => do
    let secondId : WorkspaceId := "other-worker"
    let secondRoot := root / "other"
    IO.FS.createDirAll secondRoot
    IO.FS.writeFile (secondRoot / "lakefile.toml")
      "name = \"Other\"\n[[lean_lib]]\nname = \"Other\"\n"
    IO.FS.writeFile (secondRoot / "Main.lean") "def otherAnswer : Nat := 7\n"
    let description ← WorkerFixture.runtimeDescription secondRoot
    let initialized ← server.initWorkspaceWithConfig secondId
      (BrokerConfig.ofRuntime secondRoot description)
    let .ok _ := initialized
      | throw <| IO.userError "failed to initialize the second worker workspace"
    discard <| requireResponseResult "syncFile" (← WorkerFixture.call server (.syncFile { path := "Main.lean" }))
    let secondSynced ← server.dispatchRequest {
      payload := .syncFile { path := "Main.lean" }
      workspaceId? := some secondId
    }
    discard <| requireResponseResult "secondSynced" secondSynced
    let droppedProc ← WorkerFixture.backendProcess server WorkerFixture.workspaceId
    let retainedProc ← WorkerFixture.backendProcess server secondId
    require "both real workers are running before drop"
      ((← droppedProc.observe).isNone && (← retainedProc.observe).isNone)

    let dropResponse ← server.dispatchRequest {
      payload := .dropWorkspace
      workspaceId? := some WorkerFixture.workspaceId
    }
    let dropPayload ← requireResponseResult "dropResponse" dropResponse
    require "workspace drop reports a committed drop"
      ((dropPayload.getObjValAs? Bool "dropped").toOption == some true)
    require "dropped workspace is no longer registered"
      ((← server.workspaceRoot? WorkerFixture.workspaceId).isNone)
    match ← droppedProc.waitForExit 10000 with
    | some (.exited _) => pure ()
    | some (.waitFailed err) => throw <| IO.userError s!"dropped worker wait failed: {err}"
    | none => throw <| IO.userError "workspace drop did not stop its real Lean worker"
    require "dropping one workspace leaves the other real worker running"
      ((← retainedProc.observe).isNone)
    let retained ← server.dispatchRequest {
      payload := .runAt {
        path := "Main.lean", version? := some 1, line := 0, character := 0, text := "#check Nat"
      }
      workspaceId? := some secondId
    }
    discard <| requireResponseResult "retained" retained

private def versionedRequests (version? : Option Nat) : Array (String × RequestPayload) := #[
  ("hover", .hover { path := "Main.lean", version?, line := 1, character := 5 }),
  ("definition", .definition { path := "Main.lean", version?, line := 2, character := 26 }),
  ("signature-help", .signatureHelp { path := "Main.lean", version?, line := 2, character := 29 }),
  ("document-symbols", .documentSymbols { path := "Main.lean", version? }),
  ("goals", .goals { path := "Main.lean", version?, line := 4, character := 2 })
]

@[beam_case inprocess "broker.lean.request-version-routing" needs "lean-worker"]
def versionedBrokerRequestSurface : IO Unit :=
  WorkerFixture.withWorkerRuntime "worker-routing-versions" writeProject fun _ server => do
    let synced ← requireResponseResult "syncFile" (← WorkerFixture.call server (.syncFile { path := "Main.lean" }))
    let sync : SyncFileResult ← IO.ofExcept <| fromJson? synced
    require "the request matrix starts from its literal first accepted version" (sync.version == 1)
    for (name, payload) in versionedRequests none do
      let response ← WorkerFixture.call server payload
      discard <| requireResponseResult "response" response
      require s!"{name} broker response is stamped with the accepted version"
        (response.documentVersion? == some 1)
    for (name, payload) in versionedRequests (some 0) do
      let response ← WorkerFixture.call server payload
      expectVersionMismatch s!"{name} stale version" response 0 1

@[beam_case inprocess "broker.lean.handle-routing" needs "lean-worker"]
def runAtRunWithReleaseRoutesHandle : IO Unit :=
  WorkerFixture.withWorkerRuntime "worker-routing-handle" (fun root => do
    IO.FS.writeFile (root / "Main.lean") "example : True := by\n  trivial\n"
  ) fun _ server => do
    let syncJson ← requireResponseResult "syncFile" (← WorkerFixture.call server (.syncFile { path := "Main.lean" }))
    let sync : SyncFileResult ← IO.ofExcept <| fromJson? syncJson
    let minted ← requireResponseResult "runAt" (← WorkerFixture.call server (.runAt {
      path := "Main.lean", version? := some sync.version, line := 1, character := 2,
      text := "skip", storeHandle? := some true
    }))
    let handle : Handle ← IO.ofExcept <| minted.getObjValAs? Handle "handle"
    let continued ← requireResponseResult "runWith" (← WorkerFixture.call server (.runWith {
      path := "Main.lean", handle, text := "trivial"
    }))
    require "broker run_with executes the minted worker handle"
      ((continued.getObjValAs? Bool "success").toOption == some true)
    discard <| requireResponseResult "release" (← WorkerFixture.call server (.release { path := "Main.lean", handle }))
    discard <| requireErrorCode "runWith after release" "invalidParams" (← WorkerFixture.call server (.runWith {
      path := "Main.lean", handle, text := "trivial"
    }))

end BeamTest.Broker.WorkerRoutingTest
