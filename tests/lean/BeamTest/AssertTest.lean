/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import BeamTest.Assert
import BeamTest.Case

/-! The IO assertion helpers that other cases rely on to reject the wrong outcome. -/

namespace BeamTest.AssertTest

open BeamTest.Assert

/-- `requireFailure` accepts only a failure for the stated, non-empty reason, and says why it
rejects anything else. -/
def requireFailureReason : IO Unit := do
  let fails (cause : String) : IO Unit := throw (IO.userError cause)
  requireFailure "expected reason" "marker" (fails "has marker inside")
  let rejections : List (String × IO Unit × String) := [
    ("a succeeding action", requireFailure "success" "marker" (pure ()), "success: unexpectedly succeeded"),
    ("a failure for another reason", requireFailure "reason" "marker" (fails "other cause"),
      "reason: expected a failure containing \"marker\", got \"other cause\""),
    ("an empty reason", requireFailure "empty" "" (fails "any cause"),
      "empty: requireFailure needs a non-empty expected reason")]
  for (input, check, reason) in rejections do
    let message ← failureMessage s!"{input} passed requireFailure" check
    require s!"{input} was rejected as {message.quote}, not {reason.quote}" (message == reason)

def runtimeCases : Array (Case (IO Unit)) := #[
  ⟨"assert.require-failure", requireFailureReason⟩
]

end BeamTest.AssertTest
