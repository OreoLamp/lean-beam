/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import BeamTest.Case
import BeamTest.Mcp.Client
import BeamTest.Fixture
import BeamTest.Assert

open Lean
open BeamTest.Assert
open BeamTest.Fixture (withScratchDir)

namespace BeamTest.Mcp.DropFailureTest

private def cachedWorkspaces (state : Beam.Mcp.Server.ServerState) (label : String) :
    IO (Std.HashMap Beam.Broker.WorkspaceId Beam.Mcp.Server.Internal.OwnedWorkspace) := do
  let runtime ← requireSome s!"{label} keeps the shared runtime"
    (← Beam.Mcp.Server.Internal.ServerState.runtimeSnapshot state).owned?
  pure runtime.workspaces

private def callTool (client : Client) (id : Nat) (name : String) (root : System.FilePath) : IO Json := do
  let arguments := Json.mkObj <| [
    ("workspace", toJson (Beam.Workspace.Descriptor.ofRoot root))
  ] ++ if name == "lean_close" then [("path", toJson "Missing.lean")] else []
  client.request name id "tools/call" <| some <|
    Client.toolParams name arguments (some Client.modernMeta)

private def successfulResult (label : String) (response : Json) : IO String := do
  let result ← requireObjVal label "result" response
  requireJsonBool label "isError" false result
  requireFieldAbsent label "structuredContent" result
  let content ← IO.ofExcept <| (result.getObjValAs? (Array Json) "content").mapError IO.userError
  require s!"{label}: expected single content block" (content.size == 1)
  let some first := content[0]? | throw <| IO.userError s!"{label}: missing content[0]"
  IO.ofExcept <| (first.getObjValAs? String "text").mapError IO.userError

@[beam_case inprocess "mcp.lifetime.drop-failure"]
def run : IO Unit := withScratchDir fun base => do
  let description : Beam.Runtime.Description := {
    command := "unused", plugin := base / "unused-plugin", daemonBin := base / "unused-daemon"
    toolchain := "drop-failure-fixture", identity := ⟨base, "drop-failure-fixture"⟩
  }
  let resolutions ← IO.mkRef (0 : Nat)
  let opts : Beam.Mcp.Server.Options := {
    resolveRuntime := fun _ _ => do
      resolutions.modify (· + 1)
      pure (.ok description)
    admitRuntime := fun _ _ _ => pure (.ok ())
  }
  withClient opts fun client => do
    let state := client.state
    for name in ["failed", "healthy"] do
      IO.FS.createDirAll (base / name)
      IO.FS.writeFile (base / name / "lakefile.lean") "import Lake\nopen Lake DSL\npackage fixture\n"
    let failedRoot ← Beam.resolveExistingPath (base / "failed")
    let healthyRoot ← Beam.resolveExistingPath (base / "healthy")
    let failedId := (Beam.Workspace.Descriptor.ofRoot failedRoot).cacheKey
    let healthyId := (Beam.Workspace.Descriptor.ofRoot healthyRoot).cacheKey
    let broker ← Beam.Broker.ServerRuntime.create { root := failedRoot } failedId
    match ← broker.initWorkspaceWithConfig healthyId { root := healthyRoot } with
    | .ok _ => pure ()
    | .error failure => throw <| IO.userError failure.error.message
    let (capture, sourceError) ← IO.FS.withFile (base / "write-only-stderr") .write fun source => do
      let capture ← Beam.Broker.startBackendStderrCapture source
      match ← capture.awaitCompletion with
      | .sourceFailed error => pure (capture, error)
      | _ => throw <| IO.userError "MCP cleanup fixture did not fail its stderr source"
    let writes ← IO.mkRef (0 : Nat)
    let signals ← IO.mkRef (0 : Nat)
    let process ← Beam.Broker.BackendProcess.create 0 (pure (some 9)) do
      signals.modify (· + 1)
      throw <| IO.userError "MCP cleanup fixture must not signal an observed exit"
    let stream ← IO.getStdin
    let pending ← Beam.Broker.PendingRequestStore.create
    let session : Beam.Broker.Session := {
      workspaceId := failedId, workspaceGeneration := 1, root := failedRoot
      epoch := 1, sessionToken := "drop-failure-fixture", proc := process
      stdin := { stream with putStr := fun _ => do
        writes.modify (· + 1)
        throw <| IO.userError "MCP cleanup fixture must not write after observed exit"
      }
      stdout := stream, stderrCapture := capture, pending
    }
    broker.state.atomically do
      let current ← get
      let some workspace := current.workspaces.get? failedId
        | throw <| IO.userError "MCP cleanup fixture lost its broker workspace"
      let workspace := { workspace with lean := { nextEpoch := 2, session? := some session } }
      set { current with workspaces := current.workspaces.insert failedId workspace }
    let cached := Beam.Mcp.Server.Internal.OwnedRuntime.mk broker <|
      ({} : Std.HashMap _ _)
        |>.insert failedId (Beam.Mcp.Server.Internal.OwnedWorkspace.mk failedRoot description 0 0 0 none)
        |>.insert healthyId (Beam.Mcp.Server.Internal.OwnedWorkspace.mk healthyRoot description 1 0 0 none)
    Beam.Mcp.Server.Internal.ServerState.install state (.active (some cached)) (nextWorkspaceInstance? := some 2)
    let failed ← requireObjVal "failed drop" "error" (← callTool client 1 "lean_drop_workspace" failedRoot)
    requireJsonInt "failed drop" "code" (-32603) failed
    requireJsonString "failed drop reports the original cleanup error" "message"
      s!"backend stderr source failed while draining: {sourceError}" failed
    require "failed drop keeps the committed broker removal"
      ((← broker.workspaceRoot? failedId).isNone)
    let workspaces ← cachedWorkspaces state "failed drop"
    require "failed drop removes stale MCP membership" (!workspaces.contains failedId)
    require "failed drop retains unrelated MCP membership" (workspaces.contains healthyId)
    discard <| successfulResult "unrelated workspace after failed drop" <|
      ← callTool client 2 "lean_close" healthyRoot
    require "unrelated cached workspace does not resolve again" ((← resolutions.get) == 0)
    discard <| successfulResult "ordinary request after failed drop" <|
      ← callTool client 3 "lean_close" failedRoot
    require "ordinary request recreates the dropped broker workspace"
      ((← broker.workspaceRoot? failedId) == some failedRoot && (← resolutions.get) == 1)
    let workspaces ← cachedWorkspaces state "recreated workspace"
    require "recreated workspace has a new MCP instance"
      (workspaces[failedId]?.any fun workspace => workspace.serial == 2)
    let dropped ← successfulResult "drop recreated workspace" <|
      ← callTool client 4 "lean_drop_workspace" failedRoot
    require s!"drop recreated workspace: {dropped}" (dropped == "dropped: true")
    let repeated ← successfulResult "repeat drop after cleanup failure" <|
      ← callTool client 5 "lean_drop_workspace" failedRoot
    require s!"repeat drop after cleanup failure: {repeated}"
      (repeated == "dropped: false\nreason: notFound")
    require "drop and repeated drop do not resolve runtimes" ((← resolutions.get) == 1)
    require "observed exit prevents graceful writes and signalling"
      ((← writes.get) == 0 && (← signals.get) == 0)

end BeamTest.Mcp.DropFailureTest
