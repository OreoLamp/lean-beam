/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import Beam.Cli.Prune
import BeamTest.Fixture
import BeamTest.Assert
import BeamTest.Case

open Lean

namespace BeamTest.Installation.PruneLockTest

open BeamTest.Assert

private abbrev LockFailure := Beam.Cli.Internal.InstallLockFailure

private def withLock (path : System.FilePath) (act : IO α) :=
  (Beam.Cli.Internal.withInstallLockTimeout path 0 act).toBaseIO

private def renderFailure (failure : LockFailure) : IO.Error :=
  Beam.Cli.Internal.InstallLockFailure.toIOError failure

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
  | Beam.Cli.Internal.InstallLockFailure.ioError error => requireInjected error
  | Beam.Cli.Internal.InstallLockFailure.operationAndCleanup _ _ =>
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
  | Beam.Cli.Internal.InstallLockFailure.ioError (.userError _) => pure ()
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
  | true, Beam.Cli.Internal.InstallLockFailure.operationAndCleanup operation cleanup =>
      requireInjected operation
      match renderFailure failure with
      | .userError message =>
          require "CLI diagnostic omitted the operation error" (message.contains operation.toString)
          require "CLI diagnostic omitted the cleanup error" (message.contains cleanup.toString)
      | _ => throw <| IO.userError "combined failure did not reach the CLI diagnostic edge"
  | false, Beam.Cli.Internal.InstallLockFailure.ioError _ => pure ()
  | _, _ => throw <| IO.userError "cleanup failure lost one of its typed outcomes"
  require "cleanup recursively removed an unexpected file"
    ((← IO.FS.readFile (lockDir / "unexpected")) == "preserve these bytes")
  require "cleanup left its known PID file behind" (!(← (lockDir / "pid").pathExists))


def successfulCase : IO Unit := BeamTest.Fixture.withScratchDir successful

def initializationFailureWithoutPid : IO Unit := BeamTest.Fixture.withScratchDir fun root => initializationFailure root false

def initializationFailureWithPid : IO Unit := BeamTest.Fixture.withScratchDir fun root => initializationFailure root true

def contentionCase : IO Unit := BeamTest.Fixture.withScratchDir contention

def acquisitionFailureCase : IO Unit := BeamTest.Fixture.withScratchDir acquisitionFailure

def cleanupFailureOnly : IO Unit := BeamTest.Fixture.withScratchDir fun root => cleanupFailure root false

def combinedOperationAndCleanupFailure : IO Unit := BeamTest.Fixture.withScratchDir fun root => cleanupFailure root true


def runtimeCases : Array (Case (IO Unit)) := #[
  ⟨"installation.prune-lock.successful-case", successfulCase⟩,
  ⟨"installation.prune-lock.initialization-failure-without-pid", initializationFailureWithoutPid⟩,
  ⟨"installation.prune-lock.initialization-failure-with-pid", initializationFailureWithPid⟩,
  ⟨"installation.prune-lock.contention-case", contentionCase⟩,
  ⟨"installation.prune-lock.acquisition-failure-case", acquisitionFailureCase⟩,
  ⟨"installation.prune-lock.cleanup-failure-only", cleanupFailureOnly⟩,
  ⟨"installation.prune-lock.combined-operation-and-cleanup-failure", combinedOperationAndCleanupFailure⟩
]

end BeamTest.Installation.PruneLockTest

/-! `runPrune` over scratch install trees: planning, refusal and lock timeout. -/

namespace BeamTest.Installation.PruneTest

open BeamTest.Assert BeamTest.Fixture Beam.Installation

private def currentPayload := String.ofList (List.replicate 64 'a')
private def oldPayload := String.ofList (List.replicate 64 'b')

private structure Install where
  root : System.FilePath
  current : System.FilePath
  old : System.FilePath

private def Install.versions (install : Install) : System.FilePath := install.root / "versions"

/-- A valid runtime record for `payload` at `path`. -/
def writeManifest (path : System.FilePath) (payload : String) (schema := installManifestSchemaVersion) :
    IO Unit := do
  let paths := #["libexec/beam-cli", "libexec/lean-beam-mcp", "runtimes/0/daemon", "runtimes/0/plugin", "LICENSE"]
  let manifest : InstallManifest := {
    schemaVersion := schema, payloadHash := payload, sourceCommit := none
    components := {
      frontends := { cli := paths[0]!, mcp := paths[1]!, compilerRevision := String.ofList (List.replicate 40 'a') }
      license := "LICENSE"
      targets := #[{
        lean := "/fixture/lean/bin/lean", daemon := paths[2]!, plugin := paths[3]!, toolchain := "fixture-toolchain"
        compilerRevision := String.ofList (List.replicate 40 'a'), leanVersion := "fixture-lean"
        lakeVersion := "fixture-lake" }] }
    artifacts := paths.map fun path => { source := path, destination := path, hash := String.ofList (List.replicate 64 '0') } }
  writeFixtureFile (path.parent.getD ".") (path.fileName.getD "manifest.json") ((Lean.toJson manifest).compress ++ "\n")

