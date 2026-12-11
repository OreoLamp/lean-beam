/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import BeamTest.Case
import BeamTest.Assert
import BeamTest.Fixture
import BeamTest.Broker.Backend

/-! The broker's document versions are tokens for source text: identical text keeps its version,
and changed text always gets a higher one, across close, refresh, eviction and workspace drop. Only
a new runtime starts again from 1. -/

open Lean Beam.Broker
open BeamTest.Assert (require requireEq)

namespace BeamTest.Broker.VersionIdentityTest

private def workspaceId : WorkspaceId := "version-identity"

private def call (server : ServerRuntime) (payload : RequestPayload) : IO Response :=
  server.dispatchRequest { payload, workspaceId? := some workspaceId }

private def version (server : ServerRuntime) (payload : RequestPayload) : IO Nat := do
  let response ← call server payload
  require s!"fixture request failed: {(toJson response).compress}" response.ok
  IO.ofExcept <| (response.result?.getD Json.null).getObjValAs? Nat "version"

private def sync (server : ServerRuntime) (path : String) : IO Nat :=
  version server (.syncFile { path })

/-- Open another document, which evicts `Main.lean` under `maxOpenDocs? := some 1`. -/
private def evictMain (server : ServerRuntime) : IO Unit := do
  discard <| sync server "Other.lean"
  let closed ← call server (.close { path := "Main.lean" })
  require s!"Main.lean was evicted: {(toJson closed).compress}"
    ((closed.result?.bind (·.getObjValAs? Bool "closed" |>.toOption)) == some false)

@[beam_case inprocess "broker.version-identity"]
def versionIdentity : IO Unit := BeamTest.Fixture.withScratchDir fun base => do
  let root ← Beam.resolveExistingPath base
  let main := root / "Main.lean"
  let (a, b) := ("def value : Nat := 1\n", "def value : Nat := 2\n")
  IO.FS.writeFile main a
  IO.FS.writeFile (root / "Other.lean") "def other : Nat := 0\n"
  let backend ← Backend.new
  let start := do
    ServerRuntime.create (BrokerConfig.ofRuntime root (Backend.description root) (maxOpenDocs? := some 1))
      workspaceId (backend := { launch := backend.launch })
  let server ← start
  BeamTest.Fixture.withFixtureCleanup (cleanup := server.close) do
    requireEq "the first open" (← sync server "Main.lean") 1
    discard <| call server (.close { path := "Main.lean" })
    requireEq "identical text reopens at its version after close" (← sync server "Main.lean") 1
    requireEq "an explicit refresh of identical text keeps its version"
      (← version server (.refreshFile { path := "Main.lean" })) 1
    IO.FS.writeFile main b
    requireEq "changed text gets a higher version" (← sync server "Main.lean") 2
    discard <| call server (.close { path := "Main.lean" })
    IO.FS.writeFile main a
    requireEq "a revert while closed does not reuse the earlier version" (← sync server "Main.lean") 3
    evictMain server
    requireEq "identical text keeps its version after eviction" (← sync server "Main.lean") 3
    IO.FS.writeFile main b
    evictMain server
    requireEq "changed text after eviction gets a higher version" (← sync server "Main.lean") 4
    let reopen := fun (label : String) => do
      let response ← call server .dropWorkspace
      require s!"{label}: workspace drop failed: {(toJson response).compress}" response.ok
      let response ← call server (.initWorkspace { root := root.toString })
      require s!"{label}: workspace reinit failed: {(toJson response).compress}" response.ok
    reopen "first drop"
    requireEq "identical text keeps its version after a workspace drop" (← sync server "Main.lean") 4
    reopen "second drop"
    IO.FS.writeFile main a
    requireEq "changed text after a workspace drop gets a higher version" (← sync server "Main.lean") 5
  let fresh ← start
  BeamTest.Fixture.withFixtureCleanup (cleanup := fresh.close) do
    requireEq "a new runtime starts again from version 1" (← sync fresh "Main.lean") 1

end BeamTest.Broker.VersionIdentityTest
