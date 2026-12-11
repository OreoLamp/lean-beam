/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import Beam.Cli.Info
import BeamTest.Stdio
import BeamTest.Assert
import BeamTest.ExactLeafFixture

/-! Helpers shared by the CLI case modules. -/

open Lean
open BeamTest.Assert (failureMessage require requireFailure requireJsonNull requireJsonString requireFieldAbsent)
open BeamTest.Fixture (symlink snapshot withScratchDir)

namespace BeamTest.Cli.Support

export BeamTest.Stdio (Exit capture)

def requireSubstringPure (label needle haystack : String) : Except String Unit :=
  BeamTest.Assert.Pure.require s!"{label}: expected '{needle}' in '{haystack}'"
    (Beam.Cli.hasSubstring haystack needle)

def cliValue (action : Beam.Cli.CliM α) : IO α := do
  match ← action.run with
  | .ok value => pure value
  | .error failure => throw <| IO.userError s!"unexpected CLI failure: {failure.failure.error.code}: {failure.failure.error.message}"

def expectCliErrorMessage (label : String) (action : Beam.Cli.CliM α) : IO String := do
  match ← action.run with
  | .ok _ => throw <| IO.userError s!"{label}: expected CLI failure"
  | .error failure => pure <| failure.failure.error.message ++ failure.usage?.getD ""

def requireSubstring (label needle haystack : String) : IO Unit := do
  require s!"{label}: expected '{needle}' in '{haystack}'" (Beam.Cli.hasSubstring haystack needle)

def brokerTransportFailure (detail : String) : Beam.Broker.BrokerClientFailure :=
  { cause := .transport .receive (IO.userError detail) }

def ensureTestControlDir (root : System.FilePath) : IO System.FilePath := do
  let control ← Beam.Daemon.controlDir root
  Beam.ensurePrivateDir "test Beam session directory" control
  pure control

def sortedIncidentEntries (root : System.FilePath) : IO (Array IO.FS.DirEntry) := do
  let dir ← Beam.Daemon.daemonFailureIncidentDir root
  unless ← dir.pathExists do
    return #[]
  let entries ← dir.readDir
  pure <| (entries.filter (fun entry => entry.fileName.endsWith ".json")).qsort
    (fun a b => a.fileName < b.fileName)

def readSingleDaemonFailureIncidentJson (root : System.FilePath) : IO Json := do
  let incidentDir ← Beam.Daemon.daemonFailureIncidentDir root
  require "daemon failure should write incident directory" (← incidentDir.pathExists)
  let incidentEntries ← sortedIncidentEntries root
  require s!"expected one daemon failure incident, got {incidentEntries.size}" (incidentEntries.size == 1)
  let some incidentEntry := incidentEntries[0]?
    | throw <| IO.userError "expected one daemon failure incident entry"
  let incidentText ← IO.FS.readFile incidentEntry.path
  IO.ofExcept <| Json.parse incidentText

def withBrokerListener
    (act : Beam.Broker.Transport.Listener → Beam.Broker.Transport.Endpoint → IO α)
    (backlog : UInt32 := 2) : IO α := do
  let listener ← Beam.Broker.Transport.bindAndListen (.tcp 0) backlog
  try
    let endpoint ← Beam.Broker.Transport.listenerEndpoint listener
    act listener endpoint
  finally
    Beam.Broker.Transport.closeListener listener

def testDescriptor (root : System.FilePath) (port : UInt16 := 42424) :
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

def writeTestRegistryEntry
    (root : System.FilePath)
    (port : UInt16 := 42424) : IO Unit := do
  let registryPath ← Beam.Daemon.registryPath root
  discard <| ensureTestControlDir root
  IO.FS.writeFile registryPath ((toJson (testDescriptor root port)).pretty ++ "\n")

end BeamTest.Cli.Support
