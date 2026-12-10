/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import Beam.LSP.Lib.NativeLib
import Beam.System
import BeamTest.Case
import Lean

/-! Scratch, fixture-process, and wait primitives shared by every Lean test suite. -/

namespace BeamTest.Fixture

open Lean

def repoRoot : IO System.FilePath := do
  IO.FS.realPath <| System.FilePath.mk "."

/-- Return the check's outcome with cleanup issues added, so neither hides the other. -/
def finishWithIssues (outcome : Except IO.Error α) (issues : Array String) : IO α := do
  if issues.isEmpty then
    IO.ofExcept outcome
  else
    let failures := match outcome with
      | .ok _ => issues
      | .error err => #[err.toString] ++ issues
    throw <| IO.userError (String.intercalate "\n" failures.toList)

/-- Report a failed cleanup alongside the primary fixture error. -/
def withFixtureCleanup (check : IO α) (cleanup : IO Unit) : IO α := do
  let outcome ← check.toBaseIO
  let issues ← match ← cleanup.toBaseIO with
    | .ok () => pure #[]
    | .error err => pure #[err.toString]
  finishWithIssues outcome issues

/-- Create an exclusive, canonical directory under `TMPDIR`. Under the test runner `TMPDIR` lies
inside the runner's owned scratch, which removes whatever a killed test leaves. Prefer
`withScratchDir`; only scratch that outlives one bracket, such as a template shared by cases, is
allocated here and removed by its owner. -/
def createScratchDir : IO System.FilePath := do
  IO.FS.realPath (← IO.FS.createTempDir)

/-- Run `check` in a fresh `createScratchDir` directory, then remove it. A cleanup failure is
reported with the check's failure, never instead of it. `check` must settle every process it
started before it returns. -/
def withScratchDir (check : System.FilePath → IO α) : IO α := do
  let allocated ← createScratchDir
  let outcome ← (check allocated).toBaseIO
  let issues ← match ← (IO.FS.removeDirAll allocated).toBaseIO with
    | .ok () => pure #[]
    | .error err => pure #[s!"scratch cleanup failed at {allocated}: {err}"]
  finishWithIssues outcome issues

/-- Run `check` with `<scratch>/<stem>`, which does not exist yet: `check` creates it, for example
by copying a fixture, or keeps it deliberately absent. The stem names the case in failures. -/
def withScratchProject (stem : String) (check : System.FilePath → IO α) : IO α :=
  withScratchDir fun scratch => check (scratch / stem)

private def besideEngine (name : String) : IO System.FilePath := do
  let file := if System.Platform.isWindows then name ++ ".exe" else name
  pure <| (← IO.appPath).parent.getD "." / file

/-- A Lake-built fixture executable beside the running engine. Starting one makes the case
`process` level: the runner builds these only for such cases. -/
def fixtureExe (name : String) : IO System.FilePath := do
  requireReach s!"fixture executable `{name}`" .process
  besideEngine name

/-- The executable that launches a real Lean worker (`Runtime.Description.daemonBin`). -/
def workerLauncher : IO System.FilePath := do
  requireReach "a real Lean worker" .process #["lean-worker"]
  besideEngine "beam-daemon-fixture"

/-- The checkout's built Beam LSP plugin. Runners start every test from the repository root. -/
def pluginPath : IO System.FilePath := do
  requireReach "the Beam LSP plugin" .process #["lean-worker"]
  IO.FS.realPath <| Beam.LSP.Lib.pluginSharedLibPath (System.FilePath.mk ".lake/build/lib")

/-- Run `unblock` after a timeout. Its failure is a note on the timeout, never a replacement. -/
private def unblockNotes (unblock : IO Unit) : IO (Array String) := do
  match ← unblock.toBaseIO with
  | .ok () => pure #[]
  | .error error => pure #[s!"unblocking failed: {error}"]

private def timedOut (message : String) (notes : Array String) : IO.Error :=
  IO.userError <| notes.foldl (fun message note => s!"{message}; {note}") message

/-- Wait for `signal`. On timeout run `unblock`, which releases what the case holds, then fail. -/
def awaitSignal (label : String) (signal : IO.Promise Unit) (unblock : IO Unit := pure ())
    (timeoutMs : Nat := 5000) : IO Unit := do
  let some (some ()) ← Beam.waitTaskWithTimeout signal.result? timeoutMs
    | throw <| timedOut s!"{label}: signal did not arrive" (← unblockNotes unblock)

