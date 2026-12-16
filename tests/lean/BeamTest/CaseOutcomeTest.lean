/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import BeamTest.Assert
import BeamTest.Fixture

/-! How the engine judges a case's result: a known bug must be the case's only failure. -/

namespace BeamTest.CaseOutcomeTest

open BeamTest.Assert

private def bug : Facts := { level := .inprocess, bug? := some ("R1", "the known failure") }

private def fails (message : String) : IO Unit := throw (IO.userError message)

/-- Through the real cleanup bracket, the expected failure is a known bug only when cleanup
succeeds. A failed cleanup fails the case, even when its own text contains the expected failure. -/
@[beam_case inprocess "engine.outcome.known-bug-cleanup"]
def knownBugCleanup : IO Unit := do
  let expected := Fixture.withFixtureCleanup (fails "the known failure")
  requireEq "with a clean cleanup" (bug.outcome (← observeCase (expected (pure ())))).1 "known-bug"
  let (outcome, detail) := bug.outcome (← observeCase (expected (fails "cleanup after the known failure")))
  requireEq "with a failed cleanup" outcome "fail"
  require s!"the detail names the cleanup failure: {detail}" (detail.contains "cleanup also failed")
  -- What a nested check reports stays with it.
  let (_, issues) ← observeCase do
    discard <| observeCase (Fixture.withFixtureCleanup (pure ()) (fails "inner cleanup"))
  requireEq "outer issues" issues #[]

end BeamTest.CaseOutcomeTest
