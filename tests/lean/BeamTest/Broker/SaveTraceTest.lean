/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
import BeamTest.Case
import Beam.Broker.LakeSave
import BeamTest.Assert
import BeamTest.ExactLeafFixture
import BeamTest.Fixture
import BeamTest.Broker.SaveTraceFixture

/-! Trace preparation refuses before it writes: each refusal leaves the prior trace as it was and
creates no candidate. That target Lake reads a written trace is `tests/py/test_save_trace.py`. -/

open Lean System Beam.Broker
open BeamTest.Assert (require)
open BeamTest.ExactLeafFixture (rejectedAs missingEntry)

namespace BeamTest.Broker.SaveTraceTest

/-- A prepared family with its trace written, then one refused preparation of `candidate`. -/
private def refusal (kind : IO.Error → Bool) (label : String)
    (refused : FilePath → LeanSaveSpec → IO (LeanSaveSpec × IO Unit)) : IO Unit :=
  BeamTest.Fixture.withScratchDir fun root => do
    let spec ← SaveTraceFixture.prepare root
    writePrivateSaveTrace spec
    let prior ← IO.FS.readBinFile spec.tracePath
    let (attempt, restore) ← refused root spec
    try
      rejectedAs kind (writePrivateSaveTrace attempt) label
      if attempt.tracePath != spec.tracePath then
        require s!"{label} created a candidate" !(← attempt.tracePath.pathExists)
      require s!"{label} changed the prior trace" ((← IO.FS.readBinFile spec.tracePath) == prior)
    finally restore

private def unknownSchema : IO.Error → Bool
  | .userError message => message == unsupportedTraceSchemaMessage "unknown trace format"
  | _ => false

@[beam_cases inprocess]
def refusals : Array (Case (IO Unit)) := #[
  ⟨"broker.save-trace.unknown-schema", refusal unknownSchema "an unknown target trace schema" fun root spec =>
    pure ({ spec with
      tracePath := root / "unsupported-schema.trace.candidate"
      traceMetadata := spec.traceMetadata.setObjVal! "schemaVersion" (toJson ("unknown trace format" : String))
    }, pure ())⟩,
  ⟨"broker.save-trace.occupied-candidate",
    refusal (· matches .alreadyExists ..) "an occupied candidate" fun _ spec => pure (spec, pure ())⟩,
  ⟨"broker.save-trace.missing-parent", refusal missingEntry "a missing parent" fun root spec => do
    let parent := root / "missing-private-parent"
    pure ({ spec with tracePath := parent / "Saved.trace.candidate" }, do
      require "trace preparation recreated its parent" !(← parent.pathExists))⟩,
  ⟨"broker.save-trace.missing-output", refusal missingEntry "a missing C output" fun root spec => do
    IO.FS.removeFile spec.cPath
    pure ({ spec with tracePath := root / "missing-output.trace.candidate" }, pure ())⟩
]

end BeamTest.Broker.SaveTraceTest
