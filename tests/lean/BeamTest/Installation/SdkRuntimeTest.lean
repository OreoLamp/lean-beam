/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import BeamTest.Case
import Beam.Cli.Installation
import BeamTest.Cli.Support

/-! Bundled SDK runtime admission and Beam's compiled compiler revision. -/

open Lean
open BeamTest.Assert (failureMessage require requireFailure requireJsonNull requireJsonString requireFieldAbsent)
open BeamTest.Fixture (symlink snapshot withScratchDir)
open BeamTest.Cli.Support

namespace BeamTest.Installation.SdkRuntimeTest

-- The native compiler-origin check must not accidentally become a loaded-runtime query.
elab "#check_beam_compiler_literal" : command => do
  let some (.defnInfo declaration) := (← Lean.getEnv).find? `Beam.compiledCompilerRevision
    | throwError "missing compiled Beam identity"
  match declaration.value with
  | Lean.Expr.lit (Lean.Literal.strVal revision) =>
      unless revision == Lean.githash do throwError "incorrect frozen compiler revision"
  | _ => throwError "Beam compiler revision must be an elaborated literal, independent of the loaded runtime"

  for (label, compiled, loaded, selected, expected) in [
      ("matching revisions", "a", "a", "a", true),
      ("stale compiled revision", "stale", "a", "a", false),
      ("foreign loaded runtime", "a", "foreign", "a", false),
      ("foreign selected compiler", "a", "a", "foreign", false),
      ("missing revisions", "", "", "", false)] do
    unless Beam.compilerRevisionsMatch compiled loaded selected == expected do
      throwError "compiler revision agreement failed for {label}; expected {expected}"

#check_beam_compiler_literal

@[beam_case pure "installation.sdk-runtime-admission"]
private def checkSdkRuntimeAdmission : Except String Unit := do
  let layout : Beam.Installation.Bundled.Layout := { root := "/sdk" }
  let p : Beam.Installation.Bundled.Provenance := {
    schemaVersion := 3
    sourceCommit := "beam-source"
    buildId := "build-one"
    payloadHash := "payload-one"
    components := {
      frontends := {
        cli := "bin/lean-beam"
        mcp := "bin/lean-beam-mcp"
        compilerRevision := Lean.githash
      }
      license := "LICENSE"
      targets := #[{
        lean := "bin/lean", daemon := "bin/beam-daemon", plugin := "lib/beam-plugin"
        toolchain := "SDK compiler version", compilerRevision := Lean.githash
        leanVersion := "SDK compiler version", lakeVersion := "Lake version"
      }]
    }
    artifacts := #["bin/lean-beam", "bin/lean-beam-mcp", "bin/beam-daemon", "lib/beam-plugin", "LICENSE"].map
      fun path => { source := path, destination := path, hash := String.ofList (List.replicate 64 'a') }
  }
  let compiled : Beam.BuildInfo.Identity := {
    compilerRevision := Lean.githash, sourceRevision := p.sourceCommit, buildId := p.buildId
  }
  let validate := Beam.Installation.Bundled.validateProvenance (layout.home / "provenance.json") compiled Lean.githash
  discard <| (validate p).mapError (·.message)
  let refused (label reason : String) (result : Except Beam.Installation.Bundled.ResolutionError Unit) := do
    let error ← BeamTest.Assert.Pure.requireErr label result
    BeamTest.Assert.Pure.require s!"{label} was refused for the wrong reason: {error.message}"
      (error.message.contains reason)
  for (label, invalid) in [("unknown schema", { p with schemaVersion := 0 }),
      ("missing payload digest", { p with payloadHash := "" }),
      ("replaced build", { p with buildId := "replacement-build" })] do
    refused label "schema or Beam build generation does not match this executable" (validate invalid)
  for revision in ["stale-compiler", ""] do
    refused s!"compiled compiler revision {revision.quote}"
      "compiled-against and loaded Lean compiler revisions do not match"
      (Beam.Installation.Bundled.validateProvenance (layout.home / "provenance.json")
        { compiled with compilerRevision := revision } Lean.githash p)

end BeamTest.Installation.SdkRuntimeTest
