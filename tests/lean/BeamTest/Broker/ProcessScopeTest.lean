/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import BeamTest.Case
import Beam.ProcessJob
import BeamTest.Fixture
import BeamTest.Assert
import Beam.Task

namespace BeamTest.Broker.ProcessScopeTest

open BeamTest.Assert (require)

/-- A session-leader peer running `steps`. -/
private def leader (steps : Array String) :
    IO (IO.Process.Child { stdin := .piped, stdout := .null, stderr := .null }) := do
  BeamTest.Fixture.spawn (← BeamTest.Fixture.Program.peer) steps
    (stdio := { stdin := .piped, stdout := .null, stderr := .null }) (setsid := true)

/-- A session-leader child that exits once told to on stdin. -/
private def exitChild : IO (IO.Process.Child { stdin := .piped, stdout := .null, stderr := .null }) :=
  leader #["read-line"]

private def awaitExited (scope : Beam.ProcessJob.Scope) : IO Unit := do
  let deadline := (← IO.monoMsNow) + 5000
  repeat
    match ← scope.poll with
    | .exited => return
    | .notChild => throw <| IO.userError "fixture lost its retained child"
    | .running =>
        if (← IO.monoMsNow) >= deadline then
          throw <| IO.userError "fixture child did not exit"
        IO.sleep 10

/-- Retained exit, lost ownership, and closed observation of a session-leader process scope.
Each child is a peer that exits once told to. Before Lean's libuv runtime an exited leader stays
unreaped, so its remaining group may contain only zombies, and an outside reaper loses the scope its
child; that runtime reaps every child itself, so ownership cannot be lost to a reaper. -/
@[beam_case process "system.process-scope.lifetimes"]
def run : IO Unit := do
  for _ in [:16] do
    let child ← exitChild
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
  if !System.Platform.isWindows && !Beam.ProcessJob.runtimeReapsChildren then
    let child ← exitChild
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
  let child ← exitChild
  -- This child waits for permission forever unless exceptional teardown kills and waits for it.
  let completed ← Beam.ProcessJob.withChild child fun _ =>
    (throw <| IO.userError "fixture action failed" : IO Unit)
  discard <| IO.ofExcept completed.cleanup
  match completed.operation with
  | .error (.userError "fixture action failed") => pure ()
  | _ => throw <| IO.userError "process scope lost its action failure"

/-- Closing a scope ends the leader's whole tree: a descendant left behind by a leader that has
already exited is terminated with the scope. -/
@[beam_case process "system.process-scope.contains-descendants" on posix]
def containsDescendants : IO Unit := BeamTest.Fixture.withScratchDir fun scratch => do
  let pidFile := scratch / "descendant.pid"
  -- The descendant ends by itself after a minute, so a containment failure leaks nothing for long.
  let child ← leader #["spawn", "write", pidFile.toString, "{pid}", "sleep", "60000"]
  let completed ← Beam.ProcessJob.withChild child fun scope => do
    unless ← BeamTest.Fixture.waitForPath pidFile 5000 do
      throw <| IO.userError "the descendant did not report its PID"
    awaitExited scope
    let some pid := (← IO.FS.readFile pidFile).toNat? | throw <| IO.userError "unreadable descendant PID"
    pure pid.toUInt32
  discard <| IO.ofExcept completed.cleanup
  let pid ← IO.ofExcept completed.operation
  let deadline := (← IO.monoMsNow) + 5000
  while ← BeamTest.Fixture.processExists pid do
    if (← IO.monoMsNow) >= deadline then
      throw <| IO.userError s!"descendant {pid} outlived its closed process scope"
    IO.sleep 10

private def requireIOError (label : String) (result : Except IO.Error α)
    (message : String) : IO Unit := do
  match result with
  | .error (.userError actual) => BeamTest.Assert.require label (actual == message)
  | _ => throw <| IO.userError s!"{label}: missing original IO error"

