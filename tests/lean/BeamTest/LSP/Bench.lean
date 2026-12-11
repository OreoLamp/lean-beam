/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import BeamTest.Fixture
import BeamTest.LSP.Scenario.ParallelGrindBatchTest
import BeamTest.LSP.Scenario.SearchWorkloadReport
import BeamTest.LSP.Scenario.StressTest

/-!
Workload measurements against a live Lean server with the Beam plugin. They belong to no suite:
run them by hand from the repository root, for example
`lake build beam-lsp-bench && lake env .lake/build/bin/beam-lsp-bench search-workload 100 20260311`.
-/

namespace BeamTest.LSP.Bench

def usage : String :=
  "usage: beam-lsp-bench (search-workload [PLAYOUTS [SEED]] | stress | parallel-grind)"

def run : List String → IO UInt32
  | "search-workload" :: args => do BeamTest.LSP.Scenario.SearchWorkloadReport.main args; pure 0
  | ["stress"] => do BeamTest.LSP.Scenario.StressTest.main; pure 0
  | ["parallel-grind"] => do BeamTest.LSP.Scenario.ParallelGrindBatchTest.main; pure 0
  | _ => do IO.eprintln usage; pure 2

/-- A bench's gate directories live in its own temporary scratch root. -/
def main (args : List String) : IO UInt32 :=
  BeamTest.Fixture.withTemporaryScratchRoot (run args)

end BeamTest.LSP.Bench

def main := BeamTest.LSP.Bench.main