private def writeMarker (root : System.FilePath) (lines : List String) : IO Unit :=
  IO.FS.writeFile (root / ".lean-beam-install-root") (String.intercalate "\n" lines ++ "\n")

/-- An owned install root with a current and one old runtime. -/
private def withInstall (check : Install → IO Unit) : IO Unit := withScratchDir fun scratch => do
  let root := scratch / "install-root"
  let install : Install := { root, current := root / "versions" / currentPayload, old := root / "versions" / oldPayload }
  writeManifest (install.current / "manifest.json") currentPayload
  writeManifest (install.old / "manifest.json") oldPayload
  writeMarker root ["schema=1", "owner=lean-beam", s!"root={root}"]
  makeSymlink install.current (root / "current")
  check install

private def prune (home : System.FilePath) (args : List String) (lockTimeoutMs : Nat := 1000) :
    IO (String × Except String Unit) :=
  IO.FS.withIsolatedStreams do
    match ← (Beam.Cli.runPrune home args lockTimeoutMs).run.toBaseIO with
    | .ok (.ok ()) => pure (.ok ())
    | .ok (.error failure) => pure (.error s!"usage failure: {failure.failure.error.message}")
    | .error error => pure (.error error.toString)

private def refused (install : Install) (args : List String) (expected : String) : IO Unit := do
  let before ← snapshot install.root
  let (output, result) ← prune install.current args
  let .error message := result | throw <| IO.userError s!"prune {args} succeeded despite: {expected}"
  require s!"prune {args} was refused for the wrong reason: {message}" (message.startsWith expected)
  require s!"refused prune {args} printed a plan: {output}" (output.isEmpty)
  require s!"refused prune {args} changed the installation" ((← snapshot install.root) == before)

private def planLines (install : Install) (mode : String) (old : List System.FilePath) : List String :=
  [s!"Beam install prune ({mode})", s!"install root: {install.root}", s!"current runtime: {install.current}"] ++
    old.map (s!"old runtime: {·}") ++ [s!"old runtimes: {old.length}"]

/-- A dry run lists exactly the validated old generations and changes nothing. -/
def dryRun : IO Unit := withInstall fun install => do
  let before ← snapshot install.root
  let (output, result) ← prune install.current []
  IO.ofExcept <| result.mapError IO.userError
  require s!"dry run printed the wrong plan: {output}" (output.splitOn "\n" == planLines install "dry run" [install.old] ++
    ["restart active agents and MCP clients before applying this cleanup",
      "dry run only; rerun `lean-beam prune --apply` to remove these paths", ""])
  require "dry run changed the installation" ((← snapshot install.root) == before)

/-- Apply removes the old runtime and keeps the current one; a second plan is empty. -/
def apply : IO Unit := withInstall fun install => do
  let (output, result) ← prune install.current ["--apply"]
  IO.ofExcept <| result.mapError IO.userError
  require s!"apply printed the wrong report: {output}" (output.splitOn "\n" == planLines install "apply" [install.old] ++
    [s!"removed runtime: {install.old}", "removed runtimes: 1", ""])
  require "apply kept the old runtime" (!(← install.old.pathExists))
  require "apply removed the current runtime" (← (install.current / "manifest.json").pathExists)
  require "apply left its install lock" (!(← (install.root / ".install-lock").pathExists))
  let (output, _) ← prune install.current []
  require s!"a second plan was not empty: {output}" (output.splitOn "\n" == planLines install "dry run" [] ++ [""])

/-- A retained generation with an unsupported schema refuses the whole plan, sorted after a valid one. -/
def unsupportedSchema : IO Unit := do
  for schema in [2, 3] do
    withInstall fun install => do
      let runtime := install.versions / ("c" ++ String.ofList (List.replicate 62 '0') ++ toString schema)
      writeManifest (runtime / "manifest.json") (runtime.fileName.getD "") schema
      writeFixtureFile runtime "retained.txt" s!"retained schema {schema}\n"
      for args in [[], ["--apply"]] do
        refused install args s!"refusing to prune runtime with invalid manifest: {runtime / "manifest.json"}"
        let (_, result) ← prune install.current args
        let .error message := result | throw <| IO.userError "unsupported schema was admitted"
        for part in [s!"unsupported install manifest schemaVersion {schema}", s!"review runtime: {runtime}",
            "stop all its users", "rerun `lean-beam prune`", "unknown ownership"] do
          require s!"schema {schema} refusal omitted {part.quote}: {message}" (message.contains part)