/-- A scope runs its operation once and finalizes once, retaining both outcomes; a failed
assignment admits no operation and collects once. -/
@[beam_case inprocess "system.process-scope.outcomes"]
private def checkScopeOutcomes : IO Unit := do
  for operationFails in [false, true] do
    for cleanupFails in [false, true] do
      let actions ← IO.mkRef (0 : Nat)
      let cleanups ← IO.mkRef (0 : Nat)
      let result ← Beam.ProcessJob.Internal.runScope
        (pure { observe := pure .running, finalize := fun retained => do
          require "cleanup receives retained ownership" retained
          cleanups.modify (· + 1)
          if cleanupFails then throw <| IO.userError "job cleanup"
        }) (pure ()) fun _ => do
          actions.modify (· + 1)
          if operationFails then throw <| IO.userError "operation"
          pure 7
      require "operation runs once" ((← actions.get) == 1)
      require "scope finalizes once" ((← cleanups.get) == 1)
      if operationFails then requireIOError "operation retained" result.operation "operation"
      else require "operation success retained" (match result.operation with | .ok 7 => true | _ => false)
      if cleanupFails then requireIOError "cleanup retained" result.cleanup "job cleanup"
      else discard <| IO.ofExcept result.cleanup
  let actions ← IO.mkRef (0 : Nat)
  let collections ← IO.mkRef (0 : Nat)
  let result ← Beam.ProcessJob.Internal.runScope
    (throw <| IO.userError "assignment")
    (do collections.modify (· + 1); throw <| IO.userError "unassigned cleanup")
    (fun _ => do actions.modify (· + 1); pure ())
  requireIOError "assignment is not replaced by cleanup" result.operation "assignment"
  requireIOError "failed-assignment cleanup retained" result.cleanup "unassigned cleanup"
  require "failed assignment never admits action" ((← actions.get) == 0)
  require "failed assignment collects once" ((← collections.get) == 1)

/-- Lost ownership is observed once, retained, and never claimed by cleanup. -/
@[beam_case inprocess "system.process-scope.lost-ownership"]
private def checkLostOwnership : IO Unit := do
  let observations ← IO.mkRef (0 : Nat)
  let retained? ← IO.mkRef (none : Option Bool)
  let result ← Beam.ProcessJob.Internal.runScope
    (pure {
      observe := do observations.modify (· + 1); pure .notChild
      finalize := fun retained => retained?.set (some retained)
    }) (throw <| IO.userError "unexpected unassigned cleanup") fun scope => do
      require "first poll records ownership loss" ((← scope.poll) == .notChild)
      require "subsequent polls retain ownership loss" ((← scope.poll) == .notChild)
      pure scope
  discard <| IO.ofExcept result.cleanup
  let scope ← IO.ofExcept result.operation
  require "lost ownership avoids another native observation" ((← observations.get) == 1)
  require "cleanup cannot claim lost ownership" ((← retained?.get) == some false)
  requireIOError "lost scope still closes" (← scope.poll.toBaseIO) "process-job scope is closed"

/-- The current policy serializes observation behind final collection. This test deliberately
holds cleanup; its short observation window is a fixture gate, not a production deadline. -/
@[beam_case inprocess "system.process-scope.closing"]
private def checkClosingScope : IO Unit := do
  let ready ← IO.Promise.new (α := Option Beam.ProcessJob.Scope)
  let entered ← IO.Promise.new
  let release ← IO.Promise.new
  let attempted ← IO.Promise.new
  let released ← IO.mkRef false
  let releaseOnce : IO Unit := do
    unless ← released.get do
      released.set true
      release.resolve ()
  let observations ← IO.mkRef (0 : Nat)
  let collections ← IO.mkRef (0 : Nat)
  let observer? ← IO.mkRef (none : Option (Task (Except IO.Error Beam.ProcessJob.State)))
  let owner ← Beam.dedicatedTask do
    let result ← Beam.ProcessJob.Internal.runScope
      (pure {
        observe := do observations.modify (· + 1); pure .running
        finalize := fun retained => do
          require "closing scope still owns collection" retained
          collections.modify (· + 1)
          entered.resolve ()
          discard <| IO.wait release.result?
          throw <| IO.userError "collection failure"
      }) (pure ()) fun scope => do
        ready.resolve (some scope)
        pure 7
    pure result
  try
    let some (some scope) ← IO.wait ready.result? | throw <| IO.userError "scope was not admitted"
    discard <| IO.wait entered.result?
    let observer ← Beam.dedicatedTask do
      attempted.resolve ()
      scope.poll
    observer?.set (some observer)
    discard <| IO.wait attempted.result?
    require "poll waits while final collection holds the mutex"
      (← Beam.waitTaskWithTimeout observer 25).isNone
    require "closing poll never enters native observation" ((← observations.get) == 0)
    releaseOnce
    let result ← IO.ofExcept (← IO.wait owner)
    requireIOError "collection failure survives scope exit" result.cleanup "collection failure"
    require "operation survives failed collection" (match result.operation with | .ok 7 => true | _ => false)
    requireIOError "blocked poll observes closed scope" (← IO.wait observer) "process-job scope is closed"
    requireIOError "failed cleanup never reopens the scope" (← scope.poll.toBaseIO) "process-job scope is closed"
    require "final collection executes once" ((← collections.get) == 1)
    require "no observation after closure" ((← observations.get) == 0)
  finally
    releaseOnce
    discard <| IO.wait owner
    if let some observer ← observer?.get then discard <| IO.wait observer

end BeamTest.Broker.ProcessScopeTest
