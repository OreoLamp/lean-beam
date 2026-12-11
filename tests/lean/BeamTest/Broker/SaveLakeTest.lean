/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import Beam.Broker.Server
import BeamTest.Broker.ClientUtil
import BeamTest.Fixture
import BeamTest.Assert
import BeamTest.Broker.WorkerFixture
import BeamTest.Case

/-!
A Beam save, then real Lake, over a real Lean worker: Lake rebuilds an unchanged consumer of a
saved provider, and trusts a save made under an inherited search path. That Lake replays a saved
trace across toolchains is `tests/py/test_save_replay.py`.
-/

open Lean Beam.Broker BeamTest.Assert BeamTest.Fixture BeamTest.Broker.ClientUtil

namespace BeamTest.Broker.SaveLakeTest

private def lakefile := "name = \"w\"\ndefaultTargets = [\"W\"]\n[[lean_lib]]\nname = \"W\"\n"

/-- A built project of `files`, before the broker opens any document. -/
private def withBuiltProject (stem : String) (files : List (String × String))
    (check : System.FilePath → ServerRuntime → IO Unit)
    (childEnv : System.FilePath → Array (String × Option String) := fun _ => #[]) : IO Unit :=
  WorkerFixture.withWorkerRuntime stem (fun root => do
      for (path, text) in ("lakefile.toml", lakefile) :: files do writeFixtureFile root path text
      WorkerFixture.lake root #["build"])
    check childEnv

/-- Every file Lake built for `W.<leaf>`: outputs, trace and output hashes. -/
private def moduleFiles (root : System.FilePath) (leaf : String) : IO (Array System.FilePath) := do
  let mut found := #[]
  for tree in [root / ".lake" / "build" / "lib" / "lean" / "W", root / ".lake" / "build" / "ir" / "W"] do
    if ← tree.isDir then
      for entry in ← tree.readDir do
        if entry.fileName.startsWith (leaf ++ ".") then found := found.push entry.path
  pure found

private def contents (paths : Array System.FilePath) : IO (Array ByteArray) :=
  paths.mapM IO.FS.readBinFile

private def save (server : ServerRuntime) (path : String) : IO SaveOleanResult := do
  IO.ofExcept <| fromJson? (← requireResponseResult "saveOlean" (← WorkerFixture.call server (.saveOlean { path })))

/-- A save invalidates the provider's output hashes, so an ordinary incremental Lake build rebuilds,
and here fails, an unchanged consumer of a weakened provider. A `module` provider writes more
outputs. -/
private def hashInvalidation (moduleProvider : Bool) : IO Unit := do
  let (provider, consumer) := if moduleProvider then ("ModuleProvider", "ModuleConsumer")
    else ("Provider", "Consumer")
  let header := if moduleProvider then "module\n\n" else ""
  let visibility := if moduleProvider then "@[expose] public " else ""
  let theoremVisibility := if moduleProvider then "public " else ""
  let source (proof : String) :=
    s!"{header}namespace {provider}\n{visibility}def value : Nat := 7\n" ++
      s!"{theoremVisibility}theorem value_eq : {proof}\nend {provider}\n"
  withBuiltProject s!"save-lake-hashes-{provider}"
    [("W.lean", s!"import W.{consumer}\n"), (s!"W/{provider}.lean", source "value = 7 := rfl"),
      (s!"W/{consumer}.lean",
        s!"import W.{provider}\nexample : {provider}.value = 7 := {provider}.value_eq\n")]
    fun root server => do
      let consumerFiles := #[root / "W" / s!"{consumer}.lean"] ++ (← moduleFiles root consumer)
      let consumerBefore ← contents consumerFiles
      require "the build leaves provider output hashes for Lake to trust"
        ((← moduleFiles root provider).any (·.extension == some "hash"))
      let olean := root / ".lake" / "build" / "lib" / "lean" / "W" / s!"{provider}.olean"
      let oleanBefore ← IO.FS.readBinFile olean
      -- Change only the provider source, before its first open in Beam.
      IO.FS.writeFile (root / "W" / s!"{provider}.lean") (source "True := by trivial")
      let saved ← save server s!"W/{provider}.lean"
      if moduleProvider then
        require "a module save writes its server, private and IR outputs"
          (saved.oleanServer?.isSome && saved.oleanPrivate?.isSome && saved.ir?.isSome && saved.irSig?.isSome)
      -- Otherwise Lake would rebuild the provider itself, and the verdict below would say nothing.
      require "the save wrote the provider checkpoint"
        (saved.olean == olean.toString && (← IO.FS.readBinFile olean) != oleanBefore)
      require "the save changed the consumer" ((← contents consumerFiles) == consumerBefore)
      -- An ordinary incremental build: no clean, forced rebuild or hash repair precedes the verdict.
      let verdict ← WorkerFixture.runLake root #["build", s!"W.{consumer}"]
      require s!"Lake reused the unchanged consumer of a weakened provider:\n{verdict.stdout}{verdict.stderr}"
        (verdict.exitCode != 0 && ((verdict.stdout ++ verdict.stderr).toLower.splitOn "type mismatch").length > 1)

@[beam_cases inprocess needs "lean-worker"]
def hashInvalidationCases : Array (Case (IO Unit)) := #[
  ⟨"broker.save-lake.hash-invalidation", hashInvalidation false⟩,
  ⟨"broker.save-lake.module-hash-invalidation", hashInvalidation true⟩
]

/-- A save under an inherited `LEAN_PATH` that repeats the project's own library directory, as
under `lake env lean-beam serve`, records the import basis Lake trusts: after an edit that makes
`W.B`'s built outputs stale, only the saved checkpoint satisfies `--no-build`, including after a
refresh and a second save. -/
@[beam_case inprocess "broker.save-lake.inherited-search-path" needs "lean-worker"]
def inheritedSearchPath : IO Unit :=
  withBuiltProject "save-lake-search-path"
    [("W.lean", "import W.B\n"), ("W/A.lean", "def a : Nat := 1\n"), ("W/B.lean", "import W.A\ndef b : Nat := a\n")]
    (childEnv := fun root => #[("LEAN_PATH", some (root / ".lake" / "build" / "lib" / "lean").toString)])
    fun root server => do
      let olean := root / ".lake" / "build" / "lib" / "lean" / "W" / "B.olean"
      let oleanBefore ← IO.FS.readBinFile olean
      IO.FS.writeFile (root / "W" / "B.lean") "import W.A\ndef b : Nat := a + 1\n"
      discard <| save server "W/B.lean"
      let first ← olean.metadata
      require "the first save wrote the checkpoint" ((← IO.FS.readBinFile olean) != oleanBefore)
      discard <| requireResponseResult "refreshFile" (← WorkerFixture.call server (.refreshFile { path := "W/B.lean" }))
      let saved ← save server "W/B.lean"
      -- Publication renames a freshly written file into place, so a save that published is newer.
      require "the save after refresh published no checkpoint"
        (saved.olean == olean.toString && (← olean.metadata).modified != first.modified)
      let trusted ← WorkerFixture.runLake root #["build", "--no-build", "W.B"]
      require s!"Lake does not trust the saved checkpoint:\n{trusted.stdout}{trusted.stderr}"
        (trusted.exitCode == 0)

end BeamTest.Broker.SaveLakeTest
