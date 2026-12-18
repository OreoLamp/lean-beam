/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import Beam.Install.Construction
import Beam.Cli.Installation
import Beam.Cli.Output
import BeamTest.Fixture
import BeamTest.Assert
import BeamTest.Case

/-!
Local lookup over Elan and selector layouts. Each case builds its own scratch tree with an owned
Elan home. Every candidate compiler records an invocation, which must never happen.
-/

open Beam Beam.Cli Beam.Installation BeamTest.Assert BeamTest.Fixture

namespace BeamTest.Installation.LookupTest

private structure Tree where
  dir : System.FilePath
  elan : System.FilePath
  project : System.FilePath

private def Tree.compiler (tree : Tree) (sdk : String) : System.FilePath :=
  tree.dir / sdk / "bin" / Beam.executableName "lean"
private def Tree.invocations (tree : Tree) : System.FilePath := tree.dir / "candidate-invocations"

/-- An executable candidate compiler that records any invocation. -/
private def Tree.writeCompiler (tree : Tree) (sdk : String) : IO Unit := do
  writeFixtureFile tree.dir s!"{sdk}/bin/{Beam.executableName "lean"}"
    s!"#!/bin/sh\nprintf invoked >> '{tree.invocations}'\nexit 99\n"
  let rwx : IO.AccessRight := { read := true, write := true, execution := true }
  IO.setAccessRights (tree.compiler sdk) ⟨rwx, {}, {}⟩

/-- Link an Elan toolchain name as `elan toolchain link` does: one symbolic link. -/
private def Tree.link (tree : Tree) (name : String) (target : System.FilePath) : IO Unit :=
  symlink target (tree.elan / "toolchains" / name) .dir

private def Tree.select (tree : Tree) (text : String) : IO Unit :=
  IO.FS.writeFile (tree.project / "lean-toolchain") (text ++ "\n")

private def Tree.lookup (tree : Tree) (installation : Installation) : IO (Except Failure RuntimeRef) :=
  installation.lookupIn (some tree.elan) tree.project

private def Tree.accepted (tree : Tree) (installation : Installation) : IO Beam.Runtime.Description := do
  match ← tree.lookup installation with
  | .ok reference => pure reference.description
  | .error error => throw <| IO.userError error.message

private def Tree.rejected (tree : Tree) (label : String) (installation : Installation) : IO Unit := do
  if let .ok _ ← tree.lookup installation then
    throw <| IO.userError s!"{label}: lookup admitted a runtime"

/-- Stage an installation whose targets are `sdk-0`, `sdk-1`, and with `extraTarget`, `foreign`. -/
private def Tree.stage (tree : Tree) (root : System.FilePath) (extraTarget := false) : IO InstallManifest := do
  let mut targets := #[]
  for (sdk, i) in (["sdk-0", "sdk-1"] ++ if extraTarget then ["foreign"] else []).zipIdx do
    let daemon := s!"runtimes/{i}/bin/daemon"
    let plugin := s!"runtimes/{i}/plugin"
    writeFixtureFile root daemon "fixture daemon must never be invoked during lookup"
    writeFixtureFile root plugin "fixture plugin must never be loaded during lookup"
    targets := targets.push {
      lean := (← Beam.resolveExistingPath (tree.compiler sdk)).toString
      daemon, plugin, toolchain := s!"fixture-{i}"
      compilerRevision := Lean.githash, leanVersion := "Lean fixture", lakeVersion := "Lake fixture"
    }
  for path in ["libexec/beam-cli", "libexec/lean-beam-mcp", "LICENSE"] do
    writeFixtureFile root path s!"fixed bytes for {path}"
  Beam.Install.Construction.finalize root none {
    frontends := { cli := "libexec/beam-cli", mcp := "libexec/lean-beam-mcp", compilerRevision := Lean.githash }
    license := "LICENSE", targets
  }

private def Tree.open (root : System.FilePath) : IO Installation :=
  Installation.openExecutable (root / "libexec/beam-cli") .cli false