/-- Entries Beam cannot prove it owns refuse the whole plan and remove nothing. -/
def unownedEntries : IO Unit := do
  let rows : List (String × (Install → IO Unit) × (Install → String)) := [
    ("unmarked", fun install => IO.FS.createDirAll (install.versions / "unmarked"),
      fun install => s!"refusing to prune unmarked runtime directory: {install.versions / "unmarked"}"),
    ("invalid schema", fun install => writeManifest (install.versions / "invalid-payload/manifest.json") "invalid-payload" 1,
      fun install => s!"refusing to prune runtime with invalid manifest: {install.versions / "invalid-payload/manifest.json"}"),
    ("linked manifest", fun install => do
        writeManifest (install.root.parent.get! / "manifest-target.json") "linked-manifest"
        IO.FS.createDirAll (install.versions / "linked-manifest")
        makeSymlink (install.root.parent.get! / "manifest-target.json") (install.versions / "linked-manifest/manifest.json"),
      fun install => s!"refusing to prune runtime with invalid manifest: {install.versions / "linked-manifest/manifest.json"}"),
    ("linked runtime", fun install => do
        writeManifest (install.root.parent.get! / "external-runtime/manifest.json") "external-runtime"
        makeSymlink (install.root.parent.get! / "external-runtime") (install.versions / "linked-payload"),
      fun install => s!"refusing to prune symlinked runtime path: {install.versions / "linked-payload"}"),
    ("file", fun install => IO.FS.writeFile (install.versions / "stray-file") "",
      fun install => s!"refusing to prune unexpected non-directory in versions root: {install.versions / "stray-file"}")]
  for (_, prepare, expected) in rows do
    withInstall fun install => do
      prepare install
      refused install ["--apply"] (expected install)

/-- A prune runs only from the current installed runtime; options are closed. -/
def context : IO Unit := withInstall fun install => do
  let uninstalled := install.root.parent.get! / "uninstalled-runtime"
  IO.FS.createDirAll uninstalled
  for (home, args, expected) in [
      (uninstalled, [], s!"prune is only available from an installed Beam runtime: {uninstalled}"),
      (install.old, [], s!"refusing to prune from a non-current Beam runtime: {install.old}"),
      (install.current, ["--unknown"], "usage failure: unknown prune option: --unknown"),
      (install.current, ["--apply", "--bundles"], "usage failure: unknown prune option: --bundles")] do
    let before ← snapshot install.root
    let (_, result) ← prune home args
    let .error message := result | throw <| IO.userError s!"prune {args} from {home} succeeded"
    require s!"prune {args} from {home} was refused for the wrong reason: {message}" (message.startsWith expected)
    require s!"refused prune {args} changed the installation" ((← snapshot install.root) == before)
  makeSymlink install.current (install.versions / "current-alias")
  refused install [] s!"refusing to prune symlinked runtime path: {install.versions / "current-alias"}"
  let (help, result) ← prune install.current ["--help"]
  IO.ofExcept <| result.mapError IO.userError
  require s!"help omitted its usage or apply semantics: {help}"
    (help.startsWith "usage: lean-beam prune [--apply]\n" && help.contains "  --apply      remove the displayed paths")

