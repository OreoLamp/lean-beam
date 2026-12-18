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
Stale imports over a real Lean worker. A checkpoint is refused unless the imports the worker loaded
still match the files Lake will trust, and a stale dependency yields an ordered recovery plan whose
steps, followed literally, recover or stop at a terminal refusal.
-/

open Lean Beam.Broker BeamTest.Assert BeamTest.Fixture BeamTest.Broker.ClientUtil BeamTest.Broker.ProcessUtil

namespace BeamTest.Broker.SaveImportTest

private def lakefile := "name = \"w\"\ndefaultTargets = [\"W\"]\n[[lean_lib]]\nname = \"W\"\n"

private def writeFiles (root : System.FilePath) (files : List (String × String)) : IO Unit :=
  for (path, text) in files do writeFixtureFile root path text

/-- A built project; the broker opens no document before `check`. -/
private def withProject (stem : String) (files : List (String × String)) (check : System.FilePath → ServerRuntime → IO Unit)
    (config := lakefile) (before : System.FilePath → IO Unit := fun _ => pure ()) : IO Unit :=
  WorkerFixture.withWorkerRuntime stem (fun root => do
      before root
      writeFiles root (("lakefile.toml", config) :: files)
      WorkerFixture.lake root #["build"])
    check

private def ok (server : ServerRuntime) (payload : RequestPayload) : IO Json := do
  requireResponseResult "WorkerFixture" (← WorkerFixture.call server payload)

private def sync (server : ServerRuntime) (path : String) : IO SyncFileResult := do
  requireSyncFileResult s!"sync {path}" (← ok server (.syncFile { path }))

private def errorOf (label : String) (response : Response) : IO Error := do
  let some error := response.error? | throw <| IO.userError s!"{label} unexpectedly succeeded"
  pure error

private def errorSync (label : String) (error : Error) : IO SyncFileResult := do
  requireSyncFileResult label (← IO.ofExcept <| (← requireErrorData label error).getObjVal? "sync")

/-- A checkpoint refused for changed imports names them and plans exactly one refresh. -/
private def refused (label : String) (response : Response) (path : String) (changed : Array String) : IO Error := do
  discard <| requireErrorCode "response" "saveImportsChanged" response
  let error ← errorOf label response
  let data ← requireErrorData label error
  let reported ← IO.ofExcept <| data.getObjValAs? (Array String) "changedImports"
  require s!"{label} named the changed imports {reported}, not exactly {changed}"
    (reported.qsort (· < ·) == changed.qsort (· < ·))
  let plan ← IO.ofExcept <| data.getObjValAs? (Array RecoveryStep) "recoveryPlan"
  require s!"{label} planned the wrong recovery: {repr plan}" (plan == #[.refresh path])
  pure error

/-- Whether Lake would trust `module`'s current outputs without rebuilding them: `--no-build` exits
0, or 3 (Lake's `noBuildCode`) when a rebuild is needed. Any other exit is a failed check. -/
private def lakeTrusts (root : System.FilePath) (module : String) : IO Bool := do
  let output ← WorkerFixture.runLake root #["build", "--no-build", module]
  match output.exitCode with
  | 0 => pure true
  | 3 => pure false
  | code => throw <| IO.userError s!"lake build --no-build {module} exited {code}: {output.stderr}"

private def trusted (root : System.FilePath) (module : String) : IO Unit := do
  require s!"Lake does not trust {module}" (← lakeTrusts root module)

private def untrusted (root : System.FilePath) (module : String) : IO Unit := do
  require s!"Lake trusts {module} despite its changed imports" (!(← lakeTrusts root module))

private def chain (a b : String) : List (String × String) :=
  [("W.lean", "import W.B\n"), ("W/A.lean", a), ("W/B.lean", b)]

/-- Shared built template for the common `W.A` -> `W.B` project, built once and copied per case.
The lock makes the first build exclusive, so concurrent cases cannot build it twice. -/
initialize sharedChainTemplate : Std.Mutex (Option System.FilePath) ← Std.Mutex.new none

private def sharedChainFiles : List (String × String) :=
  [("W.lean", "import W.B\nimport W.ProofB\n"), ("W/A.lean", "def a : Nat := 1\n"),
    ("W/B.lean", "import W.A\ndef b : Nat := a\n"),
    ("W/ProofB.lean", "import W.A\n\ntheorem ta : a = 1 := by\n  rfl\n")]

private def ensureSharedChainTemplate : IO System.FilePath :=
  sharedChainTemplate.atomically do
    if let some existing ← get then
      return existing
    -- Shared by cases, so it outlives any one scratch bracket; the scratch root's owner removes it.
    let root ← createScratchDir
    writeFiles root (("lakefile.toml", lakefile) :: sharedChainFiles)
    WorkerFixture.lake root #["build"]
    set (some root)
    pure root

private def withSharedChain (stem : String) (check : System.FilePath → ServerRuntime → IO Unit) : IO Unit := do
  let template ← ensureSharedChainTemplate
  WorkerFixture.withWorkerRuntime stem (fun root => copyTree template root) check

/-- An import rebuilt outside Beam refuses the importer until a refresh reloads it. -/
@[beam_case inprocess "broker.save-import.external-rebuild" needs "lean-worker"
    bug "T1-5 N3" "external rebuild planned the wrong recovery" in windows]
def externalRebuild : IO Unit :=
  withProject "external-rebuild" (chain "def double (n : Nat) : Nat := n + n\n"
      "import W.A\n\ntheorem dz : double 1 = 2 := rfl\n") fun root server => do
    discard <| sync server "W/B.lean"
    writeFixtureFile root "W/A.lean" "def double (n : Nat) : Nat := n + n + 1\n"
    WorkerFixture.lake root #["build", "W.A"]
    let error ← refused "external rebuild" (← WorkerFixture.call server (.saveOlean { path := "W/B.lean" }))
      "W/B.lean" #["W.A"]
    require "the refusal lost the importer's own save readiness"
      (← errorSync "external rebuild" error).readiness.saveReady
    untrusted root "W.B"
    let refreshed ← requireSyncFileResult "refresh" (← ok server (.refreshFile { path := "W/B.lean" }))
    require "refresh did not elaborate against the rebuilt import" (!refreshed.readiness.saveReady)
    writeFixtureFile root "W/B.lean" "import W.A\n\ntheorem dz : double 1 = 3 := rfl\n"
    discard <| ok server (.saveOlean { path := "W/B.lean" })
    trusted root "W.B"

/-- A transitive import change refuses the importer even when the direct import's olean is unchanged.
Both are named: the direct import's Lake trace records the change in its dependency hash. -/
@[beam_case inprocess "broker.save-import.transitive-unchanged-olean" needs "lean-worker"
    bug "T1-5 N3" "transitive change planned the wrong recovery" in windows]
def transitiveUnchangedOlean : IO Unit :=
  withProject "transitive-unchanged-olean" [("W.lean", "import W.B\n"), ("W/C.lean", "def c : Nat := 1\n"),
      ("W/A.lean", "import W.C\n\ndef aa : Nat := 0\n"), ("W/B.lean", "import W.A\n\ntheorem tc : c = 1 := rfl\n")]
    fun root server => do
      discard <| sync server "W/B.lean"
      let olean := root / ".lake/build/lib/lean/W/A.olean"
      let before ← IO.FS.readBinFile olean
      writeFixtureFile root "W/C.lean" "def c : Nat := 2\n"
      WorkerFixture.lake root #["build", "W.A"]
      require "the direct import's olean changed" ((← IO.FS.readBinFile olean) == before)
      discard <| refused "transitive change" (← WorkerFixture.call server (.saveOlean { path := "W/B.lean" }))
        "W/B.lean" #["W.A", "W.C"]
      untrusted root "W.B"

/-- A legacy importer reaches a private module body through an unchanged direct import trace. -/
@[beam_case inprocess "broker.save-import.legacy-private-body" needs "lean-worker"
    bug "T1-5 N3" "private body planned the wrong recovery" in windows]
def legacyPrivateBody : IO Unit :=
  withProject "legacy-private-body" [("W.lean", "import W.A\n"),
      ("W/C.lean", "module\n\npublic def value : Nat := 0\n"), ("W/B.lean", "module\n\npublic import W.C\n"),
      ("W/A.lean", "import W.B\n\ntheorem p : value = 0 := rfl\n")]
    fun root server => do
      discard <| sync server "W/A.lean"
      let trace := root / ".lake/build/lib/lean/W/B.trace"
      let before ← IO.FS.readBinFile trace
      writeFixtureFile root "W/C.lean" "module\n\npublic def value : Nat := 1\n"
      WorkerFixture.lake root #["build", "W.C", "W.B"]
      require "the direct module import's trace changed" ((← IO.FS.readBinFile trace) == before)
      discard <| refused "private body" (← WorkerFixture.call server (.saveOlean { path := "W/A.lean" }))
        "W/A.lean" #["W.C"]
      untrusted root "W.A"

/-- A namespace split across packages resolves each import to its own package's trace. -/
@[beam_case inprocess "broker.save-import.split-namespace" needs "lean-worker"]
def splitNamespace : IO Unit :=
  withProject "split-namespace"
    [("Shared/Local.lean", "def localValue : Nat := 0\n"),
      ("App.lean", "import Shared.Local\nimport Shared.Remote\n\ntheorem q : localValue = 0 := rfl\n")]
    (config := "name = \"app\"\ndefaultTargets = [\"Local\", \"App\"]\n" ++
      "[[require]]\nname = \"dep\"\npath = \"../dependency\"\n" ++
      "[[lean_lib]]\nname = \"Local\"\nroots = [\"Shared.Local\"]\n[[lean_lib]]\nname = \"App\"\n")
    (before := fun root => writeFiles (root.parent.getD root / "dependency") [
      ("lakefile.toml", "name = \"dep\"\n[[lean_lib]]\nname = \"Remote\"\nroots = [\"Shared.Remote\"]\n"),
      ("Shared/Remote.lean", "def remote : Nat := 1\n")])
    fun root server => do
      discard <| sync server "App.lean"
      writeFixtureFile root "Shared/Local.lean" "def localValue : Nat := 1\n"
      WorkerFixture.lake root #["build", "Shared.Local"]
      discard <| refused "split namespace" (← WorkerFixture.call server (.saveOlean { path := "App.lean" }))
        "App.lean" #["Shared.Local"]
      untrusted root "App"

/-- A refused close-save keeps the previous checkpoint, the document, and its proof handles. -/
@[beam_case inprocess "broker.save-import.rejected-close-save" needs "lean-worker"
    bug "T1-5 N3" "close-save planned the wrong recovery" in windows]
def rejectedCloseSave : IO Unit :=
  withSharedChain "rejected-close-save" fun root server => do
      let version := (← sync server "W/ProofB.lean").version
      let minted ← ok server (.runAt {
        path := "W/ProofB.lean", version? := some version, line := 3, character := 2, text := "skip"
        storeHandle? := some true })
      let handle : Handle ← IO.ofExcept <| minted.getObjValAs? Handle "handle"
      let outputs := ["olean", "ilean", "trace"].map (root / ".lake/build/lib/lean/W" / s!"ProofB.{·}")
      let before ← outputs.mapM IO.FS.readBinFile
      writeFixtureFile root "W/A.lean" "def a : Nat := 1\ndef a2 : Nat := 2\n"
      WorkerFixture.lake root #["build", "W.A"]
      discard <| refused "close-save" (← WorkerFixture.call server
        (.close { path := "W/ProofB.lean", saveArtifacts? := some true })) "W/ProofB.lean" #["W.A"]
      require "a refused close-save replaced the previous checkpoint" ((← outputs.mapM IO.FS.readBinFile) == before)
      let files ← IO.ofExcept <| (← ok server .openDocs).getObjVal? "session" >>= (·.getObjValAs? (Array Json) "files")
      require "a refused close-save closed its document"
        (files.any fun file => (file.getObjValAs? String "path").toOption == some "W/ProofB.lean")
      let continued ← ok server (.runWith { path := "W/ProofB.lean", handle, text := "rfl" })
      require "a refused close-save invalidated its proof handle"
        ((continued.getObjValAs? Bool "success").toOption == some true)

/-- An importer saved after Beam saved its dependency recovers through refresh. T8-2 pins which
refusal the save receives before the refresh. -/
@[beam_case inprocess "broker.save-import.beam-saved-dependency" needs "lean-worker"]
def beamSavedDependency : IO Unit :=
  withSharedChain "beam-saved-dependency" fun root server => do
      discard <| sync server "W/B.lean"
      writeFixtureFile root "W/A.lean" "def a : Nat := 1\ndef a2 : Nat := 2\n"
      discard <| ok server (.saveOlean { path := "W/A.lean" })
      let error ← errorOf "importer save" (← WorkerFixture.call server (.saveOlean { path := "W/B.lean" }))
      require s!"importer save was refused with {error.code}"
        (error.code == "syncBarrierIncomplete" || error.code == "saveImportsChanged")
      discard <| ok server (.refreshFile { path := "W/B.lean" })
      discard <| ok server (.saveOlean { path := "W/B.lean" })
      trusted root "W.B"

/-- Once Beam has saved the changed dependency, a plain sync of the open importer reloads it by
itself, reports that it did, and is save-ready; the next sync is an ordinary one. -/
@[beam_case inprocess "broker.save-import.auto-refresh" needs "lean-worker"]
def autoRefresh : IO Unit :=
  withSharedChain "auto-refresh" fun root server => do
      require "the first sync of the importer reported a refresh" (!(← sync server "W/B.lean").refreshed)
      writeFixtureFile root "W/A.lean" "def a : Nat := 1\ndef a2 : Nat := 2\n"
      discard <| ok server (.saveOlean { path := "W/A.lean" })
      let refreshed ← sync server "W/B.lean"
      require "sync of the importer did not refresh it after its dependency was saved" refreshed.refreshed
      require "the automatically refreshed importer is not save-ready" refreshed.readiness.saveReady
      let settled ← sync server "W/B.lean"
      require "a later sync repeated the refresh report" (!settled.refreshed)
      require "the importer lost save readiness after its refresh" settled.readiness.saveReady
      let explicit ← requireSyncFileResult "explicit refresh"
        (← ok server (.refreshFile { path := "W/B.lean" }))
      require "an explicit refresh reported `refreshed`" (!explicit.refreshed)

/-- Repeated saves with unchanged imports are each accepted. -/
@[beam_case inprocess "broker.save-import.unchanged-imports" needs "lean-worker"]
def unchangedImports : IO Unit :=
  withSharedChain "unchanged-imports" fun root server => do
      for index in [0:3] do
        writeFixtureFile root "W/B.lean"
          s!"import W.A\n\ntheorem ta : a = 1 := rfl\ntheorem t{index} : a + {index} = {index + 1} := rfl\n"
        discard <| ok server (.saveOlean { path := "W/B.lean" })
      trusted root "W.B"

/-- Re-saving an unchanged import under `srcDir` refuses its importer by its publication record alone. -/
@[beam_case inprocess "broker.save-import.source-dir-resave" needs "lean-worker"
    bug "T1-5 N3" "re-saved import planned the wrong recovery" in windows]
def sourceDirResave : IO Unit :=
  withProject "source-dir-resave" [("src/W.lean", "import W.B\n"), ("src/W/A.lean", "def a : Nat := 1\n"),
      ("src/W/B.lean", "import W.A\n\ntheorem ta : a = 1 := rfl\n")]
    (config := "name = \"w\"\ndefaultTargets = [\"W\"]\n[[lean_lib]]\nname = \"W\"\nsrcDir = \"src\"\n")
    fun root server => do
      discard <| sync server "src/W/B.lean"
      let fingerprint := fun () => do
        let trace ← IO.ofExcept <| Json.parse (← IO.FS.readFile (root / ".lake/build/lib/lean/W/A.trace"))
        pure (← IO.ofExcept (trace.getObjVal? "depHash"), ← IO.ofExcept (trace.getObjVal? "outputs"))
      let before ← fingerprint ()
      discard <| ok server (.saveOlean { path := "src/W/A.lean" })
      require "re-saving unchanged W.A changed its trace" ((← fingerprint ()) == before)
      discard <| refused "re-saved import" (← WorkerFixture.call server (.saveOlean { path := "src/W/B.lean" }))
        "src/W/B.lean" #["W.A"]
      discard <| ok server (.refreshFile { path := "src/W/B.lean" })
      discard <| ok server (.saveOlean { path := "src/W/B.lean" })
      trusted root "W.B"

private def goodFiles := chain "def a : Nat := 1\n" "import W.A\ndef b : Nat := a\n"

/-- Edit `W/A.lean` under an open importer; syncing the importer yields the ordered recovery plan. -/
private def changedDependencyPlan (root : System.FilePath) (server : ServerRuntime) (source : String) :
    IO (Array RecoveryStep) := do
  for path in ["W/A.lean", "W/B.lean"] do discard <| sync server path
  writeFixtureFile root "W/A.lean" source
  discard <| ok server (.updateFile { path := "W/A.lean" })
  discard <| sync server "W/A.lean"
  let response ← WorkerFixture.call server (.syncFile { path := "W/B.lean" })
  discard <| requireErrorCode "response" "syncBarrierIncomplete" response
  let error ← errorOf "stale importer sync" response
  let data ← requireErrorData "stale importer sync" error
  require s!"stale importer named the wrong dependencies: {data.compress}"
    ((data.getObjValAs? (Array String) "saveDeps").toOption == some #["W/A.lean"])
  let plan ← IO.ofExcept <| data.getObjValAs? (Array RecoveryStep) "recoveryPlan"
  require s!"stale importer planned the wrong recovery: {repr plan}" (plan == #[.save "W/A.lean", .refresh "W/B.lean"])
  for part in ["stop if a step fails", "save readiness", "confirm cleanup"] do
    require s!"stale importer message omitted {part.quote}: {error.message}" (error.message.contains part)
  pure plan

/-- Follow the plan literally, stopping at the first failed step. -/
private def followPlan (server : ServerRuntime) (plan : Array RecoveryStep) : IO (Array Response) := do
  let mut responses := #[]
  for step in plan do
    let response ← WorkerFixture.call server <| match step with
      | .save path => .saveOlean { path }
      | .refresh path => .refreshFile { path }
    responses := responses.push response
    unless response.ok do break
  pure responses

@[beam_case inprocess "broker.recovery-plan.regular" needs "lean-worker"
    bug "T1-5 N2" "stale importer named the wrong dependencies" in windows]
def recoveryRegular : IO Unit :=
  withSharedChain "recovery-regular" fun root server => do
    let completed ← followPlan server (← changedDependencyPlan root server "def a : Nat := 2\n")
    let #[saved, refreshed] := completed | throw <| IO.userError s!"plan did not run both steps: {completed.size}"
    discard <| requireResponseResult "saved" saved
    let refreshed ← requireSyncFileResult "planned refresh" (← requireResponseResult "refreshed" refreshed)
    require "the planned refresh did not restore save readiness" refreshed.readiness.saveReady

@[beam_case inprocess "broker.recovery-plan.upstream-error" needs "lean-worker"
    bug "T1-5 N2" "stale importer named the wrong dependencies" in windows]
def recoveryUpstreamError : IO Unit :=
  withSharedChain "recovery-upstream-error" fun root server => do
    let completed ← followPlan server (← changedDependencyPlan root server "def a : Nat := \"bad\"\n")
    let #[saved] := completed | throw <| IO.userError s!"plan did not stop at the failed save: {completed.size}"
    discard <| requireErrorCode "saved" "invalidParams" saved
    require "the failed dependency save reported save readiness"
      (!(← errorSync "upstream error" (← errorOf "upstream save" saved)).readiness.saveReady)

/-- An unsupported dependency setup is a terminal refusal; after cleanup, a rebuild recovers. -/
@[beam_case inprocess "broker.recovery-plan.unsupported-save" needs "lean-worker"
    bug "T1-5 N2" "stale importer named the wrong dependencies" in windows]
def recoveryUnsupportedSave : IO Unit := withScratchProject "recovery-unsupported-save" fun root => do
  let config := lakefile ++ "moreLeanArgs = [\"-Dpp.universes=true\"]\n"
  writeFiles root (("lakefile.toml", config) :: goodFiles)
  WorkerFixture.lake root #["build", "W.B"]
  WorkerFixture.withRuntime root fun server => do
    let completed ← followPlan server (← changedDependencyPlan root server "def a : Nat := 2\n")
    let #[saved] := completed | throw <| IO.userError s!"plan did not stop at the refused save: {completed.size}"
    discard <| requireErrorCode "saved" "saveUnsupportedSetup" saved
    let error ← errorOf "unsupported save" saved
    require s!"unsupported save lost its reason: {(← requireErrorData "unsupported save" error).compress}"
      (((← requireErrorData "unsupported save" error).getObjValAs? String "reason").toOption ==
        some "Lake module uses batch-only moreLeanArgs")
    discard <| errorSync "unsupported save" error
  -- The first session has settled; the rebuild precedes the next session.
  WorkerFixture.lake root #["build", "W.A"]
  WorkerFixture.withRuntime root fun server => do
    require "a rebuilt dependency did not make the importer save-ready" (← sync server "W/B.lean").readiness.saveReady

end BeamTest.Broker.SaveImportTest
