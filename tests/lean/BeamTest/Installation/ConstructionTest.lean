/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import Beam.Install.Construction
import BeamTest.Fixture
import BeamTest.Assert
import BeamTest.Case

/-!
Construction rules over scratch trees built here. Which Lake and SDK construction runs is a
process contract owned by `beam-installation-construction-fixture` and its Python driver.
-/

open Beam.Install Beam.Installation BeamTest.Assert BeamTest.Fixture

namespace BeamTest.Installation.ConstructionTest

/-- Bytes covering LF, CR, CRLF, SUB, and high bytes; `payloadDigest` is their SHA-256. -/
private def payload : ByteArray := ⟨#[0, 10, 13, 10, 26, 128, 255]⟩
private def payloadDigest := "9964ecaf94ca6ab1624d2c09efcabc5f9751f1453a01a6b14cc49f35979042ab"
private def revision := String.ofList (List.replicate 40 'a')

private def refused (label expected : String) (action : IO α) : IO Unit := do
  requireEq s!"{label}: reason" (← failureMessage label action) expected

private def unpublished (label : String) (root : System.FilePath) : IO Unit := do
  require s!"{label} published a manifest" (!(← (root / "manifest.json").pathExists))

/-- A staged tree for two targets, plus an unreferenced binary payload. -/
private def stage (root : System.FilePath) : IO Unit := do
  for path in ["libexec/beam-cli", "libexec/lean-beam-mcp", "LICENSE",
      "runtimes/0/daemon", "runtimes/0/plugin", "runtimes/1/daemon", "runtimes/1/plugin"] do
    writeFixtureFile root path s!"fixture bytes for {path}"
  IO.FS.writeBinFile (root / "payload.bin") payload

/-- Two targets whose compilers exist but are never run by finalization. -/
private def members (directory : System.FilePath) : IO Components := do
  let mut targets : Array Target := #[]
  for i in [:2] do
    let relative := s!"sdk-{i}/bin/lean"
    writeFixtureFile directory relative "not executable; construction finalization must not invoke it"
    targets := targets.push {
      lean := (← Beam.resolveExistingPath (directory / relative)).toString
      daemon := s!"runtimes/{i}/daemon", plugin := s!"runtimes/{i}/plugin"
      toolchain := s!"fixture-{i}", compilerRevision := revision
      leanVersion := "fixture Lean", lakeVersion := "fixture Lake"
    }
  pure {
    frontends := { cli := "libexec/beam-cli", mcp := "libexec/lean-beam-mcp", compilerRevision := revision }
    license := "LICENSE", targets
  }

@[beam_case pure "installation.construction.selectors"]
def selectors : Except String Unit := do
  for (toolchain, version) in [("leanprover/lean4:v4.34.0", "4.34.0"),
      ("leanprover/lean4:v4.34.0-rc2", "4.34.0-rc2"), ("leanprover/lean4:v4.34.2", "4.34.2")] do
    Pure.require s!"canonical selector was not parsed: {toolchain}"
      (ToolchainPolicy.canonicalLeanVersion? toolchain == some version)
  for invalid in ["leanprover/lean4:v4.34", "leanprover/lean4:v4.34.0-rc0",
      "leanprover/lean4:v4.34.0-rc01", "leanprover/lean4:v04.34.0", "leanprover/lean4:v4.34.0-beta1",
      "leanprover/lean4-nightly:nightly-2026-08-01", "lean4-stage0"] do
    Pure.require s!"noncanonical selector was accepted: {invalid}"
      (ToolchainPolicy.canonicalLeanVersion? invalid).isNone
  Pure.require "canonical Lean version prefix should use the exact RC"
    (expectedCanonicalLeanVersionPrefix? "leanprover/lean4:v4.34.0-rc2" == some "Lean (version 4.34.0-rc2,")

