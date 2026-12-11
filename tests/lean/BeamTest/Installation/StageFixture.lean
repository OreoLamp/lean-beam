/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import Beam.Install.Construction
import BeamTest.Fixture

private def copy (source destination : System.FilePath) : IO Unit := do
  Beam.Install.Construction.stageOutput source destination
  let access : IO.AccessRight := { read := true, execution := true }
  IO.setAccessRights destination ⟨{ access with write := true }, access, access⟩

private structure ExtraTargetBuild where
  selector : String
  lean : System.FilePath
  workspace : System.FilePath

private structure ExtraArgs where
  extraLean? : Option String := none
  builds : Array ExtraTargetBuild := #[]

private def parseExtraArgs : List String → ExtraArgs → Except String ExtraArgs
  | [], parsed => pure parsed
  | "--extra-lean" :: lean :: rest, parsed => do
      if parsed.extraLean?.isSome then throw "--extra-lean was given more than once"
      parseExtraArgs rest { parsed with extraLean? := some lean }
  | "--target-build" :: selector :: lean :: workspace :: rest, parsed =>
      let build : ExtraTargetBuild :=
        { selector, lean := System.FilePath.mk lean, workspace := System.FilePath.mk workspace }
      parseExtraArgs rest { parsed with builds := parsed.builds.push build }
  | rest, _ => throw s!"unexpected stage fixture arguments: {repr rest}"

/-- Test setup only: stage already-built artifacts without rebuilding target runtimes. Lake's
shared-runtime queries get scratch build directories, so the source checkouts stay unwritten. -/
def main (args : List String) : IO Unit :=
  BeamTest.Fixture.withTemporaryScratchRoot <| BeamTest.Fixture.withScratchDir fun scratch => do
  let (source, destination, lean, selector, commit, extras) ← match args with
    | source :: destination :: lean :: selector :: commit :: rest =>
        let extras ← IO.ofExcept <| (parseExtraArgs rest {}).mapError IO.userError
        pure (source, destination, lean, selector, commit, extras)
    | _ =>
        throw <| IO.userError
          "expected SOURCE STAGING LEAN SELECTOR COMMIT [--extra-lean LEAN] [--target-build SELECTOR LEAN WORKSPACE ...]"
  let source ← Beam.resolveExistingPath source
  let root := System.FilePath.mk destination
  let cli := Beam.Installation.frontendCli
  let mcp := Beam.Installation.frontendMcp
  let daemon := Beam.Installation.runtimeDaemon 0
  let some pluginName := (Beam.LSP.Lib.pluginSharedLibPath "").fileName
    | throw <| IO.userError "missing platform plugin filename"
  let plugin := Beam.Installation.runtimePlugin 0 pluginName
  for (input, output) in [
      (source / ".lake/build/bin" / (Beam.executableName "beam-cli"), root / cli),
      (source / ".lake/build/bin" / (Beam.executableName "lean-beam-mcp"), root / mcp),
      (source / ".lake/build/bin" / (Beam.executableName "beam-daemon"), root / daemon),
      (Beam.LSP.Lib.pluginSharedLibPath (source / ".lake/build/lib"), root / plugin),
      (source / "LICENSE", root / "LICENSE")] do
    copy input output
  for wrapper in ["lean-beam", "lean-beam-mcp", "lean-beam-search"] do
    copy (source / "scripts" / wrapper) (root / "bin" / wrapper)
  let compiler := System.FilePath.mk lean
  let compilerRoot := (compiler.parent >>= System.FilePath.parent).getD compiler
  let fingerprint : Beam.Install.ToolchainFingerprint := {
    leanVersion := "same-compiler test fixture", lakeVersion := "same-compiler test fixture"
    leanPrefix := compilerRoot.toString, leanLibDir := (compilerRoot / "lib/lean").toString
    compilerRevision := Beam.compiledCompilerRevision
  }
  let sharedLibPaths ← Beam.Install.Construction.stageFrontendSharedLibraries source root
    (scratch / "frontend-build") fingerprint
  Beam.Install.Construction.stageSharedLibraries sharedLibPaths (root / Beam.Installation.runtimeDirectory 0) "bin"
  let target : Beam.Installation.Target := {
    lean := (← Beam.resolveExistingPath lean).toString, daemon, plugin, toolchain := selector
    compilerRevision := Beam.compiledCompilerRevision
    leanVersion := "same-compiler test fixture", lakeVersion := "same-compiler test fixture"
  }
  let mut targets := #[target]
  if let some extraLean := extras.extraLean? then
    let idx := targets.size
    let extraDaemon := Beam.Installation.runtimeDaemon idx
    let extraPlugin := Beam.Installation.runtimePlugin idx pluginName
    copy (root / daemon) (root / extraDaemon)
    copy (root / plugin) (root / extraPlugin)
    Beam.Install.Construction.stageSharedLibraries sharedLibPaths (root / Beam.Installation.runtimeDirectory idx) "bin"
    targets := targets.push { target with
      lean := (← Beam.resolveExistingPath extraLean).toString
      toolchain := "unrelated-fixture"
      daemon := extraDaemon, plugin := extraPlugin }
  for extra in extras.builds do
    let idx := targets.size
    let targetWorkspace ← Beam.resolveExistingPath extra.workspace
    let targetLean ← Beam.resolveExistingPath extra.lean
    let targetRoot := (targetLean.parent >>= System.FilePath.parent).getD targetLean
    let targetFingerprint ← Beam.Install.fingerprintLeanInstallation targetRoot
    let extraDaemon := Beam.Installation.runtimeDaemon idx
    let extraPlugin := Beam.Installation.runtimePlugin idx pluginName
    copy (targetWorkspace / ".lake/build/bin" / (Beam.executableName "beam-daemon")) (root / extraDaemon)
    copy (Beam.LSP.Lib.pluginSharedLibPath (targetWorkspace / ".lake/build/lib")) (root / extraPlugin)
    let targetLibs ← Beam.Install.buildSharedRuntimePaths (scratch / s!"target-build-{idx}")
      targetWorkspace targetFingerprint
    Beam.Install.Construction.stageSharedLibraries
      (targetLibs.map (fun path => targetWorkspace / ".lake/build" / System.FilePath.mk path))
      (root / Beam.Installation.runtimeDirectory idx) "bin"
    targets := targets.push {
      lean := targetLean.toString
      daemon := extraDaemon
      plugin := extraPlugin
      toolchain := extra.selector
      compilerRevision := targetFingerprint.compilerRevision
      leanVersion := targetFingerprint.leanVersion
      lakeVersion := targetFingerprint.lakeVersion
    }
  let manifest ← Beam.Install.Construction.finalize root (some commit) {
    frontends := { cli, mcp, compilerRevision := Beam.compiledCompilerRevision }
    license := "LICENSE", targets
  }
  IO.println manifest.payloadHash
