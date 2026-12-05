/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import BeamTest.LSP.Scenario

namespace BeamTest.LSP.Scenario.MctsProofFixture

def path : System.FilePath := "tests/scenario/docs/MctsProof.lean"

/-- Split the conjunction at the end of the fixture's `:= by` header. -/
def rootProbe : SendRunAtSpec :=
  { line := 0, character := 83, text := "constructor", storeHandle := true }

end BeamTest.LSP.Scenario.MctsProofFixture
