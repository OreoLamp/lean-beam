/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import BeamTest.Case
import BeamTest.Broker.WorkerFixture
import BeamTest.Broker.ClientUtil
import BeamTest.Assert

/-! Save admission refusals: a non-module target, an incomplete sync barrier on every save path,
and a dependency edited since sync. -/
namespace BeamTest.Broker.SaveAdmissionTest

open Beam.Broker
open BeamTest.Assert BeamTest.Fixture BeamTest.Broker.ClientUtil
open WorkerFixture (call withWorkerRuntime)

@[beam_case inprocess "broker.save-verdict.nonmodule" needs "lean-worker"]
def checkStandaloneSaveRefusal : IO Unit :=
  withWorkerRuntime "save-nonmodule" copySaveProjectFixture fun root server => do
    IO.FS.writeFile (root / "StandaloneSaveSmoke.lean") "def standalone : Nat := 7\n"
    discard <| requireResponseResult "syncFile" (← call server (.syncFile { path := "StandaloneSaveSmoke.lean" }))
    discard <| requireErrorCode "saveOlean" "saveTargetNotModule"
      (← call server (.saveOlean { path := "StandaloneSaveSmoke.lean" }))

@[beam_case inprocess "broker.save-verdict.stale-barrier" needs "lean-worker"]
def checkStaleBarrier : IO Unit :=
  withWorkerRuntime "save-stale-barrier" copySaveProjectFixture fun root server => do
    IO.FS.writeFile (root / "SaveSmoke" / "B.lean") "def bVal : Nat := \"broken\"\n"
    let path := "SaveSmoke/A.lean"
    for (label, payload) in #[
        ("sync_file", .syncFile { path }),
        ("save_olean", .saveOlean { path }),
        ("close-save", .close { path, saveArtifacts? := some true })
      ] do
      let response ← call server payload
      discard <| requireErrorCode "response" "syncBarrierIncomplete" response
      discard <| requireFileProgress s!"{label} terminal response" response

/-- A save refused for a stale trace publishes nothing: the module's outputs keep their bytes, and
none appears that was absent. -/
@[beam_case inprocess "broker.save-verdict.stale-trace" needs "lean-worker"]
def checkStaleSaveTrace : IO Unit :=
  withWorkerRuntime "save-stale-trace" copySaveProjectFixture fun root server => do
    let path := "SaveSmoke/A.lean"
    let outputs := ["olean", "ilean", "trace"].map (root / ".lake/build/lib/lean/SaveSmoke" / s!"A.{·}")
    let published := fun () => outputs.mapM fun output => do
      if ← output.pathExists then pure (some (← IO.FS.readBinFile output)) else pure none
    discard <| requireResponseResult "syncFile" (← call server (.syncFile { path }))
    writeSaveWarningFile root "-- broker stream stale trace"
    let before ← published ()
    discard <| requireErrorCode "saveOlean" "saveTraceStale" (← call server (.saveOlean { path }))
    require "a save refused for a stale trace changed the module's published outputs" ((← published ()) == before)

end BeamTest.Broker.SaveAdmissionTest