/-- Return or rethrow `task`'s outcome. On timeout run `unblock` and give the task as long again
to settle, then fail, noting whether it is still running into later cases or failed meanwhile. -/
def awaitTask (label : String) (task : Task (Except IO.Error α)) (unblock : IO Unit := pure ())
    (timeoutMs : Nat := 5000) : IO α := do
  match ← Beam.waitTaskWithTimeout task timeoutMs with
  | some (.ok value) => pure value
  | some (.error error) => throw error
  | none =>
    let notes ← unblockNotes unblock
    let settled := match ← Beam.waitTaskWithTimeout task timeoutMs with
      | none => #["it is still running after unblocking"]
      | some (.error error) => #[s!"after unblocking it failed: {error}"]
      | some (.ok _) => #[]
    throw <| timedOut s!"{label}: task did not finish" (notes ++ settled)

/-- Poll every 10 ms until `path` exists; false once `timeoutMs` has passed. -/
def waitForPath (path : System.FilePath) (timeoutMs : Nat := 20000) : IO Bool := do
  let deadline := (← IO.monoMsNow) + timeoutMs
  repeat
    if ← path.pathExists then return true
    if (← IO.monoMsNow) >= deadline then return false
    IO.sleep 10
  pure false

/-- The JSON body of one complete LSP frame that a broker wrote to a fixture backend. -/
def parseLspFrame (label frame : String) : IO Json := do
  let header :: body@(_ :: _) := frame.splitOn "\r\n\r\n"
    | throw <| IO.userError s!"{label}: expected one complete LSP frame"
  -- Only the first separator ends the header; the body may contain the same bytes.
  let body := "\r\n\r\n".intercalate body
  let lengths := (header.splitOn "\r\n").filterMap fun line =>
    if line.startsWith "Content-Length: " then (line.drop 16).toString.toNat? else none
  unless lengths == [body.utf8ByteSize] do
    throw <| IO.userError
      s!"{label}: Content-Length {lengths} does not frame the {body.utf8ByteSize}-byte body"
  IO.ofExcept <| Json.parse body

/-- Write `text` at `root / relative`, creating its parent directories. -/
def writeFixtureFile (root : System.FilePath) (relative text : String) : IO Unit := do
  let path := root / relative
  if let some parent := path.parent then IO.FS.createDirAll parent
  IO.FS.writeFile path text

/-- Every entry under `root` with its kind and file bytes, without following links. -/
partial def snapshot (root : System.FilePath) : IO (Array (String × ByteArray)) := do
  let mut entries := #[]
  for entry in (← root.readDir).qsort (fun a b => a.fileName < b.fileName) do
    match ← Beam.observeEntry entry.path with
    | .directory => entries := (entries.push (entry.path.toString, ByteArray.empty)) ++ (← snapshot entry.path)
    | .file => entries := entries.push (entry.path.toString, ← IO.FS.readBinFile entry.path)
    | _ => entries := entries.push (entry.path.toString ++ " (link)", ByteArray.empty)
  pure entries

/-- Create a POSIX symbolic link `link` naming `target` verbatim. -/
def makeSymlink (target link : System.FilePath) : IO Unit := do
  let out ← IO.Process.output { cmd := "ln", args := #["-s", target.toString, link.toString] }
  unless out.exitCode == 0 do
    throw <| IO.userError s!"cannot link {link} to {target}: {out.stderr}"

def copySaveProjectFixture (dest : System.FilePath) : IO Unit := do
  let src := (← repoRoot) / "tests" / "save_olean_project"
  IO.FS.createDirAll dest
  let out ← IO.Process.output {
    cmd := "rsync"
    -- Local wrapper/install tests may leave an ignored runtime cache in this source fixture. It is
    -- neither fixture input nor safe to duplicate into every isolated broker test project.
    args := #["-a", "--exclude", ".beam/", "--exclude", ".lake/", s!"{src.toString}/", s!"{dest.toString}/"]
  }
  if out.exitCode != 0 then
    throw <| IO.userError s!"failed to copy save_olean_project fixture\n{out.stderr}"

def saveWarningFileText (marker : String) : String :=
  String.intercalate "\n" [
    "def bVal : Nat := 1",
    "",
    "set_option linter.unusedVariables true in",
    "theorem warnOnly (n : Nat) : True := by",
    "  trivial",
    "",
    marker
  ] ++ "\n"

def writeSaveWarningFile (root : System.FilePath) (marker : String) : IO Unit := do
  IO.FS.writeFile (root / "SaveSmoke" / "B.lean") (saveWarningFileText marker)

end BeamTest.Fixture
