/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import BeamTest.Fixture
import Beam.Broker.Server
import Beam

namespace BeamTest.Broker.FixtureChild

open Beam.Broker
open BeamTest.Fixture (waitForPath)

/-- Shutdown behavior for a child fixture observed through a broker session. -/
inductive ShutdownBehavior where
  | exit
  | stall
  deriving BEq

/-- Bound for a real fixture child to exit, on its own or when killed. No passing case waits it out, so
it allows for a loaded host: Windows can take well over 25 ms to show even a killed process as gone. -/
def fixtureExitTimeoutMs : Nat := 10000

/-- Reap an owned fixture if it is still running, without waiting indefinitely or re-signalling it. -/
def cleanupFixtureChild
    (process : BackendProcess) : IO Unit := do
  match ← process.terminate fixtureExitTimeoutMs with
  | .exited _ => pure ()
  | .unconfirmed (some err) _ => throw err
  | .unconfirmed none signalError? =>
      throw <| IO.userError <|
        "owned fixture child did not exit within its cleanup bound" ++
          (signalError?.map (fun error => s!": {error}")).getD ""

/-- Own one `beam-test-peer` child running `steps`, with the broker's piped stdio.
`exitConfirmed?` is set when the owner's own wait first returns the child's exit, so a check can
tell whether cleanup confirmed settlement before it returned without observing (and reaping) the
child itself. -/
def withFixtureChild
    (steps : Array String)
    (act : IO.Process.Child brokerStdio → BackendProcess → IO α)
    (exitConfirmed? : Option (IO.Ref Bool) := none) : IO α := do
  let child ← BeamTest.Fixture.spawn (← BeamTest.Fixture.Program.peer) steps brokerStdio
  let tryWait := do
    let status? ← child.tryWait
    if status?.isSome then
      if let some confirmed := exitConfirmed? then confirmed.set true
    pure status?
  let process ← BackendProcess.create (Beam.processChildPid child) tryWait child.kill
  BeamTest.Fixture.withFixtureCleanup (act child process) (cleanupFixtureChild process)

/-- A session whose backend is a real child. `shutdownTimeoutMs` bounds every step of its shutdown, so
shorten it only for a case that waits a step out. -/
def withShutdownObservedSession
    (workspaceId : WorkspaceId)
    (root sentinel : System.FilePath)
    (behavior : ShutdownBehavior)
    (act : Session → IO α)
    (exitConfirmed? : Option (IO.Ref Bool) := none)
    (shutdownTimeoutMs : Nat := fixtureExitTimeoutMs) : IO α :=
  -- A stalled child ignores SIGTERM, so only the owner's escalation ends it.
  let stall := match behavior with | .exit => #[] | .stall => #["ignore-sigterm"]
  let readyPath := s!"{sentinel}.\{pid}.ready"
  let afterShutdown := match behavior with | .exit => #[] | .stall => #["hang"]
  withFixtureChild (exitConfirmed? := exitConfirmed?)
      (stall ++ #["write", readyPath, "", "read-line", "append", sentinel.toString, workspaceId ++ "\n"] ++
        afterShutdown) fun child proc => do
    let readyPath := System.FilePath.mk s!"{sentinel}.{proc.pid}.ready"
    unless ← waitForPath readyPath do
      throw <| IO.userError s!"shutdown-observed fixture child for {workspaceId} did not become ready"
    IO.FS.removeFile readyPath
    let pending ← PendingRequestStore.create
    let stderrCapture ← startBackendStderrCapture child.stderr
    act {
      workspaceId
      workspaceGeneration := 1
      root
      epoch := 1
      sessionToken := s!"shutdown-observed-{workspaceId}"
      proc
      stdin := IO.FS.Stream.ofHandle child.stdin
      stdout := IO.FS.Stream.ofHandle child.stdout
      stderrCapture
      pending
      shutdownTimeoutMs
    }

end BeamTest.Broker.FixtureChild
