/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import Beam.Broker.Server
import BeamTest.Broker.FixtureUtil
import BeamTest.Broker.ProcessUtil
import BeamTest.TestHarness

namespace BeamTest.Broker.WorkerFixture

open Beam.Broker

def workspaceId : WorkspaceId := "worker-test"

def runtimeDescription (root : System.FilePath) : IO Beam.Runtime.Description := do
  pure {
    command := "lean"
    plugin := ← BeamTest.TestHarness.pluginPath
    daemonBin := ← BeamTest.Broker.TestUtil.daemonExe
    toolchain := "test worker"
    identity := ⟨root, "test worker"⟩
  }

def call (server : ServerRuntime) (payload : RequestPayload) : IO Response :=
  server.dispatchRequest { payload, workspaceId? := some workspaceId }

def callRequest (server : ServerRuntime) (request : Request) : IO Response :=
  server.dispatchRequest { request with workspaceId? := some workspaceId }

/-- Get the owned Lean server process for a test that observes or interrupts its lifetime. -/
def backendProcess (server : ServerRuntime) (id : WorkspaceId) : IO BackendProcess :=
  server.withState do
    let some session := ((← get).workspaces.get? id).bind (·.lean.session?)
      | throw <| IO.userError s!"workspace {id} has no Lean backend session"
    pure session.proc

def callWithStream (server : ServerRuntime) (request : Request) :
    IO (Response × Array SyncFileProgress × Array StreamDiagnostic) := do
  let progress ← IO.mkRef #[]
  let diagnostics ← IO.mkRef #[]
  let response ← server.dispatchRequest { request with workspaceId? := some workspaceId }
    (some fun event => progress.modify (·.push event))
    (some fun event => diagnostics.modify (·.push event))
  pure (response, ← progress.get, ← diagnostics.get)

/-- Run one broker case in an owned project with a real Lean worker and no daemon transport. -/
def withWorkerRuntime (stem : String) (prepare : System.FilePath → IO Unit)
    (check : System.FilePath → ServerRuntime → IO α) : IO α :=
  BeamTest.Broker.TestUtil.withScratchProject stem fun root => do
    IO.FS.createDirAll root
    prepare root
    unless ← (root / "lakefile.toml").pathExists do
      IO.FS.writeFile (root / "lakefile.toml")
        "name = \"WorkerTest\"\n[[lean_lib]]\nname = \"WorkerTest\"\n"
    let description ← runtimeDescription root
    let server ← ServerRuntime.create (BrokerConfig.ofRuntime root description) workspaceId
    BeamTest.Broker.TestUtil.withFixtureCleanup (check root server) server.close

end BeamTest.Broker.WorkerFixture
