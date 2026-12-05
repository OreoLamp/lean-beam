/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import BeamTest.LSP.Scenario

open Lean
open BeamTest.LSP.Scenario

namespace BeamTest.LSP.Handle

/-- Check the semantic result of a mint before using the returned handle. -/
def requireStoredHandle (label : String) (result : Beam.LSP.RunAt.Result) :
    ScenarioM Beam.LSP.RunAt.Handle := do
  unless result.success do
    throw <| IO.userError s!"{label}: expected handle-minting request to succeed, got {(toJson result).compress}"
  let some handle := result.handle?
    | throw <| IO.userError s!"{label}: expected stored handle"
  pure handle

end BeamTest.LSP.Handle