/-- Shared runtime libraries sit directly in the platform's `directory`, once each. -/
private def sharedRuntimePaths (directory library : String) : Except String Unit := do
  for invalid in [#[], #[s!"{directory}/../escape"], #[s!"{directory}/{library}", s!"{directory}/{library}"],
      #[s!"other/{library}"]] do
    Pure.require s!"invalid shared-runtime paths were accepted: {invalid}" (!validSharedRuntimePaths invalid)
  Pure.require "a declared shared runtime was refused" (validSharedRuntimePaths #[s!"{directory}/{library}"])

@[beam_case pure "installation.construction.shared-runtime-paths" on posix]
def posixSharedRuntimePaths : Except String Unit := sharedRuntimePaths "lib/lean" "libInit_shared.so"

/-- Windows finds a DLL beside the executable that loads it. -/
@[beam_case pure "installation.construction.shared-runtime-paths-windows" on windows]
def windowsSharedRuntimePaths : Except String Unit := sharedRuntimePaths "bin" "libInit_shared.dll"

@[beam_case pure "installation.construction.paths"]
def paths : Except String Unit := do
  for path in ["bin/CON.exe", "bin/Lpt¹.dll", "bin/helper.", "bin/helper ", "bin/plug?in"] do
    Pure.require s!"nonportable inventory path was accepted: {path}" (!relativePath path)

/-- Literal lines from `sha256sum`/`shasum --binary`, including the escaped-filename marker. -/
@[beam_case pure "installation.construction.checksum-output"]
def checksumOutput : Except String Unit := do
  let escaped := "\\" ++ payloadDigest ++ " *a\\\\b\\nc\n"
  for (label, stdout) in [("plain", payloadDigest ++ " *payload.bin\n"), ("escaped", escaped),
      ("stdin", payloadDigest ++ "  -\n")] do
    Pure.require s!"{label} digest line was not read"
      ((Checksum.parseDigest 0 stdout "").toOption == some payloadDigest)
  for (label, stdout, status, message) in [
      ("empty", "", 0, "invalid SHA-256 digest: \"\""),
      ("short", "abc  -\n", 0, "invalid SHA-256 digest: \"abc\""),
      ("bad hex", String.ofList (List.replicate 64 'g') ++ "  -\n", 0, "invalid SHA-256 digest"),
      ("double marker", "\\\\" ++ payloadDigest ++ "  -\n", 0, "invalid SHA-256 digest"),
      ("failed command", payloadDigest ++ "  -\n", 7, "SHA-256 command failed (7): tool stderr")] do
    match Checksum.parseDigest status stdout "tool stderr" with
    | .ok hash => throw s!"{label} checksum output was accepted as {hash}"
    | .error error =>
        Pure.require s!"{label} checksum output was refused for the wrong reason: {error}" (error.startsWith message)

/-- Each checksum tool available on this host hashes the raw bytes of the file `name`; at least one
is available on every supported host. -/
private def checksumTools (name : String) : IO Unit := withScratchDir fun directory => do
  let file := directory / name
  IO.FS.writeBinFile file payload
  let mut used := 0
  for tool in Checksum.tools do
    let some context ← Checksum.probe tool | continue
    require s!"{tool.1} changed the raw-byte digest" ((← context.fileHash file) == payloadDigest)
    used := used + 1
  require "no supported checksum tool is available" (used > 0)

@[beam_case inprocess "installation.construction.checksum-tools"]
def portableChecksumTools : IO Unit := checksumTools "spaced name's.bin"

/-- POSIX names may hold a backslash and a newline, which the tools must escape. -/
@[beam_case inprocess "installation.construction.checksum-tools-escaped-names" on posix]
def escapedChecksumTools : IO Unit := checksumTools "back\\slash\nnewline"

@[beam_case inprocess "installation.construction.generation-digest"]
def generationDigest : IO Unit := do
  let fixture ← IO.ofExcept <| Lean.Json.parse (← IO.FS.readFile "tests/fixtures/installation-digests.json")
  let fixture ← IO.ofExcept <| fixture.getObjVal? "standalone"
  let manifest ← IO.ofExcept <| fixture.getObjValAs? InstallManifest "record"
  let expected ← IO.ofExcept <| fixture.getObjValAs? String "sha256"
  require "standalone installation digest encoding changed" ((← Construction.generation manifest) == expected)
  require "standalone installation digest did not blank its own field"
    ((← Construction.generation { manifest with payloadHash := "ignored" }) == expected)
  for changed in #[
      { manifest with schemaVersion := manifest.schemaVersion + 1 },
      { manifest with sourceCommit := some "different source" },
      { manifest with components := { manifest.components with license := "OTHER-LICENSE" } },
      { manifest with artifacts := manifest.artifacts.modify 0 (fun a => { a with hash := "changed" }) },
      { manifest with artifacts := manifest.artifacts.reverse }] do
    require "standalone installation digest omitted record data or inventory order"
      ((← Construction.generation changed) != expected)

/-- Staging copies one regular output, independently of a cache entry hard-linked to it. -/
@[beam_case inprocess "installation.construction.stage-output"]
def stageOutput : IO Unit := withScratchDir fun directory => do
  let cache := directory / "cache/plugin"
  writeFixtureFile directory "cache/plugin" ""
  IO.FS.writeBinFile cache payload
  let output := directory / "build-output/plugin"
  IO.FS.createDirAll (directory / "build-output")
  IO.FS.hardLink cache output
  let staged := directory / "staged/runtimes/0/plugin"
  Construction.stageOutput output staged
  require "staged output differs from its build output" ((← IO.FS.readBinFile staged) == payload)
  IO.FS.writeFile staged "changed staged output"
  require "writing the staged copy changed the build output or its cache alias"
    ((← IO.FS.readBinFile output) == payload && (← IO.FS.readBinFile cache) == payload)
  symlink "plugin" (directory / "build-output/linked-plugin") .file
  for (label, source) in [("missing", directory / "build-output/absent"),
      ("directory", directory / "build-output"), ("linked", directory / "build-output/linked-plugin")] do
    let message ← failureMessage s!"{label} build output" (Construction.stageOutput source staged)
    require s!"{label} build output was refused for the wrong reason: {message}"
      (message == s!"missing regular construction output: {source}")
  let message ← failureMessage "undeclared shared libraries"
    (Construction.stageSharedLibraries #[] (directory / "staged") "bin")
  require s!"undeclared shared libraries were refused for the wrong reason: {message}"
    (message == "constructed runtime has no declared shared libraries")

/-- Staging keeps the observation error of an output path it cannot inspect, and creates nothing. -/
@[beam_case inprocess "installation.construction.stage-output-observation-errors" needs "unprivileged"]
def stageOutputObservationErrors : IO Unit := withScratchDir fun directory => do
  let refused := fun (label : String) (source : System.FilePath) (expected : IO.Error → Bool) => do
    let staged := directory / s!"staged-{label}"
    match ← (Construction.stageOutput source staged).toBaseIO with
    | .error error => require s!"{label}: staging erased the observation error: {error}" (expected error)
    | .ok _ => throw <| IO.userError s!"{label}: staging accepted an uninspectable output"
    require s!"{label}: rejected staging created an output" (!(← staged.pathExists))
  if System.Platform.isWindows then
    refused "invalid path" (directory / "invalid<leaf") (· matches .otherError ..)
  else
    refused "invalid path" (System.FilePath.mk ((directory / "output").toString ++ "\x00"))
      (· matches .invalidArgument ..)
    IO.FS.createDirAll (directory / "blocked/child")
    BeamTest.Fixture.setModeBits (directory / "blocked") 0o000
    try
      match ← (directory / "blocked/child").symlinkMetadata.toBaseIO with
      | .error (.permissionDenied ..) =>
          refused "denied path" (directory / "blocked/child") (· matches .permissionDenied ..)
      | _ => hostSkip "unprivileged" "host privileges bypass the mode-000 ancestor"
    finally
      BeamTest.Fixture.setModeBits (directory / "blocked") 0o700

/-- An existing `.construction` entry is refused before any build work and left untouched. -/
@[beam_case inprocess "installation.construction.existing-construction-refused"]
def existingConstructionRefused : IO Unit := withScratchDir fun directory => do
  writeFixtureFile directory "existing-dir/.construction/sentinel" "owned elsewhere"
  writeFixtureFile directory "existing-file/.construction" "not a directory"
  writeFixtureFile directory "link-target/sentinel" "link target"
  IO.FS.createDirAll (directory / "existing-link")
  symlink (directory / "link-target") (directory / "existing-link/.construction") .dir
  for (kind, sentinel) in [("dir", "existing-dir/.construction/sentinel"),
      ("file", "existing-file/.construction"), ("link", "link-target/sentinel")] do
    let root := directory / s!"existing-{kind}"
    let before ← IO.FS.readBinFile (directory / sentinel)
    let message ← failureMessage s!"existing {kind}" <|
      Construction.construct directory (directory / "no-sdk") root none ["fixture"]
    require s!"existing {kind} was refused for the wrong reason: {message}"
      (message == s!"refusing to reuse an existing construction directory: {root / ".construction"}")
    require s!"construction modified an existing {kind}" ((← IO.FS.readBinFile (directory / sentinel)) == before)
    unpublished s!"existing {kind}" root

/-- Discarding a build directory removes a toolchain link without following it. -/
@[beam_case inprocess "installation.construction.discard-keeps-linked-toolchain"
    bug "T1-5 N4" "toolchain/lib/lean/Init/Prelude.olean" in windows]
def discardKeepsLinkedToolchain : IO Unit := withScratchDir fun directory => do
  writeFixtureFile directory "toolchain/lib/lean/Init/Prelude.olean" "toolchain bytes"
  let buildDir := directory / "discarded-build"
  IO.FS.createDirAll (buildDir / "lake-home/.lake/build/lib/lean")
  symlink (directory / "toolchain/lib/lean/Init") (buildDir / "lake-home/.lake/build/lib/lean/Init") .dir
  Construction.discardBuildDirectory buildDir
  require "discarded build directory still exists" (!(← buildDir.pathExists))
  require "discarding a build directory deleted the linked toolchain library"
    ((← IO.FS.readFile (directory / "toolchain/lib/lean/Init/Prelude.olean")) == "toolchain bytes")

/-- One generation per membership and provenance, verified in place and after relocation. -/
@[beam_case inprocess "installation.construction.finalize-verify-relocate"]
def finalizeVerifyRelocate : IO Unit := withScratchDir fun directory => do
  let members ← members directory
  let one := directory / "one-target"
  let two := directory / "two-targets"
  stage one
  stage two
  let oneManifest ← Construction.finalize one (some "source") { members with targets := members.targets.extract 0 1 }
  let twoManifest ← Construction.finalize two (some "source") members
  let destinations := oneManifest.artifacts.map (·.destination)
  require s!"inventory lists the wrong files: {destinations}" (destinations == #["LICENSE",
    "libexec/beam-cli", "libexec/lean-beam-mcp", "payload.bin", "runtimes/0/daemon", "runtimes/0/plugin",
    "runtimes/1/daemon", "runtimes/1/plugin"])
  require "inventory sources differ from their destinations"
    (oneManifest.artifacts.all fun artifact => artifact.source == artifact.destination)
  require "inventory changed the raw payload digest"
    (oneManifest.artifacts.any fun artifact => artifact.destination == "payload.bin" && artifact.hash == payloadDigest)
  require "target membership must participate in the generation even when every file is identical"
    (oneManifest.payloadHash != twoManifest.payloadHash)
  require "provenance changes must create another generation"
    ((← Construction.generation { oneManifest with sourceCommit := some "other-source" }) != oneManifest.payloadHash)
  require "an unreferenced plugin file must not add support for another target"
    (oneManifest.components.targets.size == 1)
  discard <| Construction.verify one
  discard <| Construction.verify two
  let prior ← IO.FS.readBinFile (two / "manifest.json")
  refused "manifest rewrite" "refusing to rewrite an existing installation manifest"
    (Construction.finalize two (some "other-source") members)
  require "rejected construction changed a published record" ((← IO.FS.readBinFile (two / "manifest.json")) == prior)
  let relocated := directory / "relocated installation with spaces"
  IO.FS.rename two relocated
  require "relocation changed the installation generation"
    ((← Construction.verify relocated).payloadHash == twoManifest.payloadHash)
  writeFixtureFile relocated "runtimes/0/plugin" "changed bytes"
  refused "modified artifact" "installation files differ from the published inventory"
    (Construction.verify relocated)
  require "failed artifact verification rewrote metadata"
    ((← IO.FS.readBinFile (relocated / "manifest.json")) == prior)

/-- Invalid membership and inventories are refused without publishing a manifest. -/
@[beam_case inprocess "installation.construction.invalid-membership"]
def invalidMembership : IO Unit := withScratchDir fun directory => do
  let members ← members directory
  let some first := members.targets[0]? | throw <| IO.userError "fixture has no first target"
  let invalids : Array (String × Components × String) := #[
    ("empty", { members with targets := #[] }, "installation has no constructed targets"),
    ("duplicate", { members with targets := #[first, first] },
      s!"duplicate target Lean installation: {first.lean}"),
    ("foreign", { members with frontends := { members.frontends with cli := "/foreign/beam-cli" } },
      "component is outside its installation: /foreign/beam-cli"),
    ("missing", { members with frontends := { members.frontends with mcp := "libexec/not-installed" } },
      "component is absent from artifact inventory: libexec/not-installed"),
    ("shared", { members with frontends := { members.frontends with mcp := members.frontends.cli } },
      s!"component path has multiple roles: {members.frontends.cli}")]
  for (name, components, reason) in invalids do
    let root := directory / name
    stage root
    refused name reason (Construction.finalize root none components)
    unpublished name root
  let missing := directory / "missing-target-artifact"
  stage missing
  IO.FS.removeFile (missing / "runtimes/1/daemon")
  refused "incomplete second target" "component is absent from artifact inventory: runtimes/1/daemon"
    (Construction.finalize missing none members)
  unpublished "incomplete second target" missing
  let linked := directory / "linked-inventory"
  stage linked
  IO.FS.createDirAll (directory / "empty-link-target")
  symlink (directory / "empty-link-target") (linked / "extra") .dir
  refused "linked inventory" s!"installation contains a symlink or special file: {linked / "extra"}"
    (Construction.finalize linked none members)
  unpublished "linked inventory" linked

/-- A POSIX name may hold a backslash, which is a separator on Windows: the inventory refuses it. -/
@[beam_case inprocess "installation.construction.backslash-membership" on posix]
def backslashMembership : IO Unit := withScratchDir fun directory => do
  let members ← members directory
  let nonportable := directory / "nonportable-inventory"
  stage nonportable
  writeFixtureFile nonportable "literal\\backslash" "not a directory separator on POSIX"
  refused "literal backslash filename" "artifact paths must be normalized relative paths"
    (Construction.finalize nonportable none members)
  unpublished "literal backslash filename" nonportable

end BeamTest.Installation.ConstructionTest
