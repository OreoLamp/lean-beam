/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import Lean
import Beam.Broker.BackendProcess
import Beam.Broker.Transport
import Beam.ProcessJob
import BeamTest.Broker.ClientUtil
import BeamTest.Broker.FixtureUtil
import BeamTest.TestHarness

/-! Own standalone daemon fixture startup and process observation for broker tests. -/
namespace BeamTest.Broker.TestUtil

abbrev nullBrokerStdio : IO.Process.StdioConfig where
  stdin := .null
  stdout := .null
  stderr := .null

def daemonExe : IO System.FilePath := do
  pure <| (← IO.appPath).parent.getD (System.FilePath.mk ".") / (if System.Platform.isWindows then "beam-daemon-fixture.exe" else "beam-daemon-fixture")

def spawnLeanBrokerWithPlugin
    (portFile root leanPlugin : System.FilePath)
    (leanCmd : String := "lean")
    (identity? : Option Beam.Broker.DaemonIdentity := none)
    (stdio : IO.Process.StdioConfig := nullBrokerStdio)
    (env : Array (String × Option String) := #[])
    (extraArgs : Array String := #[]) : IO (IO.Process.Child stdio) := do
  IO.Process.spawn {
    toStdioConfig := stdio
    cmd := (← daemonExe).toString
    args := #[
      "--port", "0",
      "--bound-port-file", portFile.toString,
      "--root", root.toString,
      "--workspace-id", testWorkspaceId,
      "--lean-cmd", leanCmd,
      "--lean-plugin", leanPlugin.toString
    ] ++ extraArgs ++ match identity? with
      | some identity => #[
          "--daemon-id", identity.daemonId,
          "--config-hash", identity.configHash
        ]
      | none => #[]
    env
    setsid := true
  }

def spawnLeanBroker
    (portFile root : System.FilePath)
    (leanCmd : String := "lean")
    (identity? : Option Beam.Broker.DaemonIdentity := none)
    (stdio : IO.Process.StdioConfig := nullBrokerStdio) : IO (IO.Process.Child stdio) := do
  spawnLeanBrokerWithPlugin portFile root (← BeamTest.TestHarness.pluginPath) leanCmd identity? stdio

def adoptLeanBroker {stdio : IO.Process.StdioConfig}
    (child : IO.Process.Child stdio) : BaseIO Beam.Broker.BackendProcess :=
  Beam.Broker.BackendProcess.create child.pid child.tryWait
    (Beam.ProcessJob.Internal.requestTermination child)

/-- The fixture publishes the actual port atomically after acquiring its listener. -/
def waitForBoundBroker (portFile : System.FilePath) (broker : Beam.Broker.BackendProcess)
    (timeoutMs : Nat := 5000) : IO Beam.Broker.Endpoint := do
  let deadline := (← IO.monoMsNow) + timeoutMs
  let rec awaitPort : Nat → IO Beam.Broker.Endpoint := fun attempts => do
    if ← portFile.pathExists then
      let text ← IO.FS.readFile portFile
      let port := text.trimAscii.toString.toNat?.getD 0
      unless port > 0 && port < UInt16.size do
        throw <| IO.userError s!"invalid bound port from Beam daemon {broker.pid}: {repr text}"
      return .tcp port.toUInt16
    match ← broker.observe with
    | some (.exited code) =>
        throw <| IO.userError s!"Beam daemon {broker.pid} exited with code {code} before publishing its bound port"
    | some (.waitFailed err) => throw err
    | none => pure ()
    let timedOut := IO.userError s!"timed out waiting for Beam daemon {broker.pid} to publish its bound port at {portFile}"
    match attempts with
    | 0 => throw timedOut
    | remaining + 1 =>
        if (← IO.monoMsNow) >= deadline then throw timedOut
        IO.sleep 10
        awaitPort remaining
  awaitPort ((timeoutMs + 9) / 10)

end BeamTest.Broker.TestUtil
