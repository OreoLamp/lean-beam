/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import BeamTest.Case
import BeamTest.Broker.WorkerFixture
import BeamTest.Broker.ClientUtil

/-! Save admission verdicts require the worker's loaded imports, irrespective of transport. -/
namespace BeamTest.Broker.SaveAdmissionTest

open Beam.Broker
open BeamTest.Fixture BeamTest.Broker.ClientUtil
open WorkerFixture (call withWorkerRuntime)

private def buildLakeTarget (root : System.FilePath) (target : String) : IO Unit := do
  let out ← IO.Process.output {
    cmd := "env"
    args := #["LAKE_ARTIFACT_CACHE=false", "lake", "--no-cache", "build", target]
    cwd := root.toString
  }
  if out.exitCode != 0 then
    throw <| IO.userError s!"failed to build {target} in {root}\n{out.stderr}"

def checkStandaloneSaveRefusal : IO Unit :=
  withWorkerRuntime "save-nonmodule" copySaveProjectFixture fun root server => do
    IO.FS.writeFile (root / "StandaloneSaveSmoke.lean") "def standalone : Nat := 7\n"
    discard <| expectOk (← call server (.syncFile { path := "StandaloneSaveSmoke.lean" }))
    expectErrCode (← call server (.saveOlean { path := "StandaloneSaveSmoke.lean" }))
      "saveTargetNotModule"

def checkStaleBarrier : IO Unit :=
  withWorkerRuntime "save-stale-barrier" copySaveProjectFixture fun root server => do
    buildLakeTarget root "SaveSmoke/A.lean"
    IO.FS.writeFile (root / "SaveSmoke" / "B.lean") "def bVal : Nat := \"broken\"\n"
    let path := "SaveSmoke/A.lean"
    for (label, payload) in #[
        ("sync_file", .syncFile { path }),
        ("save_olean", .saveOlean { path }),
        ("close-save", .close { path, saveArtifacts? := some true })
      ] do
      let response ← call server payload
      expectErrCode response "syncBarrierIncomplete"
      discard <| requireFileProgress s!"{label} terminal response" response

def checkStaleSaveTrace : IO Unit :=
  withWorkerRuntime "save-stale-trace" copySaveProjectFixture fun root server => do
    buildLakeTarget root "SaveSmoke/A.lean"
    let path := "SaveSmoke/A.lean"
    discard <| expectOk (← call server (.syncFile { path }))
    writeSaveWarningFile root "-- broker stream stale trace"
    expectErrCode (← call server (.saveOlean { path })) "saveTraceStale"

def workerCases : Array (Case (IO Unit)) := #[
  ⟨"broker.save-verdict.nonmodule", checkStandaloneSaveRefusal⟩,
  ⟨"broker.save-verdict.stale-barrier", checkStaleBarrier⟩,
  ⟨"broker.save-verdict.stale-trace", checkStaleSaveTrace⟩
]

end BeamTest.Broker.SaveAdmissionTest
