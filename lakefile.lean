/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import Lake

open Lake DSL
open System

package "beam" where
  enableArtifactCache := true
  restoreAllArtifacts := true
  buildDir := if (get_config? beamToolchain) == some "true" then
    ".lake/toolchain-build" else ".lake/build"
  moreLinkArgs := if System.Platform.isWindows then #["-ladvapi32"] else #[]
  moreLeanArgs := if (get_config? beamToolchain) == some "true" then
    #["-Dweak.beam.toolchain=true",
      "-Dweak.beam.buildId=" ++ (get_config? beamBuildId).getD "",
      "-Dweak.beam.sourceRevision=" ++ (get_config? beamSourceRevision).getD ""] else #[]

/-- The revision of the Lean runtime loaded by the selected Lake process. -/
script beamToolchainCompilerId do
  IO.println Lean.githash
  return 0

/-- Stage a complete runtime library without modifying an existing destination in place. -/
private def stageBeamSharedLibrary (src dst : FilePath) : IO Unit := do
  let bytes ← IO.FS.readBinFile src
  let alreadyStaged ← try
    let metadata ← dst.symlinkMetadata
    pure <| metadata.type == .file && (← IO.FS.readBinFile dst) == bytes
  catch
    | .noFileOrDirectory .. => pure false
    | e => throw e
  unless alreadyStaged do
    IO.FS.createDirAll (dst.parent.getD ".")
    let tmp := FilePath.mk s!"{dst}.beam-stage-{← IO.Process.getPID}-{← IO.monoNanosNow}.tmp"
    try
      IO.FS.withFile tmp .writeNew fun handle => handle.write bytes
      IO.FS.rename tmp dst
    catch e =>
      try removeFileIfExists tmp catch _ => pure ()
      throw e

/-- Link the selected Lean/Lake shared libraries and stage their exact runtime dependencies. -/
target beamSharedRuntime (pkg) : Dynlib := do
  let lean ← getLeanInstall
  let dstDir := pkg.buildDir / if System.Platform.isWindows then "bin" else "lib/lean"
  let lake := (LakeInstall.ofLean lean).sharedDynlib
  let copies ← (lake.deps.push lake).mapM fun lib => do
    let dst := dstDir / nameToSharedLib lib.name true
    let input ← inputBinFile lib.path
    input.mapM fun source => do
      -- These are already-built SDK inputs; stage them without adding duplicate split-library
      -- stubs to Lake's artifact cache.
      stageBeamSharedLibrary source dst
  return (Job.collectArray copies).map fun _ => lake

/-- Executables use a sibling lib/lean directory; standalone targets retain that layout privately.
Test executables link the same shared runtime: each would otherwise carry its own static copy of
Lean and Lake, about 120 MB. On Windows Lake links Lean dynamically only into an executable with
`supportInterpreter`; any other would carry a second, static Lean runtime beside the DLL's and
crash. So every executable linking this runtime sets `supportInterpreter`, at least on Windows. -/
def beamSharedRuntimeLinkArgs : Array String :=
  if System.Platform.isWindows then #[]
  else if System.Platform.isOSX then #["-Wl,-rpath,@loader_path/../lib/lean"]
  else #["-Wl,-rpath,$ORIGIN/../lib/lean"]

/-- Construction input only: the exact staged SDK libraries, never a directory search. -/
script beamSharedRuntimeFiles do
  let lean ← getLeanInstall
  let lake := (LakeInstall.ofLean lean).sharedDynlib
  let directory := if System.Platform.isWindows then "bin" else "lib/lean"
  IO.println (Lean.toJson <| (lake.deps.push lake).map fun lib =>
    directory ++ "/" ++ nameToSharedLib lib.name true).compress
  return 0

