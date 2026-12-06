/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import Beam.Cli.Prune
import BeamTest.Broker.JsonAssert

open Lean

namespace BeamTest.Installation.PruneLockTest

open BeamTest.Broker.JsonAssert

-- Keep fault cases fixture-only and type checked without exporting lock internals.
local macro "prunePrivate% " name:ident : term =>
  pure <| mkIdent (mkPrivateNameCore `Beam.Cli.Prune name.getId)

private abbrev LockFailure := prunePrivate% Beam.Cli.InstallLockFailure

private def withLock (path : System.FilePath) (act : IO α) :=
  ((prunePrivate% Beam.Cli.withInstallLockTimeout) path 0 act).toBaseIO

private def renderFailure (failure : LockFailure) : IO.Error :=
  (prunePrivate% Beam.Cli.InstallLockFailure.toIOError) failure

private def injectedError : IO.Error :=
  .permissionDenied (some "initialization-marker") 13 "injected initialization failure"

private def requireInjected (error : IO.Error) : IO Unit := do
  match error with
  | .permissionDenied (some "initialization-marker") code "injected initialization failure" =>
      require "the original OS error code changed" (code == 13)
  | _ => throw <| IO.userError "the original typed initialization error was lost"

private def failed (result : Except LockFailure α) : IO LockFailure :=
  match result with
  | .error failure => pure failure
  | .ok _ => throw <| IO.userError "lock operation unexpectedly succeeded"

private def requireReleased (lockDir : System.FilePath) : IO Unit := do
  require "owned lock was not removed" (!(← lockDir.pathExists))
  match ← withLock lockDir (pure 73) with
  | .ok value => require "reacquisition lost the action result" (value == 73)
  | .error _ => throw <| IO.userError "owned lock could not be reacquired immediately"
  require "reacquisition left its owned lock behind" (!(← lockDir.pathExists))

private def successful (root : System.FilePath) : IO Unit := do
  let lockDir := root / "successful"
  let result ← withLock lockDir do
    require "action did not own a directory" (← lockDir.isDir)
    require "PID initialization ran outside the protected action" (!(← (lockDir / "pid").pathExists))
    IO.FS.writeFile (lockDir / "pid") "fixture-owner\n"
    pure 42
  match result with
  | .ok value => require "successful action result changed" (value == 42)
  | .error _ => throw <| IO.userError "successful owned lock reported failure"
  requireReleased lockDir

private def initializationFailure (root : System.FilePath) (partialPid : Bool) : IO Unit := do
  let lockDir := root / if partialPid then "partial-pid" else "before-pid"
  let tailRan ← IO.mkRef false
  let failure ← failed (← withLock lockDir do
    require "initialization started before cleanup protection" (!(← (lockDir / "pid").pathExists))
    if partialPid then IO.FS.writeFile (lockDir / "pid") "partial"
    let initializePid : IO Unit := throw injectedError
    initializePid
    tailRan.set true)
  match failure with
  | (prunePrivate% Beam.Cli.InstallLockFailure.ioError) error => requireInjected error
  | (prunePrivate% Beam.Cli.InstallLockFailure.operationAndCleanup) _ _ =>
      throw <| IO.userError "normal initialization cleanup failed"
  requireInjected (renderFailure failure)
  require "action continued after initialization failed" (!(← tailRan.get))
  requireReleased lockDir

private def contention (root : System.FilePath) : IO Unit := do
  let lockDir := root / "another-owner"
  IO.FS.createDir lockDir
  let sentinel := "another owner's PID bytes; never interpret or signal\n"
  IO.FS.writeFile (lockDir / "pid") sentinel
  let ran ← IO.mkRef false
  let failure ← failed (← withLock lockDir (ran.set true))
  match failure with
  | (prunePrivate% Beam.Cli.InstallLockFailure.ioError) (.userError _) => pure ()
  | _ => throw <| IO.userError "contention did not retain its acquisition error"
  require "contending action ran without owning the lock" (!(← ran.get))
  require "contender changed another owner's PID" ((← IO.FS.readFile (lockDir / "pid")) == sentinel)
  require "contender removed another owner's directory" (← lockDir.isDir)

private def acquisitionFailure (root : System.FilePath) : IO Unit := do
  let lockDir := root / "missing-parent/lock"
  let ran ← IO.mkRef false
  let failure ← failed (← withLock lockDir (ran.set true))
  match renderFailure failure with
  | .noFileOrDirectory .. => pure ()
  | _ => throw <| IO.userError "acquisition changed the original filesystem error type"
  require "action ran after acquisition failed" (!(← ran.get))
  require "failed acquisition created a lock" (!(← lockDir.pathExists))

private def cleanupFailure (root : System.FilePath) (failOperation : Bool) : IO Unit := do
  let lockDir := root / if failOperation then "both-failed" else "cleanup-failed"
  let failure ← failed (← withLock lockDir do
    IO.FS.writeFile (lockDir / "pid") "fixture-owner\n"
    IO.FS.writeFile (lockDir / "unexpected") "preserve these bytes"
    if failOperation then throw injectedError)
  match failOperation, failure with
  | true, (prunePrivate% Beam.Cli.InstallLockFailure.operationAndCleanup) operation cleanup =>
      requireInjected operation
      match renderFailure failure with
      | .userError message =>
          require "CLI diagnostic omitted the operation error" (message.contains operation.toString)
          require "CLI diagnostic omitted the cleanup error" (message.contains cleanup.toString)
      | _ => throw <| IO.userError "combined failure did not reach the CLI diagnostic edge"
  | false, (prunePrivate% Beam.Cli.InstallLockFailure.ioError) _ => pure ()
  | _, _ => throw <| IO.userError "cleanup failure lost one of its typed outcomes"
  require "cleanup recursively removed an unexpected file"
    ((← IO.FS.readFile (lockDir / "unexpected")) == "preserve these bytes")
  require "cleanup left its known PID file behind" (!(← (lockDir / "pid").pathExists))

end BeamTest.Installation.PruneLockTest

namespace BeamTest.Installation.PruneLockTest

def successfulCase : IO Unit := IO.FS.withTempDir successful

def initializationFailureWithoutPid : IO Unit := IO.FS.withTempDir fun root => initializationFailure root false

def initializationFailureWithPid : IO Unit := IO.FS.withTempDir fun root => initializationFailure root true

def contentionCase : IO Unit := IO.FS.withTempDir contention

def acquisitionFailureCase : IO Unit := IO.FS.withTempDir acquisitionFailure

def cleanupFailureOnly : IO Unit := IO.FS.withTempDir fun root => cleanupFailure root false

def combinedOperationAndCleanupFailure : IO Unit := IO.FS.withTempDir fun root => cleanupFailure root true

end BeamTest.Installation.PruneLockTest
