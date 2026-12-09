/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import BeamTest.Broker.FixtureUtil
import Beam.Broker.Server
import Beam

namespace BeamTest.Broker.FixtureChild

open Beam.Broker

/-- Shutdown behavior for a child fixture observed through a broker session. -/
inductive ShutdownBehavior where
  | exit
  | stall
  deriving BEq

/-- Wait a bounded number of polls for an owned fixture path to appear. -/
partial def waitForPath
    (path : System.FilePath)
    (tries : Nat := 200) : IO Bool := do
  if ← path.pathExists then
    pure true
  else if tries == 0 then
    pure false
  else
    IO.sleep 10
    waitForPath path (tries - 1)

/-- Reap an owned fixture if it is still running, without waiting indefinitely or re-signalling it. -/
def cleanupFixtureChild
    (process : BackendProcess) : IO Unit := do
  match ← process.terminate 1000 with
  | .exited _ => pure ()
  | .unconfirmed (some err) _ => throw err
  | .unconfirmed none signalError? =>
      throw <| IO.userError <|
        "owned fixture child did not exit within its cleanup bound" ++
          (signalError?.map (fun error => s!": {error}")).getD ""

/-- Own one fixture child. `exitConfirmed?` is set when the owner's own wait first returns the
child's exit, so a check can tell whether cleanup confirmed settlement before it returned without
observing (and reaping) the child itself. -/
def withFixtureChild
    (args : IO.Process.SpawnArgs)
    (act : IO.Process.Child args.toStdioConfig → BackendProcess → IO α)
    (exitConfirmed? : Option (IO.Ref Bool) := none) : IO α := do
  let child ← IO.Process.spawn args
  let tryWait := do
    let status? ← child.tryWait
    if status?.isSome then
      if let some confirmed := exitConfirmed? then confirmed.set true
    pure status?
  let process ← BackendProcess.create (Beam.processChildPid child) tryWait child.kill
  BeamTest.Broker.TestUtil.withFixtureCleanup (act child process) (cleanupFixtureChild process)

def withShutdownObservedSession
    (workspaceId : WorkspaceId)
    (root sentinel : System.FilePath)
    (behavior : ShutdownBehavior)
    (act : Session → IO α)
    (exitConfirmed? : Option (IO.Ref Bool) := none)
    (shutdownTimeoutMs : Nat := 25) : IO α :=
  withFixtureChild (exitConfirmed? := exitConfirmed?) {
    toStdioConfig := brokerStdio
    cmd := "python3"
    args := #[
      "-c",
      "import os, signal, sys, time\n" ++
      "if sys.argv[3] == 'stall': signal.signal(signal.SIGTERM, signal.SIG_IGN)\n" ++
      "ready = f'{sys.argv[1]}.{os.getpid()}.ready'\n" ++
      "open(ready + '.tmp', 'w').close()\n" ++
      "os.replace(ready + '.tmp', ready)\n" ++
      "sys.stdin.buffer.readline()\n" ++
      "with open(sys.argv[1], 'a') as stream:\n" ++
      " stream.write(sys.argv[2] + '\\n')\n" ++
      "if sys.argv[3] == 'stall':\n" ++
      " while True: time.sleep(1)\n",
      sentinel.toString,
      workspaceId,
      (match behavior with | .exit => "exit" | .stall => "stall")
    ]
  } fun child proc => do
    let readyPath := System.FilePath.mk s!"{sentinel}.{proc.pid}.ready"
    unless ← waitForPath readyPath do
      throw <| IO.userError s!"shutdown-observed fixture child for {workspaceId} did not become ready"
    try IO.FS.removeFile readyPath catch _ => pure ()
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