/-- Three SDKs, an owned Elan home with the links Elan would create, and an empty project. -/
private def withTree (check : Tree → IO Unit) : IO Unit := withScratchDir fun dir => do
  let tree : Tree := { dir, elan := dir / "elan", project := dir / "project" }
  IO.FS.createDirAll (tree.elan / "toolchains")
  IO.FS.createDirAll tree.project
  for sdk in ["sdk-0", "sdk-1", "foreign"] do tree.writeCompiler sdk
  for (name, sdk) in [("fixture-alias", "sdk-0"), ("fixture-second", "sdk-1"), ("foreign-alias", "foreign"),
      ("leanprover--lean4---v4.34.1", "sdk-0")] do
    tree.link name (dir / sdk)
  check tree
  require "lookup invoked a candidate compiler" (!(← tree.invocations.pathExists))

private def requireUnavailable (tree : Tree) (installation : Installation) (context : TargetInstallContext) :
    IO Unit := do
  tree.select "foreign-alias"
  let .error (.unavailable target) ← tree.lookup installation
    | throw <| IO.userError "expected a typed unavailable target"
  require "lookup lost its selected file or text"
    (target.selected.path == tree.project / "lean-toolchain" && target.selected.text == "foreign-alias")
  require "lookup lost part of the installation's target set" (target.retainedTargets == #["fixture-0", "fixture-1"])
  require "lookup guessed or lost its installation context" (target.installContext == context)

/-- Regular selector files are read; links, dangling links, unreadable files, and FIFOs are distinct. -/
@[beam_case inprocess "installation.lookup.selector-files" needs "unprivileged" on posix]
def selectorFiles : IO Unit := withTree fun tree => do
  let selectors := tree.dir / "selectors"
  for name in ["absent", "valid-link", "dangling-link", "unreadable", "fifo", "fifo-link"] do
    IO.FS.createDirAll (selectors / name)
  writeFixtureFile selectors "selector-content" "fixture-alias\n"
  symlink (selectors / "selector-content") (selectors / "valid-link/lean-toolchain") .file
  symlink (selectors / "missing-content") (selectors / "dangling-link/lean-toolchain") .file
  fifo (selectors / "fifo/lean-toolchain")
  symlink (selectors / "fifo/lean-toolchain") (selectors / "fifo-link/lean-toolchain") .file
  writeFixtureFile selectors "unreadable/lean-toolchain" "fixture-alias\n"
  let resolve := fun name => LocalTarget.resolve (selectors / name) (some tree.elan)
  let .ok none ← resolve "absent" | throw <| IO.userError "an absent selector was not reported as absent"
  let .ok (some selected) ← resolve "valid-link" | throw <| IO.userError "a selector symlink was refused"
  require "selector symlink chose the wrong target"
    (selected.command == (← Beam.resolveExistingPath (tree.compiler "sdk-0")))
  for name in ["dangling-link", "fifo", "fifo-link"] do
    let .error (.io _) ← resolve name | throw <| IO.userError s!"{name} selector was not an I/O failure"
  let blocked := selectors / "unreadable"
  IO.setAccessRights blocked {}
  try
    if (← (IO.FS.readFile (blocked / "lean-toolchain")).toBaseIO).isOk then
      hostSkip "unprivileged" "host privileges bypass the mode-000 directory"
    else
      let .error (.io _) ← resolve "unreadable" | throw <| IO.userError "unreadable selector was not an I/O failure"
  finally
    IO.setAccessRights blocked ⟨{ read := true, write := true, execution := true }, {}, {}⟩

/-- A selector root that is missing or not a directory is an I/O failure, never "no selector".
Windows reports the absent selector beneath a file root before refusing the root itself; POSIX
reports ENOTDIR. -/
@[beam_case inprocess "installation.lookup.selector-root"]
def selectorRoot : IO Unit := withScratchDir fun root => do
  IO.FS.writeFile (root / "file") "ordinary file"
  match ← LocalTarget.resolve (root / "absent-parent") none with
  | .error (.io (.noFileOrDirectory ..)) => pure ()
  | _ => throw <| IO.userError "missing selector root lost its typed absence error"
  match ← LocalTarget.resolve (root / "file") none with
  | .error (.io error) =>
      let expected := if System.Platform.isWindows then error matches .userError _
        else error matches .inappropriateType ..
      require s!"file selector root lost its directory refusal: {error}" expected
  | _ => throw <| IO.userError "file selector root did not report an I/O failure"

/-- Elan links, path selectors and exact descriptors select recorded targets; others are refused. -/
@[beam_case inprocess "installation.lookup.elan-links"]
def elanLinks : IO Unit := withTree fun tree => do
  for name in ["ordinary-local", "stable", "beta", "nightly", "lean-toolchain"] do
    -- A matching compiler behind an inner link must not make an ordinary leaf a custom link.
    IO.FS.createDirAll (tree.elan / "toolchains" / name)
    symlink (tree.dir / "sdk-0/bin") (tree.elan / "toolchains" / name / "bin") .dir
    require s!"ordinary directory {name} was mistaken for a local Elan link"
      (!(← Beam.pathIsLink (tree.elan / "toolchains" / name)))
  require "an Elan link was not recognized" (← Beam.pathIsLink (tree.elan / "toolchains/fixture-alias"))
  let nul := System.FilePath.mk ((tree.elan / "toolchains/fixture-alias").toString ++ String.singleton (Char.ofNat 0))
  discard <| failureMessage "link inspection with an embedded NUL" (Beam.pathIsLink nul)
  let g := tree.dir / "installation-G"
  let h := tree.dir / "installation-H"
  let record ← tree.stage g
  let other ← tree.stage h
  require "fixture installations must have identical bytes" (record.payloadHash == other.payloadHash)
  let installation ← Tree.open g
  tree.select "fixture-alias"
  let #[first, secondTarget] := record.components.targets | throw <| IO.userError "expected two fixture targets"
  let original ← tree.accepted installation
  require "local alias chose the wrong target" (original.command == first.lean)
  require "independent installations shared a runtime identity"
    (!original.sameRuntime (← tree.accepted (← Tree.open h)))
  for selector in ["../sdk-0", "leanprover/lean4:v4.34.1"] do
    tree.select selector
    require s!"{selector} changed the retained binding" (original.sameRuntime (← tree.accepted installation))
  tree.select "fixture-second"
  let second ← tree.accepted installation
  require "second target did not use its recorded runtime" (second.command == secondTarget.lean)
  require "different targets shared execution identity" (!second.sameRuntime original)
  for unavailable in ["foreign-alias", "ordinary-local", "stable", "beta", "nightly", "lean-toolchain",
      "missing-target"] do
    tree.select unavailable
    tree.rejected unavailable installation
  IO.FS.removeFile (tree.project / "lean-toolchain")
  let .error .noTarget ← tree.lookup installation
    | throw <| IO.userError "a project without a selector was not reported as having no target"

/-- A source checkout selects its stage directory by relative path. A compiler there that this
installation has no runtime for is an unavailable target, explained without an installer command;
once the compiler is gone the selection itself fails, rather than naming a runtimeless target. -/
@[beam_case inprocess "installation.lookup.path-selector"]
def pathSelector : IO Unit := withTree fun tree => do
  discard <| tree.stage (tree.dir / "installation-G")
  let installation ← Tree.open (tree.dir / "installation-G")
  let stage := "project/build/release/stage1"
  tree.writeCompiler stage
  tree.select "build/release/stage1"
  let .error (.unavailable target) ← tree.lookup installation
    | throw <| IO.userError "a checkout compiler without a runtime was not an unavailable target"
  require "the target lost its compiler"
    (target.selected.command == (← Beam.resolveExistingPath (tree.compiler stage)))
  require "a direct path gained an installer selector" target.selected.installerToolchain?.isNone
  let message := (Failure.unavailable target).message
  for part in [s!"has no runtime for {target.selected.command}", "compiler was found", "docs/CUSTOM_TOOLCHAINS.md"] do
    require s!"the explanation lost '{part}': {message}" (message.contains part)
  IO.FS.removeFile (tree.compiler stage)
  let .error (.selection (.unavailable "build/release/stage1")) ← tree.lookup installation
    | throw <| IO.userError "a checkout without a compiler was not a selection failure"

/-- A process bound to one generation never borrows a target from another installation. -/
@[beam_case inprocess "installation.lookup.retained-generation"]
def retainedGeneration : IO Unit := withTree fun tree => do
  let g := tree.dir / "installation-G"
  let h := tree.dir / "installation-H"
  let record ← tree.stage g
  discard <| tree.stage h
  let installation ← Tree.open g
  tree.select "fixture-alias"
  let original ← tree.accepted installation
  let replacement := { record with sourceCommit := some "replacement" }
  let prior ← IO.FS.readFile (g / "manifest.json")
  IO.FS.writeFile (g / "manifest.json") ((Lean.toJson replacement).pretty ++ "\n")
  tree.rejected "replaced record" installation
  IO.FS.writeFile (g / "manifest.json") prior
  require "restoring the record did not restore the bound runtime" (original.sameRuntime (← tree.accepted installation))
  let #[_, second] := record.components.targets | throw <| IO.userError "expected two fixture targets"
  IO.FS.removeFile (g / second.plugin)
  tree.rejected "missing second plugin" installation
  discard <| tree.accepted (← Tree.open h)

/-- Whether cleanup through `installation` admits a session recorded for `owner`. -/
private def admitsControl (installation : Installation) (owner daemon : System.FilePath) : IO Bool := do
  let entry : Beam.Daemon.SessionDescriptor := {
    schemaVersion := Beam.Daemon.registrySchemaVersion
    lifecycle := .live, daemonId := "fixture", capability := "fixture", pid := 1, ownerPid := 1, port := 1
    workspace := {
      workspaceId := "fixture", root := owner.toString
      leanCmd := "unused", plugin := "unused", toolchain := "fixture", bundleId := "fixture" }
    configHash := "fixture", daemonBin := daemon.toString, installationRoot := owner.toString
    startedAt := "fixture" }
  match ← (installation.runtime.control .stop owner (owner / ".beam") entry).run with
  | .ok () => pure true
  | .error failure =>
      require "ownership admission must preserve the typed installation mismatch"
        (failure.failure.error.code == "sessionInstallationMismatch")
      pure false

/-- A daemon is restricted to its own target; cleanup admits only its exact installation root. -/
@[beam_case inprocess "installation.lookup.daemon-target-ownership"]
def daemonTargetOwnership : IO Unit := withTree fun tree => do
  let g := tree.dir / "installation-G"
  let record ← tree.stage g
  let some first := record.components.targets[0]? | throw <| IO.userError "fixture has no first target"
  let installation ← Tree.open g
  require "standalone cleanup rejected its owning daemon" (← admitsControl installation g (g / first.daemon))
  for foreign in [tree.dir / "installation-H", g / "independent-H", g / "runtimes/0"] do
    require "standalone cleanup admitted an independent installation"
      (!(← admitsControl installation foreign (foreign / "bin/beam-daemon")))
  let daemon ← Installation.openExecutable (g / first.daemon) .daemon false
  tree.select "fixture-second"
  tree.rejected "daemon for another target" daemon
  tree.select "fixture-alias"
  discard <| tree.accepted daemon
  tree.rejected "daemon opened as a CLI" (← Installation.openExecutable (g / first.daemon) .cli false)
  -- Bundled cleanup has the same exact-root rule without provenance or a plugin.
  let native := tree.dir / "bundled-G"
  writeFixtureFile native "bin/lean-beam" "fixture frontend"
  let bundled ← Installation.openExecutable (native / "bin/lean-beam") .cli true
  require "bundled cleanup required unavailable runtime metadata or artifacts"
    (← admitsControl bundled native (native / "bin/beam-daemon"))
  for foreign in [tree.dir / "bundled-H", native / "independent-H", native / "runtimes/0"] do
    require "bundled cleanup admitted an independent installation"
      (!(← admitsControl bundled foreign (foreign / "bin/beam-daemon")))

/-- An owned install root with its marker and one staged generation; `current` is left to the case. -/
private def ownedInstall (tree : Tree) : IO (System.FilePath × System.FilePath × Installation) := do
  let installRoot := tree.dir / "owned install's"
  let staging := tree.dir / "owned staging"
  let record ← tree.stage staging
  let home := installRoot / "versions" / record.payloadHash
  IO.FS.createDirAll (installRoot / "versions")
  IO.FS.rename staging home
  writeFixtureFile installRoot ".lean-beam-install-root" s!"schema=1\nowner=lean-beam\nroot={installRoot}\n"
  pure (installRoot, home, ← Tree.open home)

@[beam_case inprocess "installation.lookup.context.unrecognized"]
def contextUnrecognized : IO Unit := withTree fun tree => do
  let g := tree.dir / "installation-G"
  discard <| tree.stage g
  requireUnavailable tree (← Tree.open g) .unrecognized

@[beam_case inprocess "installation.lookup.context.unconfirmed"]
def contextUnconfirmed : IO Unit := withTree fun tree => do
  let (installRoot, _, owned) ← ownedInstall tree
  requireUnavailable tree owned (.unconfirmed installRoot)

@[beam_case inprocess "installation.lookup.context.current"]
def contextCurrent : IO Unit := withTree fun tree => do
  let (installRoot, home, owned) ← ownedInstall tree
  symlink home (installRoot / "current") .dir
  requireUnavailable tree owned (.current installRoot)

/-- A superseded generation must not publish a recipe that would drop its successor's target. -/
@[beam_case inprocess "installation.lookup.context.superseded"]
def contextSuperseded : IO Unit := withTree fun tree => do
  let (installRoot, _, owned) ← ownedInstall tree
  let staging := tree.dir / "successor staging"
  let successor := installRoot / "versions" / (← tree.stage staging (extraTarget := true)).payloadHash
  IO.FS.rename staging successor
  symlink successor (installRoot / "current") .dir
  let successorBytes ← IO.FS.readFile (successor / "manifest.json")
  requireUnavailable tree owned (.unconfirmed installRoot)
  tree.select "foreign-alias"
  discard <| tree.accepted (← Tree.open successor)
  require "diagnosing the older generation changed current"
    (Beam.sameCanonicalPath (← Beam.resolveExistingPath (installRoot / "current")) successor)
  require "diagnosing the older generation changed its successor"
    ((← IO.FS.readFile (successor / "manifest.json")) == successorBytes)

@[beam_case inprocess "installation.lookup.context.dangling-current"]
def contextDanglingCurrent : IO Unit := withTree fun tree => do
  let (installRoot, _, owned) ← ownedInstall tree
  symlink (installRoot / "missing generation") (installRoot / "current") .dir
  requireUnavailable tree owned (.unconfirmed installRoot)

@[beam_case inprocess "installation.lookup.context.file-current"]
def contextFileCurrent : IO Unit := withTree fun tree => do
  let (installRoot, _, owned) ← ownedInstall tree
  IO.FS.writeFile (installRoot / "current") "not an installation directory"
  requireUnavailable tree owned (.unconfirmed installRoot)

/-- The second target's SDK in each state; the surviving first target is unaffected. -/
private def externalAvailability (state : String) (prepare : Tree → IO Unit)
    (check : Tree → Installation → IO Unit) : IO Unit := withTree fun tree => do
  let home := tree.dir / "external-availability"
  discard <| tree.stage home
  prepare tree
  let installation ← Tree.open home
  let .ok observation ← installation.observe
    | throw <| IO.userError s!"{state}: an external target blocked installation identity"
  require s!"{state}: identity lost its bound installation"
    ((observation.identity { name := "availability-fixture" }).beamHome? == some home.toString)
  tree.select "fixture-alias"
  require s!"{state}: the second target changed the surviving runtime"
    (Beam.sameCanonicalPath (← Beam.resolveExistingPath (tree.compiler "sdk-0")) (← tree.accepted installation).command)
  tree.select "fixture-second"
  check tree installation

private def selectionFailure (state : String) (tree : Tree) (installation : Installation) : IO Unit := do
  let .error (.selection (.io _)) ← tree.lookup installation
    | throw <| IO.userError s!"{state}: the selected compiler lost its typed selection failure"

@[beam_case inprocess "installation.lookup.external.healthy"]
def externalHealthy : IO Unit :=
  externalAvailability "healthy" (fun _ => pure ()) fun tree installation => discard <| tree.accepted installation

@[beam_case inprocess "installation.lookup.external.missing"]
def externalMissing : IO Unit :=
  externalAvailability "missing" (fun tree => IO.FS.removeFile (tree.compiler "sdk-1")) (selectionFailure "missing")

@[beam_case inprocess "installation.lookup.external.dangling"]
def externalDangling : IO Unit :=
  externalAvailability "dangling" (fun tree => IO.FS.rename (tree.dir / "sdk-1") (tree.dir / "sdk-1-parked"))
    (selectionFailure "dangling")

@[beam_case inprocess "installation.lookup.external.substituted"]
def externalSubstituted : IO Unit :=
  externalAvailability "substituted"
    (fun tree => do
      IO.FS.rename (tree.dir / "sdk-1") (tree.dir / "sdk-1-parked")
      symlink (tree.dir / "foreign") (tree.dir / "sdk-1") .dir)
    fun tree installation => do
      let .error (.unavailable target) ← tree.lookup installation
        | throw <| IO.userError "a changed external link admitted an unrecorded compiler"
      require "a changed external link lost its actual selected compiler"
        (Beam.sameCanonicalPath target.selected.command (← Beam.resolveExistingPath (tree.compiler "foreign")))

/-- A retained process recovers its exact runtime once a briefly missing SDK is restored. -/
@[beam_case inprocess "installation.lookup.external.retained-restoration"]
def retainedRestoration : IO Unit := withTree fun tree => do
  let home := tree.dir / "installation"
  discard <| tree.stage home
  let installation ← Tree.open home
  tree.select "fixture-second"
  let original ← tree.accepted installation
  let compiler := tree.compiler "sdk-1"
  let parked := tree.dir / "parked-lean"
  IO.FS.rename compiler parked
  let during ← try
    let during ← Tree.open home
    for retained in [installation, during] do
      discard <| retained.readIdentity { name := "retained-availability-fixture" }
      selectionFailure "retained" tree retained
    pure during
  finally
    IO.FS.rename parked compiler
  for retained in [installation, during] do
    require "restoring the SDK did not recover the retained installation's exact runtime"
      (original.sameRuntime (← tree.accepted retained))

/-- A local `v4.34.1` link shadows the exact installed `leanprover/lean4:v4.34.1` release. -/
private def shadowedAlias (prepare : Tree → IO Unit)
    (check : Tree → Except Failure RuntimeRef → IO Unit) : IO Unit := withTree fun tree => do
  let home := tree.dir / "installation"
  discard <| tree.stage home
  let installation ← Tree.open home
  prepare tree
  tree.select "leanprover/lean4:v4.34.1"
  check tree (← tree.lookup installation)

@[beam_case inprocess "installation.lookup.shadow.absent"]
def shadowAbsent : IO Unit := shadowedAlias (fun _ => pure ()) fun tree result => match result with
  | .ok reference => do
      require "the exact installed release was not selected"
        (Beam.sameCanonicalPath (← Beam.resolveExistingPath (tree.compiler "sdk-0")) reference.description.command)
  | .error error => throw <| IO.userError s!"the exact installed release was refused: {error.message}"

@[beam_case inprocess "installation.lookup.shadow.healthy"]
def shadowHealthy : IO Unit := shadowedAlias (fun tree => tree.link "v4.34.1" (tree.dir / "foreign"))
  fun tree result => match result with
  | .error (.unavailable target) => do
      require "a healthy alias did not shadow the exact release"
        (Beam.sameCanonicalPath target.selected.command (← Beam.resolveExistingPath (tree.compiler "foreign")))
      require "the shadowing alias lost its selecting file, text, or local link"
        (target.selected.path == tree.project / "lean-toolchain" &&
          target.selected.text == "leanprover/lean4:v4.34.1" && target.selected.installerToolchain? == some "v4.34.1")
  | _ => throw <| IO.userError "a healthy shadowing alias was not an unavailable target"

/-- A broken shadowing alias is a terminal selection failure, never a fallback to the exact release. -/
private def shadowBroken (state : String) (prepare : Tree → IO Unit) (typed : Bool := false) : IO Unit :=
  shadowedAlias (fun tree => do tree.link "v4.34.1" (tree.dir / "foreign"); prepare tree) fun _ result =>
  match result with
  | .error (.selection (.io (.userError message))) =>
      if typed then throw <| IO.userError s!"{state}: the observation error lost its typed I/O failure: {message}"
      else pure ()
  | .error (.selection (.io _)) => pure ()
  | .ok _ => throw <| IO.userError s!"{state}: a broken shadowing alias admitted the exact installed release"
  | .error error => throw <| IO.userError s!"{state}: unexpected failure: {error.message}"

@[beam_case inprocess "installation.lookup.shadow.missing-compiler"]
def shadowMissingCompiler : IO Unit :=
  shadowBroken "missing-compiler" fun tree => IO.FS.removeFile (tree.compiler "foreign")

@[beam_case inprocess "installation.lookup.shadow.nonfile-compiler"]
def shadowNonfileCompiler : IO Unit :=
  shadowBroken "nonfile-compiler" fun tree => do
    IO.FS.removeFile (tree.compiler "foreign")
    IO.FS.createDir (tree.compiler "foreign")

@[beam_case inprocess "installation.lookup.shadow.observation-error"]
def shadowObservationError : IO Unit :=
  shadowBroken "observation-error" (typed := true) fun tree => do
    IO.FS.removeDirAll (tree.dir / "foreign/bin")
    IO.FS.writeFile (tree.dir / "foreign/bin") "compiler parent must be a directory\n"

@[beam_case inprocess "installation.lookup.shadow.dangling"]
def shadowDangling : IO Unit :=
  shadowBroken "dangling" fun tree => IO.FS.rename (tree.dir / "foreign") (tree.dir / "foreign-moved")

/-- Lookup reads the layout a real `elan toolchain link` produces in an owned Elan home. -/
@[beam_case inprocess "installation.lookup.real-elan-link" needs "elan"]
def realElanLink : IO Unit := withTree fun tree => do
  let home := tree.dir / "real-elan"
  IO.FS.createDirAll home
  let out ← output (← Program.host "elan") #["toolchain", "link", "real-alias", (tree.dir / "sdk-1").toString]
    (env := #[("ELAN_HOME", some home.toString)])
  require s!"elan toolchain link failed: {out.stderr}" (out.exitCode == 0)
  require "elan did not link a toolchain name" (← Beam.pathIsLink (home / "toolchains/real-alias"))
  tree.select "real-alias"
  let .ok (some selected) ← LocalTarget.resolve tree.project (some home)
    | throw <| IO.userError "a real Elan link was not resolved"
  require "a real Elan link chose the wrong compiler"
    (selected.command == (← Beam.resolveExistingPath (tree.compiler "sdk-1")) &&
      selected.installerToolchain? == some "real-alias")

private def checkUnsupportedOfficialGuidance (detail : String) : Except String Unit := do
  Pure.require "unsupported official target lost its explanation"
    ((detail.splitOn "does not support official target").length > 1)
  Pure.require "unsupported target guidance invited changing the project's toolchain or dependency pins"
    ((detail.splitOn "supports the project's existing Lean toolchain").length > 1 &&
      (detail.splitOn "leave the project's lean-toolchain and dependency pins unchanged").length > 1)
  Pure.require "unsupported target guidance suggested selecting another project toolchain"
    ((detail.splitOn "select a supported exact target").length == 1)

private def remedyTarget (context : TargetInstallContext) : UnavailableTarget := {
  selected := {
    path := "/fixture/project's/lean-toolchain", text := "requested'alias"
    command := "/fixture/sdk/bin/lean", installerToolchain? := some "requested'alias" }
  installationRoot := "/fixture/install root's/versions" / String.ofList (List.replicate 64 'a')
  installContext := context
  retainedTargets := #["leanprover/lean4:v4.35.0", "retained'alias"]
  sourceCommit? := some (String.ofList (List.replicate 40 'b')) }

/-- Only an established installer context with exact supported selectors receives a command. -/
@[beam_case pure "installation.lookup.remedy"]
def remedy : Except String Unit := do
  let target := remedyTarget (.current "/fixture/install root's")
  let .install _ precondition := target.remedy | throw "named targets did not produce an installer remedy"
  Pure.require "remedy omitted its checkout precondition" ((precondition.splitOn "source checkout").length > 1)
  for unsupported in ["leanprover/lean4:v4.33.1", "leanprover/lean4:stable", "alias with spaces"] do
    match { target with selected.installerToolchain? := some unsupported }.remedy with
    | .manual detail =>
        if unsupported.startsWith "leanprover/lean4:" then checkUnsupportedOfficialGuidance detail
    | .install .. => throw s!"unsupported selector {unsupported} received an installer command"
  match { target with installContext := .bundled, selected.installerToolchain? := some "leanprover/lean4:v4.33.1" }.remedy with
  | .manual detail => checkUnsupportedOfficialGuidance detail
  | .install .. => throw "unsupported bundled target received an installer command"
  for manual in [{ target with installContext := .bundled }, { target with installContext := .unrecognized },
      { target with installContext := .unconfirmed "/fixture/install root's" },
      { target with selected.installerToolchain? := none },
      { target with retainedTargets := #["/unregistered-sdk"] },
      { target with retainedTargets := #["leanprover/lean4:v4.33.1"] }] do
    if let .install .. := manual.remedy then throw "an unestablished installer context received a command"

/-- The CLI carries an unavailable target's selection, retained targets and copyable remedy. -/
@[beam_case pure "installation.lookup.cli-failure-data"]
def cliFailureData : Except String Unit := do
  for (context, installable) in [(TargetInstallContext.current "/fixture/install root's", true),
      (.unrecognized, false)] do
    let target := remedyTarget context
    let failure := installationFailure (.unavailable target)
    Pure.require "target failure changed its CLI code" (failure.failure.error.code == "setupError")
    let data ← (prepareFailureResponse failure).json.getObjVal? "error" >>= (·.getObjVal? "data")
    Pure.require "public failure omitted the selecting path"
      ((data.getObjValAs? String "selector_path").toOption == some "/fixture/project's/lean-toolchain")
    Pure.require "public failure omitted the requested selector"
      ((data.getObjValAs? String "selector_text").toOption == some "requested'alias")
    Pure.require "public failure lost retained targets"
      ((data.getObjValAs? (Array String) "retained_targets").toOption == some target.retainedTargets)
    Pure.require "target data failed its public schema" ((data.getObjVal? "projection_error").toOption.isNone)
    match target.remedy, installable with
    | .install command _, true =>
        let invocation : Beam.CommandInvocation := { executable := "bash", arguments := #["-c", command] }
        Pure.require "CLI lost the copyable installer command" (failure.remedyCommand? == some invocation &&
          (data.getObjValAs? Beam.CommandInvocation "remedy_command").toOption == some invocation)
        Pure.require "CLI embedded the separately rendered remedy in its explanation"
          (!failure.failure.error.message.endsWith ("\n" ++ command))
    | .manual _, false =>
        Pure.require "CLI invented an installer command without a supported context"
          (failure.remedyCommand?.isNone && (data.getObjVal? "remedy_command").toOption.isNone)
    | _, _ => throw "the fixture context produced the wrong remedy kind"
  let selection := installationFailure (.selection (.io (IO.userError "missing compiler")))
  Pure.require "a selected compiler failure became an internal error" (selection.failure.error.code == "setupError")

end BeamTest.Installation.LookupTest
