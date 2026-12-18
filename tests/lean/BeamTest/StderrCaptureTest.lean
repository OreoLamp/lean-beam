/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import BeamTest.Case
import BeamTest.Cli.Support

/-! `Beam.StderrCapture`: bounded capture, sink failure, synchronized disable, inherited pipes. -/

open Lean
open BeamTest.Assert (failureMessage require requireFailure requireJsonNull requireJsonString requireFieldAbsent)
open BeamTest.Fixture (symlink snapshot withScratchDir)
open BeamTest.Cli.Support

namespace BeamTest.StderrCaptureTest

@[beam_case inprocess "system.stderr-capture.sink-failure"]
private def checkStderrCaptureSurvivesSinkFailure : IO Unit := withScratchDir fun scratch => do
  let path := scratch / "stderr-capture.txt"
  let contents := String.ofList (List.replicate 20000 'x')
  try
    IO.FS.writeFile path contents
    IO.FS.withFile path .read fun source => do
      let sink : Beam.StderrSink := fun _ =>
        throw <| IO.userError "intentional stderr sink failure"
      let capture ← Beam.StderrCapture.start source 1024 (some sink)
      match ← capture.awaitCompletion with
      | .drained => pure ()
      | .sourceFailed err => throw err
      | .pipeStillOpen => throw <| IO.userError "stderr capture did not finish"
      let some failure ← capture.disableSinkAndAwaitCurrentWrite
        | throw <| IO.userError "stderr capture did not retain its sink failure"
      requireSubstring "stderr sink failure" "intentional stderr sink failure" failure.toString
      let tail ← capture.snapshot
      require "stderr capture should continue draining into its bounded tail after sink failure"
        (tail.length == 1024)
  finally
    if ← path.pathExists then
      IO.FS.removeFile path

private abbrev stderrDescendantStdio : IO.Process.StdioConfig where
  stdin := .null
  stdout := .null
  stderr := .piped

@[beam_case inprocess "system.stderr-capture.disable-synchronization"]
private def checkStderrSinkDisableIsSynchronized : IO Unit := withScratchDir fun scratch => do
  let path := scratch / "stderr-sink-sync.txt"
  let entered ← IO.mkRef false
  let release ← IO.mkRef false
  try
    IO.FS.writeFile path "stderr evidence"
    IO.FS.withFile path .read fun source => do
      let sink : Beam.StderrSink := fun _ => do
        entered.set true
        while !(← release.get) do
          IO.sleep 10
        pure true
      let capture ← Beam.StderrCapture.start source 1024 (some sink)
      let rec awaitSinkEntry : Nat → IO Bool
        | 0 => pure false
        | fuel + 1 => do
            if ← entered.get then
              pure true
            else
              IO.sleep 10
              awaitSinkEntry fuel
      require "stderr sink did not start its write" (← awaitSinkEntry 100)
      let disableTask ← Beam.dedicatedTask <|
        capture.disableSinkAndAwaitCurrentWrite
      IO.sleep 50
      require "disabling a stderr sink must await its current write"
        (!(← IO.hasFinished disableTask))
      release.set true
      match ← IO.wait disableTask with
      | .ok none => pure ()
      | .ok (some err) => throw err
      | .error err => throw err
      match ← capture.awaitCompletion with
      | .drained => pure ()
      | .sourceFailed err => throw err
      | .pipeStillOpen => throw <| IO.userError "synchronized stderr capture did not finish"
  finally
    release.set true
    if ← path.pathExists then
      IO.FS.removeFile path

/-- Capture does not wait for a stderr pipe that an exited process's descendant still holds. A descendant outlives its leader here only on POSIX: on Windows, Lean's process runtime ends a
process's children with it, and `setsid` has no effect. -/
@[beam_case inprocess "system.stderr-capture.inherited-pipe" on posix]
private def checkStderrCaptureDoesNotJoinInheritedPipe : IO Unit := withScratchDir fun scratch => do
  let release := scratch / "release"
  -- The descendant leaves this case's session, so it bounds its own life: it exits on release,
  -- when the scratch directory goes, or after 30 s if the runner was killed.
  let proc ← BeamTest.Fixture.spawn (← BeamTest.Fixture.Program.peer) (stdio := stderrDescendantStdio)
    (setsid := true) #["spawn", "await", release.toString, "30000"]
  let capture ← Beam.StderrCapture.start proc.stderr 1024
  -- Release the descendant on every path, so it never outlives the case.
  BeamTest.Fixture.withFixtureCleanup (cleanup := IO.FS.writeFile release "") do
    discard <| proc.wait
    let started ← IO.monoNanosNow
    match ← capture.awaitCompletion 50 with
    | .pipeStillOpen => pure ()
    | .drained | .sourceFailed _ =>
        throw <| IO.userError
          s!"an inherited stderr pipe should remain unreaped before its writer exits; stderr: {← capture.snapshot}"
    let elapsedMs := ((← IO.monoNanosNow) - started) / 1000000
    require "stderr finalization must remain bounded while a descendant owns the pipe"
      (elapsedMs < 500)
    IO.FS.writeFile release ""
    match ← capture.awaitCompletion 2000 with
    | .drained => pure ()
    | .sourceFailed err => throw err
    | .pipeStillOpen =>
        throw <| IO.userError "stderr capture did not drain after the descendant exited"

end BeamTest.StderrCaptureTest
