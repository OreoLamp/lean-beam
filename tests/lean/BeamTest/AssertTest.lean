/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import BeamTest.Assert
import BeamTest.Case

/-! The IO assertion helpers that other cases rely on to reject the wrong outcome. -/

namespace BeamTest.AssertTest

open Lean BeamTest.Assert

/-- `requireFailure` accepts only a failure for the stated, non-empty reason, and says why it
rejects anything else. -/
@[beam_case inprocess "assert.require-failure"]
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

/-- The value helpers return what they require and name what they rejected. -/
@[beam_case inprocess "assert.value-helpers"]
def valueHelpers : IO Unit := do
  requireEq "equal values" (1 + 1) 2
  require "requireSome returns the value" ((← requireSome "present" (some 3)) == 3)
  let found : Except String Nat := .error "cause"
  require "requireErr returns the error" ((← requireErr "failed" found) == "cause")
  let succeeded : Except String Nat := .ok 3
  let response : Beam.Broker.Response := .errorResult { error := { code := "invalidParams", message := "m" } }
  require "requireErrorCode returns the error"
    ((← requireErrorCode "coded" "invalidParams" response).message == "m")
  let rejections : List (String × IO Unit × String) := [
    ("unequal values", requireEq "unequal" [1] [2], "unequal: expected [2], got [1]"),
    ("a missing value", discard <| requireSome "missing" (none : Option Nat),
      "missing: expected a value, got none"),
    ("a success", discard <| requireErr "succeeded" succeeded, "succeeded: expected an error, got a success"),
    ("another error code", discard <| requireErrorCode "other" "internalError" response,
      s!"other: expected code=internalError, got {(toJson response).compress}")]
  for (input, check, reason) in rejections do
    let message ← failureMessage s!"{input} passed its helper" check
    requireEq s!"{input} was rejected for the stated reason" message reason

end BeamTest.AssertTest
