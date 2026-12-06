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

private structure ProcessInfo where
  pid : Nat
  ppid : Nat
  state : String
  cmd : String

private def isZombie (proc : ProcessInfo) : Bool :=
  proc.state.contains "Z"

private def listProcesses : IO (Array ProcessInfo) := do
  let out ← IO.Process.output {
    cmd := "ps"
    args := #["-eo", "pid=,ppid=,state=,args="]
  }
  if out.exitCode != 0 then
    throw <| IO.userError s!"failed to list processes\n{out.stderr}"
  let mut procs := #[]
  for rawLine in out.stdout.split (· == '\n') do
    let parts : List String :=
      (rawLine.trimAscii.toString.split (· == ' ') |>.filterMap fun part =>
        let part := part.trimAscii.toString
        if part.isEmpty then none else some part).toList
    match parts with
    | pidText :: ppidText :: stateText :: cmdParts =>
        match pidText.toNat?, ppidText.toNat? with
        | some pid, some ppid =>
            procs := procs.push {
              pid
              ppid
              state := stateText
              cmd := String.intercalate " " cmdParts
            }
        | _, _ =>
            pure ()
    | _ =>
        pure ()
  pure procs

private def requireUniquePid (label : String) (candidates : Array ProcessInfo) : IO Nat := do
  match candidates.toList with
  | [proc] =>
      pure proc.pid
  | [] =>
      throw <| IO.userError s!"expected one {label} process, found none"
  | _ =>
      throw <| IO.userError s!"expected one {label} process, found {candidates.size}"

private partial def waitForPidGone (pid : Nat) (tries : Nat := 40) : IO Unit := do
  if tries == 0 then
    throw <| IO.userError s!"timed out waiting for pid {pid} to exit"
  let procs ← listProcesses
  if procs.any (fun proc => proc.pid == pid && !isZombie proc) then
    IO.sleep 100
    waitForPidGone pid (tries - 1)
  else
    pure ()

def killLeanServerForBroker (brokerPid : UInt32) : IO Unit := do
  let procs ← listProcesses
  let serverPid ← requireUniquePid "Lean server" <| procs.filter fun proc =>
    proc.ppid == brokerPid.toNat && proc.cmd.contains "--server"
  let out ← IO.Process.output {
    cmd := "kill"
    args := #["-9", toString serverPid]
  }
  if out.exitCode != 0 then
    throw <| IO.userError s!"failed to kill Lean server pid {serverPid}\n{out.stderr}"
  waitForPidGone serverPid

def spawnLeanBrokerWithPlugin
    (portFile root leanPlugin : System.FilePath)
    (leanCmd : String := "lean")
    (identity? : Option Beam.Broker.DaemonIdentity := none)
    (stdio : IO.Process.StdioConfig := nullBrokerStdio)
    (env : Array (String × Option String) := #[]) : IO (IO.Process.Child stdio) := do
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
    ] ++ match identity? with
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

def cleanupLeanBroker (broker : Beam.Broker.BackendProcess) : IO Unit := do
  match ← broker.terminate 5000 with
  | .exited _ => pure ()
  | .unconfirmed waitError? signalError? =>
      let details := (waitError?.toList ++ signalError?.toList).map (fun err => s!": {err}")
      throw <| IO.userError s!"could not confirm exit of Beam daemon {broker.pid}{String.join details}"

def withLeanBroker (root : System.FilePath)
    (act : Beam.Broker.Endpoint → Beam.Broker.BackendProcess → IO α)
    (leanCmd : String := "lean") (plugin? : Option System.FilePath := none) :
    IO α := withScratchDir fun scratch => do
  let plugin ← match plugin? with
    | some plugin => pure plugin
    | none => BeamTest.TestHarness.pluginPath
  let portFile := scratch / "bound-port"
  let child ← spawnLeanBrokerWithPlugin portFile root plugin leanCmd
  let broker ← adoptLeanBroker child
  withFixtureCleanup (do act (← waitForBoundBroker portFile broker) broker) (cleanupLeanBroker broker)

end BeamTest.Broker.TestUtil
