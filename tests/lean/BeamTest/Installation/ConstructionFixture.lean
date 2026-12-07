/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import Beam.Install.Construction
import Beam.Installation.Lookup

/-!
Child fixture for the construction process contracts: which SDK and Lake construction runs, with
which environment. It holds no test suite; `installation.construction` owns the rules.
-/

open Beam.Install

/-- The installer remedy for a fixed unavailable target under `directory`, for remedy execution. -/
private def lookupRemedy (directory : System.FilePath) : IO Unit := do
  let root := directory / "install root's"
  let target : Beam.Installation.UnavailableTarget := {
    selected := {
      path := directory / "project's/lean-toolchain", text := "requested'alias"
      command := directory / "sdk/bin/lean", installerToolchain? := some "requested'alias" }
    installationRoot := root / "versions" / String.ofList (List.replicate 64 'a')
    installContext := .current root
    retainedTargets := #["leanprover/lean4:v4.35.0", "retained'alias"]
    sourceCommit? := some (String.ofList (List.replicate 40 'b')) }
  let .install command _ := target.remedy
    | throw <| IO.userError "the fixture target produced no installer remedy"
  IO.println (Lean.Json.mkObj [("command", command), ("installRoot", root.toString)]).compress

def main (args : List String) : IO Unit := do
  match args with
  | ["nonstandard-target", sdk, source, buildDir, staging] =>
      let fingerprint ← fingerprintLeanInstallation sdk
      unless (← IO.FS.realPath fingerprint.leanLibDir) !=
          (← IO.FS.realPath (System.FilePath.mk fingerprint.leanPrefix / "lib/lean")) do
        throw <| IO.userError "nonstandard fixture selected a standard library layout"
      -- The production per-target path: build, stage the outputs, then qualify the staged plugin.
      let built ← buildTarget source "nonstandard-fixture" fingerprint buildDir
      let staging := System.FilePath.mk staging
      for path in #[built.daemon, built.plugin] ++ built.sharedLibraries do
        let some name := path.fileName | throw <| IO.userError "construction output has no name"
        Construction.stageOutput path (staging / name)
      built.qualify (staging / built.plugin.fileName.get!)
      IO.println (Lean.toJson fingerprint).compress
  | ["discard-build", buildDir] => Construction.discardBuildDirectory buildDir
  | ["target-sdk", selector, workspace] =>
      let fingerprint ← toolchainFingerprint selector
      let paths ← buildSharedRuntimePaths (System.FilePath.mk workspace / "construction") workspace fingerprint
      IO.println <| (Lean.Json.mkObj [
        ("fingerprint", Lean.toJson fingerprint), ("paths", Lean.toJson paths)
      ]).compress
  | ["lookup-remedy", directory] => lookupRemedy directory
  | ["lake-environment", sdk, workspace] =>
      let fingerprint ← fingerprintLeanInstallation sdk
      discard <| buildSharedRuntimePaths (System.FilePath.mk workspace / "construction") workspace fingerprint
  | _ => throw <| IO.userError <|
      "usage: beam-installation-construction-fixture nonstandard-target SDK SOURCE BUILD STAGING | discard-build BUILD | target-sdk SELECTOR WORKSPACE | lake-environment SDK WORKSPACE | lookup-remedy DIRECTORY"