/-- The clang resource directory for `compiler` from the SDK's `named` one. Resource headers work
only with their own clang major, so a directory named for a major, in clang's own `lib/clang/<major>`
layout, stands for the SDK's `lib/clang`: the compiler's major comes from beside it. Any other
directory is used as named. -/
private def resourceDirFor (compiler named : FilePath) : FetchM FilePath := do
  let some major := named.fileName | return named
  unless major.isNat do return named
  let own ← IO.Process.output { cmd := compiler.toString, args := #["-print-resource-dir"] }
  unless own.exitCode == 0 do
    error s!"cannot read the clang version of {compiler}: {own.stderr}"
  let some packaged := (FilePath.mk own.stdout.trimAscii.toString).fileName
    | error s!"{compiler} printed no resource directory"
  if packaged == major then return named
  let sibling := named.withFileName packaged
  unless ← (sibling / "include" / "x86intrin.h").pathExists do
    error s!"Lean's packaged clang is clang {packaged}, but BEAM_NATIVE_CLANG_RESOURCE_DIR names \
      clang {major}'s resource headers ({named}) and {sibling} has no include/x86intrin.h: \
      install clang {packaged}'s resource headers there"
  return sibling

/-- Compile native helpers with the selected Lean compiler and native SDK headers. -/
private def buildNativeObject (pkg : Package) (name : String) (dir : FilePath := "Beam" / "Native") :
    FetchM (Job FilePath) := do
  let srcFile := pkg.dir / dir / (name ++ ".c")
  let oFile := pkg.buildDir / "native" / (name ++ ".o")
  let srcTarget ← inputTextFile srcFile
  let lean ← getLeanInstall
  let includeDir ← getLeanIncludeDir
  let compiler ← getLeanCc
  -- Lean's packaged generated-C sysroot contains no OS headers. These helpers call OS APIs,
  -- so retain the selected compiler/configuration flags with its native system header search.
  let (nativeFlags, _) := lean.ccFlags.foldl (init := ((#[] : Array String), false))
    fun (flags, skipNext) flag =>
      if skipNext then (flags, false)
      else if flag == "--sysroot" || (flag == "-isystem" && System.Platform.isWindows) then
        -- The full Windows SDK supplies clang intrinsics too. Including the packaged subset
        -- as well makes stdatomic.h's include_next hit a second copy with the same include guard.
        (flags, true)
      else if flag == "-nostdinc" || flag.startsWith "--sysroot=" then (flags, false)
      else (flags.push flag, false)
  let sdkFlags ← if System.Platform.isOSX then do
    let sdk ← IO.Process.output { cmd := "xcrun", args := #["--show-sdk-path"] }
    unless sdk.exitCode == 0 do error s!"cannot locate the native Apple SDK: {sdk.stderr}"
    pure #["-isysroot", sdk.stdout.trimAscii.toString]
  else if System.Platform.isWindows then do
    -- Lean's Windows package ships neither clang's intrinsic headers nor C runtime and OS headers.
    -- Both come from a full MinGW-w64 clang install, named by the caller: Lake puts the packaged
    -- compiler first on PATH, so a `clang` lookup here would only find that compiler.
    let required := "native Windows builds need a full MinGW-w64 clang install, for example \
      MSYS2 clang64: set BEAM_NATIVE_CLANG_RESOURCE_DIR to its `clang --print-resource-dir` and \
      BEAM_NATIVE_SYSTEM_INCLUDE_DIRS to a JSON array of its include directories, \
      for example [\"C:/msys64/clang64/include\"]"
    let some resourceDir ← IO.getEnv "BEAM_NATIVE_CLANG_RESOURCE_DIR" | error required
    let resourceDir ← resourceDirFor compiler (← IO.FS.realPath (FilePath.mk resourceDir))
    unless ← (resourceDir / "include" / "x86intrin.h").pathExists do
      error s!"BEAM_NATIVE_CLANG_RESOURCE_DIR has no include/x86intrin.h: {resourceDir}; {required}"
    let systemIncludes : Array String ← match ← IO.getEnv "BEAM_NATIVE_SYSTEM_INCLUDE_DIRS" with
      | none => error required
      | some value => match Lean.Json.parse value >>= Lean.fromJson? with
        | .ok directories => pure directories
        | .error message => error s!"invalid BEAM_NATIVE_SYSTEM_INCLUDE_DIRS: {message}"
    if systemIncludes.isEmpty then error required
    -- Resolve caller-relative SDK paths before both compilation and buildO's argument trace.
    let systemIncludes ← systemIncludes.mapM fun directory => do
      unless ← (FilePath.mk directory).isDir do
        error s!"native Windows system include directory does not exist: {directory}"
      return (← IO.FS.realPath (FilePath.mk directory)).toString
    pure (#["-resource-dir", resourceDir.toString, "-nostdlibinc"] ++
      systemIncludes.flatMap fun directory => #["-idirafter", directory])
  else pure #[]
  buildO oFile srcTarget #[] (nativeFlags ++ sdkFlags ++ #["-I", includeDir.toString, "-fPIC"]) compiler
    (extraDepTrace := do
      addLeanTrace
      addPureTrace compiler.toString "compiler"
      pure BuildTrace.nil)


target beamControlDirObj (pkg) : FilePath := buildNativeObject pkg "control_dir"
target beamProcessJobObj (pkg) : FilePath := buildNativeObject pkg "process_job"
/-- Test-only filesystem fixtures (symbolic links, FIFOs, mode bits); see its source. -/
target beamTestFixtureObj (pkg) : FilePath :=
  buildNativeObject pkg "fixture" ("tests" / "lean" / "BeamTest" / "Native")
target beamTestPeerObj (pkg) : FilePath :=
  buildNativeObject pkg "peer" ("tests" / "lean" / "BeamTest" / "Native")

/-- Policy included in diagnostics is a real build input, including for incremental builds. -/
target beamInstallerPolicy (pkg) : Unit := do
  let inputs ← (#[("validated-lean-toolchains" : FilePath), "compatible-lean-release-lines"]).mapM fun file =>
    inputBinFile (pkg.dir / file)
  return (Job.collectArray inputs).map fun _ => ()

lean_lib Beam where
  defaultFacets := #[`shared]
  extraDepTargets := #[`beamInstallerPolicy]
  moreLinkObjs := #[beamControlDirObj, beamProcessJobObj]

/-- Declared after `Beam`, whose root also covers these modules: Lake assigns a module to the last
declared library that builds it. Owning them here makes a library that imports the plugin, such as
`BeamPrivateSaveGate`, link `beam_Beam_LSP` on Windows, where a DLL resolves every symbol when linked. -/
lean_lib Beam.LSP where
  globs := #[.andSubmodules `Beam.LSP]
  defaultFacets := #[`shared]
  -- Darwin otherwise records the absolute build path as the dylib install name, so identical
  -- sources built in different directories would differ. The plugin is only loaded by path.
  moreLinkArgs := if System.Platform.isOSX then
    #["-Wl,-install_name,@rpath/" ++ nameToSharedLib "beam_Beam_LSP"] else #[]

lean_lib BeamTest where
  srcDir := "tests/lean"
  moreLinkObjs := #[beamTestFixtureObj]

/-- Non-shipped save-finalization regression plugin. -/
lean_lib BeamPrivateSaveGate where
  srcDir := "tests/lean"
  globs := #[.one `BeamPrivateSaveGate]
  defaultFacets := #[`shared]

lean_lib BeamModel where
  srcDir := "model"

lean_exe "beam-test-engine" where
  srcDir := "tests/lean"
  root := `BeamTest.Engine
  supportInterpreter := System.Platform.isWindows
  moreLinkLibs := #[beamSharedRuntime]
  moreLinkArgs := beamSharedRuntimeLinkArgs

/-- The scripted stand-in process cases start (see `BeamTest.Peer`). -/
lean_exe "beam-test-peer" where
  srcDir := "tests/lean"
  root := `BeamTest.Peer
  moreLinkObjs := #[beamTestPeerObj]
  moreLinkArgs := if System.Platform.isWindows then #["-lws2_32"] else #[]

/-- Everything `process`-level and higher tests start or load: shipped executables, test fixture
executables and plugins. `beam-test` builds it only when it selects such tests. -/
target beamTestProducts : Unit := do
  let exes := #[`«beam-cli», `«beam-daemon», `«lean-beam-mcp», `«beam-cli-fixture», `«beam-daemon-fixture»,
    `«beam-lake-helper-client-fixture», `«beam-installation-construction-fixture»,
    `«beam-installation-stage-fixture»]
  let mut jobs : Array (Job Unit) := #[]
  for name in exes do
    let some exe ← findLeanExe? name | error s!"beamTestProducts: unknown executable {name}"
    jobs := jobs.push ((← exe.exe.fetch).map fun _ => ())
  for name in #[`Beam.LSP, `BeamPrivateSaveGate] do
    let some lib ← findLeanLib? name | error s!"beamTestProducts: unknown library {name}"
    jobs := jobs.push ((← (lib.facetCore LeanLib.sharedFacet).fetch).map fun _ => ())
  return Job.mixArray jobs

-- Frozen with the handle API (D5 F1): the runner's `FROZEN` steps run these.
lean_exe "beam-lsp-scenario-test" where
  srcDir := "tests/lean"
  root := `BeamTest.LSP.ScenarioRunner
  supportInterpreter := System.Platform.isWindows
  moreLinkLibs := #[beamSharedRuntime]
  moreLinkArgs := beamSharedRuntimeLinkArgs

lean_exe "beam-lsp-handle-api-test" where
  srcDir := "tests/lean"
  root := `BeamTest.LSP.Handle.ApiTest
  supportInterpreter := System.Platform.isWindows
  moreLinkLibs := #[beamSharedRuntime]
  moreLinkArgs := beamSharedRuntimeLinkArgs

lean_exe "beam-lsp-handle-restart-test" where
  srcDir := "tests/lean"
  root := `BeamTest.LSP.Handle.RestartTest
  supportInterpreter := System.Platform.isWindows
  moreLinkLibs := #[beamSharedRuntime]
  moreLinkArgs := beamSharedRuntimeLinkArgs

lean_exe "beam-lsp-handle-lifecycle-test" where
  srcDir := "tests/lean"
  root := `BeamTest.LSP.Handle.LifecycleTest
  supportInterpreter := System.Platform.isWindows
  moreLinkLibs := #[beamSharedRuntime]
  moreLinkArgs := beamSharedRuntimeLinkArgs

lean_exe "beam-lsp-nested-handle-failure-test" where
  srcDir := "tests/lean"
  root := `BeamTest.LSP.Handle.NestedHandleFailureTest
  supportInterpreter := System.Platform.isWindows
  moreLinkLibs := #[beamSharedRuntime]
  moreLinkArgs := beamSharedRuntimeLinkArgs

/-- Workload measurements outside every suite (see `BeamTest.LSP.Bench`). -/
lean_exe "beam-lsp-bench" where
  srcDir := "tests/lean"
  root := `BeamTest.LSP.Bench
  supportInterpreter := System.Platform.isWindows
  moreLinkLibs := #[beamSharedRuntime]
  moreLinkArgs := beamSharedRuntimeLinkArgs

lean_exe "beam-daemon" where
  root := `Beam.Broker.ServerMain
  supportInterpreter := true
  moreLinkLibs := #[beamSharedRuntime]
  moreLinkArgs := beamSharedRuntimeLinkArgs

lean_exe "lean-beam-mcp" where
  root := `Beam.Mcp.ServerMain
  supportInterpreter := true
  moreLinkLibs := #[beamSharedRuntime]
  moreLinkArgs := beamSharedRuntimeLinkArgs

@[default_target]
lean_exe "beam-cli" where
  root := `Beam.Cli.Main
  supportInterpreter := System.Platform.isWindows
  moreLinkLibs := #[beamSharedRuntime]
  moreLinkArgs := beamSharedRuntimeLinkArgs

lean_exe "beam-install-runtime" where
  root := `Beam.Install.Main

lean_exe "beam-installation-construction-fixture" where
  srcDir := "tests/lean"
  root := `BeamTest.Installation.ConstructionFixture
  supportInterpreter := System.Platform.isWindows
  moreLinkLibs := #[beamSharedRuntime]
  moreLinkArgs := beamSharedRuntimeLinkArgs

lean_exe "beam-cli-fixture" where
  srcDir := "tests/lean"
  root := `BeamTest.Broker.CliFixture
  supportInterpreter := System.Platform.isWindows
  moreLinkLibs := #[beamSharedRuntime]
  moreLinkArgs := beamSharedRuntimeLinkArgs

lean_exe "beam-daemon-fixture" where
  srcDir := "tests/lean"
  root := `BeamTest.Broker.DaemonFixture
  supportInterpreter := true
  moreLinkLibs := #[beamSharedRuntime]
  moreLinkArgs := beamSharedRuntimeLinkArgs

lean_exe "beam-lake-helper-client-fixture" where
  srcDir := "tests/lean"
  root := `BeamTest.Broker.LakeHelperClientFixture
  supportInterpreter := System.Platform.isWindows
  moreLinkLibs := #[beamSharedRuntime]
  moreLinkArgs := beamSharedRuntimeLinkArgs

lean_exe "beam-installation-stage-fixture" where
  srcDir := "tests/lean"
  root := `BeamTest.Installation.StageFixture
  supportInterpreter := System.Platform.isWindows
  moreLinkLibs := #[beamSharedRuntime]
  moreLinkArgs := beamSharedRuntimeLinkArgs
