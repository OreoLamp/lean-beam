/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import BeamTest.Assert
import BeamTest.Case

/-! The IO assertion helpers that other cases rely on to reject the wrong outcome. -/

namespace BeamTest.AssertTest

open BeamTest.Assert

/-- `requireFailure` accepts only a failure for the stated reason. -/
def requireFailureReason : IO Unit := do
  requireFailure "expected reason" "marker" (throw (IO.userError "has marker inside") : IO Unit)
  let rejectedSuccess ← (requireFailure "success" "marker" (pure () : IO Unit)).toBaseIO
  require "a succeeding action passed requireFailure" (rejectedSuccess matches .error _)
  let rejectedReason ←
    (requireFailure "reason" "marker" (throw (IO.userError "other cause") : IO Unit)).toBaseIO
  require "a failure for another reason passed requireFailure" (rejectedReason matches .error _)

def runtimeCases : Array (Case (IO Unit)) := #[
  ⟨"assert.require-failure", requireFailureReason⟩
]

end BeamTest.AssertTest
