/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import Beam.LSP.Lib.NativeLib
import Beam.Path
import Beam.System
import BeamTest.Case
import Lean

/-! Scratch, fixture-process, and wait primitives shared by every Lean test suite. -/

namespace BeamTest.Fixture

open Lean

def repoRoot : IO System.FilePath := do
  IO.FS.realPath <| System.FilePath.mk "."

/-- The run's scratch root, from the engine's `--scratch`. Whoever passes it removes it, with
everything a case allocated or a killed case left behind. -/
initialize scratchRoot : IO.Ref (Option System.FilePath) ← IO.mkRef none

/-- The Lean SDK whose tools cases start, from the engine's `--sdk`: the one `beam-test` admitted
and built with. Unset outside the engine (a bench, or a test executable a runner step starts under
that SDK's `lake env`), where Elan's choice for the checkout applies. -/
initialize sdkRoot : IO.Ref (Option System.FilePath) ← IO.mkRef none

initialize scratchCounter : IO.Ref Nat ← IO.mkRef 0

/-- Return the check's outcome with cleanup issues added, so neither hides the other. The issues
are also reported to `cleanupIssues`, so a known bug's match sees them apart from the outcome. -/
def finishWithIssues (outcome : Except IO.Error α) (issues : Array String) : IO α := do
  if issues.isEmpty then
    IO.ofExcept outcome
  else
    cleanupIssues.modify (· ++ issues)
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

/-- Create an exclusive, canonical directory under the run's scratch root. Prefer
`withScratchDir`; only scratch shared by cases, such as a built template, is allocated here, and the
scratch root's owner removes it. -/
def createScratchDir : IO System.FilePath := do
  let some root ← scratchRoot.get
    | throw <| IO.userError "no scratch root: run non-pure cases through `beam-test-engine --scratch DIR`"
  let pid ← IO.Process.getPID
  repeat
    let n ← scratchCounter.modifyGet fun n => (n, n + 1)
    let dir := root / s!"case-{pid}-{n}"
    match ← (IO.FS.createDir dir).toBaseIO with
    | .ok () => return ← IO.FS.realPath dir
    | .error (.alreadyExists ..) => continue
    | .error error => throw error
  unreachable!

/-- For a test executable that is not `beam-test-engine` (a bench, or a fixture a pytest case
starts): a temporary scratch root for the duration of `act`, removed when it ends. -/
def withTemporaryScratchRoot (act : IO α) : IO α :=
  IO.FS.withTempDir fun dir => do
    scratchRoot.set (some (← IO.FS.realPath dir))
    act

/-- Remove the tree at `path` without following links. Lean's `IO.FS.removeDirAll` stops at a
Windows junction whose target is gone, which exact-leaf fixtures create; a junction is removed here
as the directory entry it is. -/
partial def removeTree (path : System.FilePath) : IO Unit := do
  match ← Beam.observeEntry path with
  | .absent => pure ()
  | .directory =>
      for entry in ← path.readDir do
        removeTree entry.path
      IO.FS.removeDir path
  | .junction => IO.FS.removeDir path
  | _ => IO.FS.removeFile path

/-- Run `check` in a fresh `createScratchDir` directory, then remove it. A cleanup failure is
reported with the check's failure, never instead of it. `check` must settle every process it
started before it returns. -/
def withScratchDir (check : System.FilePath → IO α) : IO α := do
  let allocated ← createScratchDir
  let outcome ← (check allocated).toBaseIO
  let issues ← match ← (removeTree allocated).toBaseIO with
    | .ok () => pure #[]
    | .error err => pure #[s!"scratch cleanup failed at {allocated}: {err}"]
  finishWithIssues outcome issues

/-- Run `check` with `<scratch>/<stem>`, which does not exist yet: `check` creates it, for example
by copying a fixture, or keeps it deliberately absent. The stem names the case in failures. -/
def withScratchProject (stem : String) (check : System.FilePath → IO α) : IO α :=
  withScratchDir fun scratch => check (scratch / stem)

private def besideEngine (name : String) : IO System.FilePath := do
  pure <| (← IO.appPath).parent.getD "." / Beam.executableName name

/-- A program a case may start. Each constructor checks that the running case declares what the
program reaches, so a case's level and needs cannot understate what it starts. -/
structure Program where
  private mk ::
  path : System.FilePath

/-- `beam-test-peer`, the scripted stand-in process (see `BeamTest.Peer`). It is a stand-in, not a
subject, so starting it leaves the case's level unchanged. -/
def Program.peer : IO Program :=
  Program.mk <$> besideEngine "beam-test-peer"

/-- A Lake-built fixture executable beside the running engine. Starting one makes the case
`process` level: the runner builds these only for such cases. -/
def Program.fixture (name : String) : IO Program := do
  requireReach s!"fixture executable `{name}`" .process
  Program.mk <$> besideEngine name

/-- `lean` or `lake` from the selected SDK (`sdkRoot`), which only `lean-worker` cases may rely on. -/
def Program.sdk (name : String) : IO Program := do
  requireReach s!"SDK tool `{name}`" .process #["lean-worker"]
  let root ← match ← sdkRoot.get with
    | some root => pure root
    | none =>
      -- From the checkout, so Elan selects its `lean-toolchain`.
      let prefix_ ← IO.Process.output { cmd := "lean", args := #["--print-prefix"], cwd := (← repoRoot).toString }
      unless prefix_.exitCode == 0 do
        throw <| IO.userError s!"cannot locate the selected Lean SDK: {prefix_.stderr}"
      pure <| System.FilePath.mk prefix_.stdout.trimAscii.toString
  pure ⟨root / "bin" / Beam.executableName name⟩

/-- A host tool the running case declares as a need of the same name, such as `bash` or `elan`. -/
def Program.host (name : String) : IO Program := do
  requireReach s!"host tool `{name}`" .multitoolchain #[name]
  pure ⟨name⟩

/-- A tool every Windows host has (`cmd`, `icacls`, `whoami`), for Windows-only fixture setup. -/
def Program.windows (name : String) : IO Program := do
  unless System.Platform.isWindows do
    throw <| IO.userError s!"`{name}` is a Windows fixture tool"
  unless #["cmd", "icacls", "whoami"].contains name do
    throw <| IO.userError s!"`{name}` is not a tool every Windows host has"
  pure ⟨name⟩

/-- Start `program`. Every process a Lean case starts goes through here or `output`. -/
def spawn (program : Program) (args : Array String := #[]) (stdio : IO.Process.StdioConfig := {})
    (cwd : Option System.FilePath := none) (env : Array (String × Option String) := #[])
    (setsid := false) : IO (IO.Process.Child stdio) :=
  IO.Process.spawn {
    toStdioConfig := stdio, cmd := program.path.toString, args, cwd := cwd.map (·.toString), env, setsid }

/-- Run `program` to completion, capturing its output. -/
def output (program : Program) (args : Array String := #[]) (cwd : Option System.FilePath := none)
    (env : Array (String × Option String) := #[]) : IO IO.Process.Output :=
  IO.Process.output { cmd := program.path.toString, args, cwd := cwd.map (·.toString), env }

/-- Run `program` and require success; return its stdout. -/
def run (program : Program) (args : Array String := #[]) (cwd : Option System.FilePath := none)
    (env : Array (String × Option String) := #[]) : IO String := do
  let out ← output program args cwd env
  unless out.exitCode == 0 do
    throw <| IO.userError s!"{program.path} {args} exited {out.exitCode}:\n{out.stdout}{out.stderr}"
  pure out.stdout

/-- A Lake-built fixture executable beside the running engine (see `Program.fixture`). -/
def fixtureExe (name : String) : IO System.FilePath :=
  Program.path <$> Program.fixture name

/-- The executable that launches a real Lean worker (`Runtime.Description.daemonBin`). -/
def workerLauncher : IO System.FilePath := do
  requireReach "a real Lean worker" .process #["lean-worker"]
  besideEngine "beam-daemon-fixture"

/-- The checkout's built Beam LSP plugin. Runners start every test from the repository root. -/
def pluginPath : IO System.FilePath := do
  requireReach "the Beam LSP plugin" .process #["lean-worker"]
  IO.FS.realPath <| Beam.LSP.Lib.pluginSharedLibPath (System.FilePath.mk ".lake/build/lib")

/-- The checkout's built `BeamPrivateSaveGate` plugin, which holds a worker's private artifacts at a
gate named by its child environment (`tests/lean/BeamPrivateSaveGate.lean`). -/
def saveGatePluginPath : IO System.FilePath := do
  requireReach "the private-save gate plugin" .process #["lean-worker"]
  IO.FS.realPath <| System.FilePath.mk ".lake/build/lib" / Lake.nameToSharedLib "beam_BeamPrivateSaveGate"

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

/-- What a symbolic link names. Windows needs it up front, because a dangling link or a loop has
no target to inspect; POSIX links have no kind. -/
inductive SymlinkKind where
  | file
  | dir

@[extern "lean_beam_test_symlink"]
private opaque symlinkNative (target link : @& String) (directory : Bool) : IO Unit

/-- Create a real symbolic link `link` naming `target` verbatim. Windows creates a real symbolic
link (it needs Developer Mode; declare the `symlinks` need), never a junction. -/
def symlink (target link : System.FilePath) (kind : SymlinkKind) : IO Unit :=
  symlinkNative target.toString link.toString (kind matches .dir)

/-- Create a Windows junction `link` to the directory `target`. Lean cannot, so this uses `cmd`. -/
def junction (target link : System.FilePath) : IO Unit := do
  -- `cmd` reparses its command line; a metacharacter in a path would make a different link.
  for path in [target, link] do
    if path.toString.toList.any (['&', '^', '%', '|', '<', '>', '!', '"', '\n', '\r'].contains ·) then
      throw <| IO.userError s!"refusing a junction path with `cmd` metacharacters: {path}"
  discard <| run (← Program.windows "cmd") #["/d", "/c", "mklink", "/J", link.toString, target.toString]

@[extern "lean_beam_test_hold_file"]
private opaque holdFileNative (path : @& String) (access sharing : UInt32) : IO USize

@[extern "lean_beam_test_release_file"]
private opaque releaseFileNative (handle : USize) : IO Unit

/-- Run `act` while another handle holds `path` open with exactly this `CreateFileW` access and
sharing. Windows only: declare the case `on windows`. -/
def withHeldFile (path : System.FilePath) (access sharing : UInt32) (act : IO α) : IO α := do
  let handle ← holdFileNative path.toString access sharing
  try act finally releaseFileNative handle

@[extern "lean_beam_test_fifo"]
private opaque fifoNative (path : @& String) : IO Unit

/-- Create a FIFO at `path`. POSIX only: declare the case `on posix`. -/
def fifo (path : System.FilePath) : IO Unit :=
  fifoNative path.toString

@[extern "lean_beam_test_mode_bits"]
private opaque modeBitsNative (path : @& String) : IO UInt32

/-- The POSIX permission bits of `path`, following links. POSIX only. -/
def modeBits (path : System.FilePath) : IO UInt32 :=
  modeBitsNative path.toString

@[extern "lean_beam_test_process_exists"]
private opaque processExistsNative (pid : UInt32) : IO Bool

/-- Whether a process `pid` exists, zombies included. POSIX only. -/
def processExists (pid : UInt32) : IO Bool :=
  processExistsNative pid

/-- A POSIX signal this process can send itself with `raiseSignal`. -/
inductive Signal where
  | hup | int | term

@[extern "lean_beam_test_raise_signal"]
private opaque raiseSignalNative (number : UInt32) : IO Unit

/-- Send this process `signal`. POSIX only. -/
def raiseSignal (signal : Signal) : IO Unit :=
  raiseSignalNative <| match signal with | .hup => 1 | .int => 2 | .term => 15

@[extern "lean_beam_test_lstat_identity"]
private opaque lstatIdentityNative (path : @& String) : IO String

/-- The non-following identity of `path`: device, inode, mode, owner and group. POSIX only. -/
structure PosixIdentity where
  device : String
  inode : String
  mode : UInt32
  uid : UInt32
  gid : UInt32
  deriving BEq, Repr

/-- `path`'s identity without following a final link. POSIX only. -/
def lstatIdentity (path : System.FilePath) : IO PosixIdentity := do
  match (← lstatIdentityNative path.toString).splitOn ":" with
  | [device, inode, mode, uid, gid] =>
    let number := fun (field : String) => field.toNat?.getD 0 |>.toUInt32
    pure { device, inode, mode := number mode, uid := number uid, gid := number gid }
  | _ => throw <| IO.userError s!"malformed identity of {path}"

@[extern "lean_beam_test_effective_uid"]
private opaque effectiveUidNative : IO UInt32

/-- This process's effective user ID. POSIX only. -/
def effectiveUid : IO UInt32 :=
  effectiveUidNative

/-- Set the POSIX permission bits of `path`, following links (for example `0o755`). -/
def setModeBits (path : System.FilePath) (bits : UInt32) : IO Unit :=
  IO.Prim.setAccessRights path bits

/-- Copy the plain tree `src` into `dest`, keeping execute bits on POSIX. Names in `exclude` are
skipped at every depth. A link or special file fails the copy: fixture trees hold neither. -/
partial def copyTree (src dest : System.FilePath) (exclude : Array String := #[]) : IO Unit := do
  IO.FS.createDirAll dest
  for entry in ← src.readDir do
    if exclude.contains entry.fileName then continue
    let target := dest / entry.fileName
    match ← Beam.observeEntry entry.path with
    | .directory => copyTree entry.path target exclude
    | .file =>
        IO.FS.writeBinFile target (← IO.FS.readBinFile entry.path)
        unless System.Platform.isWindows do setModeBits target (← modeBits entry.path)
    | kind => throw <| IO.userError s!"copyTree: {entry.path} is {repr kind}, not a plain file or directory"

/-- Copy the `save_olean_project` fixture into `dest`, without the runtime caches a local wrapper
or install test may leave in the source fixture. -/
def copySaveProjectFixture (dest : System.FilePath) : IO Unit := do
  copyTree ((← repoRoot) / "tests" / "save_olean_project") dest (exclude := #[".beam", ".lake"])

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
