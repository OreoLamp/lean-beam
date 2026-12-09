/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import Beam.Install.Construction

private def copy (source destination : System.FilePath) : IO Unit := do
  Beam.Install.Construction.stageOutput source destination
  let access : IO.AccessRight := { read := true, execution := true }
  IO.setAccessRights destination ⟨{ access with write := true }, access, access⟩

private structure ExtraTargetBuild where
  selector : String
  lean : System.FilePath
  workspace : System.FilePath

private def parseExtraArgs : List String → Except String (Option String × Array ExtraTargetBuild)
  | [] => pure (none, #[])
  | "--target-build" :: selector :: lean :: workspace :: rest => do
      let (extraLean?, builds) ← parseExtraArgs rest
      pure (extraLean?, #[{ selector, lean := System.FilePath.mk lean, workspace := System.FilePath.mk workspace }] ++ builds)
  | [extraLean] => pure (some extraLean, #[])
  | rest => throw s!"unexpected stage fixture arguments: {repr rest}"

/-- Test setup only: stage already-built artifacts without rebuilding target runtimes. -/
def main (args : List String) : IO Unit := do
  let (source, destination, lean, selector, commit, extraLean?, extraBuilds) ← match args with
    | source :: destination :: lean :: selector :: commit :: rest =>
        let (extraLean?, extraBuilds) ← IO.ofExcept <| (parseExtraArgs rest).mapError IO.userError
        pure (source, destination, lean, selector, commit, extraLean?, extraBuilds)
    | _ =>
        throw <| IO.userError "expected SOURCE STAGING LEAN SELECTOR COMMIT [EXTRA_LEAN | --target-build SELECTOR LEAN WORKSPACE ...]"
  let source ← Beam.resolveExistingPath source
  let root := System.FilePath.mk destination
  let suffix := if System.Platform.isWindows then ".exe" else ""
  let cli := "libexec/beam-cli" ++ suffix
  let mcp := "libexec/lean-beam-mcp" ++ suffix
  let daemon := "runtimes/0/bin/beam-daemon" ++ suffix
  let some pluginName := (Beam.LSP.Lib.pluginSharedLibPath "").fileName
    | throw <| IO.userError "missing platform plugin filename"
  let plugin := "runtimes/0/" ++ pluginName
  for (input, output) in [
      (source / ".lake/build/bin" / ("beam-cli" ++ suffix), root / cli),
      (source / ".lake/build/bin" / ("lean-beam-mcp" ++ suffix), root / mcp),
      (source / ".lake/build/bin" / ("beam-daemon" ++ suffix), root / daemon),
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
  unless Beam.compilerRevisionsMatch Beam.compiledCompilerRevision Lean.githash fingerprint.compilerRevision do
    throw <| IO.userError "frontend build, loaded runtime, and construction compiler revisions differ"
  let libraries ← Beam.Install.buildSharedRuntimePaths (source / ".beam/stage-fixture-build") source fingerprint
  let sharedLibPaths := libraries.map (fun path => source / ".lake/build" / System.FilePath.mk path)
  Beam.Install.Construction.stageSharedLibraries sharedLibPaths root "libexec"
  Beam.Install.Construction.stageSharedLibraries sharedLibPaths (root / "runtimes/0") "bin"
  let target : Beam.Installation.Target := {
    lean := (← Beam.resolveExistingPath lean).toString, daemon, plugin, toolchain := selector
    compilerRevision := Beam.compiledCompilerRevision
    leanVersion := "same-compiler test fixture", lakeVersion := "same-compiler test fixture"
  }
  let mut targets := #[target]
  if let some extraLean := extraLean? then
    let idx := targets.size
    let extraDaemon := s!"runtimes/{idx}/bin/beam-daemon" ++ suffix
    let extraPlugin := s!"runtimes/{idx}/" ++ pluginName
    copy (root / daemon) (root / extraDaemon)
    copy (root / plugin) (root / extraPlugin)
    Beam.Install.Construction.stageSharedLibraries sharedLibPaths (root / s!"runtimes/{idx}") "bin"
    targets := targets.push { target with
      lean := (← Beam.resolveExistingPath extraLean).toString
      toolchain := "unrelated-fixture"
      daemon := extraDaemon, plugin := extraPlugin }
  for extra in extraBuilds do
    let idx := targets.size
    let targetWorkspace ← Beam.resolveExistingPath extra.workspace
    let targetLean ← Beam.resolveExistingPath extra.lean
    let targetRoot := (targetLean.parent >>= System.FilePath.parent).getD targetLean
    let targetFingerprint ← Beam.Install.fingerprintLeanInstallation targetRoot
    let extraDaemon := s!"runtimes/{idx}/bin/beam-daemon" ++ suffix
    let extraPlugin := s!"runtimes/{idx}/" ++ pluginName
    copy (targetWorkspace / ".lake/build/bin" / ("beam-daemon" ++ suffix)) (root / extraDaemon)
    copy (Beam.LSP.Lib.pluginSharedLibPath (targetWorkspace / ".lake/build/lib")) (root / extraPlugin)
    let targetLibs ← Beam.Install.buildSharedRuntimePaths (targetWorkspace / ".beam/stage-fixture-build")
      targetWorkspace targetFingerprint
    Beam.Install.Construction.stageSharedLibraries
      (targetLibs.map (fun path => targetWorkspace / ".lake/build" / System.FilePath.mk path))
      (root / s!"runtimes/{idx}") "bin"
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