/-- Every malformed install-root marker refuses before planning. -/
def markerRefusals : IO Unit := do
  let invalid := "refusing to prune invalid Beam install root marker: "
  let rows : List (String × (Install → IO Unit) × String) := [
    ("relative", fun install => writeMarker install.root ["schema=1", "owner=lean-beam", "root=."], invalid),
    ("blank", fun install => writeMarker install.root ["schema=1", "owner=lean-beam", "root="],
      "refusing to prune install root marker without root: "),
    ("multiple roots", fun install => writeMarker install.root
      ["schema=1", "owner=lean-beam", s!"root={install.root}", s!"root={install.root}"], invalid),
    ("conflicting schema", fun install => writeMarker install.root
      ["schema=1", "schema=2", "owner=lean-beam", s!"root={install.root}"], invalid),
    ("conflicting owner", fun install => writeMarker install.root
      ["schema=1", "owner=lean-beam", "owner=other", s!"root={install.root}"], invalid),
    ("linked", fun install => do
        let target := install.root.parent.get! / "marker-target"
        IO.FS.rename (install.root / ".lean-beam-install-root") target
        makeSymlink target (install.root / ".lean-beam-install-root"), invalid),
    ("dangling link", fun install => do
        IO.FS.removeFile (install.root / ".lean-beam-install-root")
        makeSymlink (install.root.parent.get! / "missing-marker") (install.root / ".lean-beam-install-root"), invalid),
    ("mismatched", fun install => writeMarker install.root
      ["schema=1", "owner=lean-beam", s!"root={install.root.parent.get! / "not-the-install-root"}"],
      "refusing to prune install root with mismatched marker root: "),
    ("missing", fun install => IO.FS.removeFile (install.root / ".lean-beam-install-root"),
      "refusing to prune unmarked Beam install root: ")]
  for (label, prepare, expected) in rows do
    withInstall fun install => do
      prepare install
      let expected := if label == "missing" then expected ++ install.root.toString
        else expected ++ (install.root / ".lean-beam-install-root").toString
      refused install [] expected

/-- A held install lock times out with its typed message and removes nothing. -/
def lockTimeout : IO Unit := withInstall fun install => do
  let lock := install.root / ".install-lock"
  IO.FS.createDir lock
  IO.FS.writeFile (lock / "pid") "another owner\n"
  let before ← snapshot install.root
  let (output, result) ← prune install.current ["--apply"] (lockTimeoutMs := 50)
  let .error message := result | throw <| IO.userError "prune ignored a held install lock"
  require s!"lock timeout refused with unexpected prefix: {message}" (message.startsWith "timed out after ")
  require s!"lock timeout lost its lock path or timeout: {message}"
    (message.contains s!" ms waiting for Beam lock {lock}; timeout: 50 ms")
  require s!"refused prune printed a plan: {output}" (output.isEmpty)
  require "refused prune changed the installation" ((← snapshot install.root) == before)

/-- Failing to create the install lock is reported as that failure, not as contention. -/
def lockCreationError : IO Unit := withInstall fun install => do
  IO.setAccessRights install.root ⟨{ read := true, execution := true }, {}, {}⟩
  try
    if (← (IO.FS.createDir (install.root / "probe")).toBaseIO).isOk then
      IO.FS.removeDir (install.root / "probe")
      IO.println "host skip installation.prune.lock-creation-error: host privileges bypass the read-only root"
      return
    let (_, result) ← prune install.current []
    let .error message := result | throw <| IO.userError "prune succeeded without creating its lock"
    require s!"lock creation failure lost its path or became a timeout: {message}"
      (message.contains ".install-lock" && !message.contains "timed out after")
  finally
    IO.setAccessRights install.root ⟨{ read := true, write := true, execution := true }, {}, {}⟩

/-- The current runtime is checked again after the lock is acquired. A prune that validated before
waiting would remove the runtime that became current while it waited. -/
def revalidatesAfterLock : IO Unit := withInstall fun install => do
  let lock := install.root / ".install-lock"
  IO.FS.createDir lock
  let waiting ← IO.asTask (prio := .dedicated) (prune install.current ["--apply"])
  -- Correct code passes on any schedule; the pause gives an early validation time to happen.
  IO.sleep 300
  IO.FS.removeFile (install.root / "current")
  makeSymlink install.old (install.root / "current")
  IO.FS.removeDir lock
  let (_, result) ← IO.ofExcept waiting.get
  let .error message := result | throw <| IO.userError "prune acted on a runtime that stopped being current"
  require s!"prune was refused for the wrong reason: {message}"
    (message.startsWith s!"refusing to prune from a non-current Beam runtime: {install.current}")
  require "prune removed the new current runtime" (← (install.old / "manifest.json").pathExists)

def runtimeCases : Array (Case (IO Unit)) := #[
  ⟨"installation.prune.dry-run", dryRun⟩,
  ⟨"installation.prune.apply", apply⟩,
  ⟨"installation.prune.unsupported-schema", unsupportedSchema⟩,
  ⟨"installation.prune.unowned-entries", unownedEntries⟩,
  ⟨"installation.prune.context", context⟩,
  ⟨"installation.prune.marker-refusals", markerRefusals⟩,
  ⟨"installation.prune.lock-timeout", lockTimeout⟩,
  ⟨"installation.prune.lock-creation-error", lockCreationError⟩,
  ⟨"installation.prune.revalidates-after-lock", revalidatesAfterLock⟩
]

end BeamTest.Installation.PruneTest
