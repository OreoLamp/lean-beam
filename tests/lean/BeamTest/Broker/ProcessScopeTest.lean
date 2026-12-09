/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import BeamTest.Case
import Beam.ProcessJob
import BeamTest.Fixture
import BeamTest.Assert

namespace BeamTest.Broker.ProcessScopeTest

/-- The sibling fixture executable built with `beam-fast-test`. -/
private def exitChild : IO System.FilePath :=
  BeamTest.Fixture.fixtureExe "beam-lake-helper-client-fixture"

private def awaitExited (scope : Beam.ProcessJob.Scope) : IO Unit := do
  let deadline := (← IO.monoMsNow) + 5000
  repeat
    match ← scope.poll with
    | .exited => return
    | .notChild => throw <| IO.userError "fixture lost its unreaped child"
    | .running =>
        if (← IO.monoMsNow) >= deadline then
          throw <| IO.userError "fixture child did not exit"
        IO.sleep 10

/-- Retained exit, lost ownership, and closed observation of a session-leader process scope.
Each child is `beam-lake-helper-client-fixture --process-job-exit`, which exits once told to; an exited
leader stays unreaped, so its remaining group may contain only zombies. -/
def run : IO Unit := do
  for _ in [:16] do
    let child ← IO.Process.spawn {
      cmd := (← exitChild).toString
      args := #["--process-job-exit"]
      stdin := .piped, stdout := .null, stderr := .null
      setsid := true
    }
    let completed ← Beam.ProcessJob.withChild child fun scope => do
      child.stdin.putStr "exit\n"
      child.stdin.flush
      awaitExited scope
      for _ in [:2] do
        unless (← scope.poll) == .exited do
          throw <| IO.userError "exit observation consumed the retained child identity"
      return scope
    discard <| IO.ofExcept completed.cleanup
    let scope ← IO.ofExcept completed.operation
    -- An escaped observation cannot touch the old PID after scope teardown.
    BeamTest.Assert.requireFailure "closed process scope still allowed observation"
      "process-job scope is closed" scope.poll
  if !System.Platform.isWindows then
    let child ← IO.Process.spawn {
      cmd := (← exitChild).toString, args := #["--process-job-exit"]
      stdin := .piped, stdout := .null, stderr := .null, setsid := true
    }
    let completed ← Beam.ProcessJob.withChild child fun scope => do
      child.stdin.putStr "exit\n"
      child.stdin.flush
      awaitExited scope
      discard <| child.wait -- Deliberately simulate an external reaper in this fixture only.
      for _ in [:2] do
        unless (← scope.poll) == .notChild do
          throw <| IO.userError "lost ownership was not retained by the process scope"
    discard <| IO.ofExcept completed.cleanup
    discard <| IO.ofExcept completed.operation
  let child ← IO.Process.spawn {
    cmd := (← exitChild).toString, args := #["--process-job-exit"]
    stdin := .piped, stdout := .null, stderr := .null, setsid := true
  }
  -- This child waits for permission forever unless exceptional teardown kills and waits for it.
  let completed ← Beam.ProcessJob.withChild child fun _ =>
    (throw <| IO.userError "fixture action failed" : IO Unit)
  discard <| IO.ofExcept completed.cleanup
  match completed.operation with
  | .error (.userError "fixture action failed") => pure ()
  | _ => throw <| IO.userError "process scope lost its action failure"

def runtimeCases : Array (Case (IO Unit)) := #[
  ⟨"system.process-scope.lifetimes", run⟩
]

end BeamTest.Broker.ProcessScopeTest
