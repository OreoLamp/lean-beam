/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import BeamTest.Case
import Beam.Broker.Protocol
import BeamTest.Assert

/-! The broker orders Lean locations before applying a reference limit. -/

open Lean
open BeamTest.Assert.Pure

namespace BeamTest.Broker.ReferencesTest

def ordering : Except String Unit := do
  let requestUri := "file:///repo/Z.lean"
  let early : Lsp.Location := {uri := requestUri, range := {
    start := {line := 1, character := 0}, «end» := {line := 1, character := 5}
  }}
  let late : Lsp.Location := {early with range := {
    start := {line := 9, character := 0}, «end» := {line := 9, character := 3}
  }}
  let other := {early with uri := "file:///repo/A.lean"}
  let unordered := #[other, late, early]
  let full := Beam.Broker.ReferencesResult.ofLocations requestUri unordered none
  require "unlimited references put the request document first, in range order"
    (full.locations == #[early, late, other] && full.total == 3 && !full.truncated)
  let capped := Beam.Broker.ReferencesResult.ofLocations requestUri unordered.reverse (some 2)
  require "limit keeps the first two sorted references and reports the full count"
    (capped.locations == #[early, late] && capped.total == 3 && capped.truncated)

def pureCases : Array (Case (Unit → Except String Unit)) := #[
  ⟨"broker.references-ordering", fun () => ordering⟩
]

end BeamTest.Broker.ReferencesTest
