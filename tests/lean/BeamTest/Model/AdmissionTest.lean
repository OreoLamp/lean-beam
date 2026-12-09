/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import BeamTest.Case
import BeamModel.AdmissionLaws

import BeamTest.Assert

namespace BeamTest.Model.AdmissionTest

open Beam.Broker.DocumentAdmission

private def accepted (result : Except Conflict α) : Except String α :=
  result.mapError fun conflict => s!"unexpected {repr conflict}"

open BeamTest.Assert.Pure (require)

private def rejects (state : State) (permit : Permit) (conflict : Conflict) : Bool :=
  match state.check permit with | .error actual => actual == conflict | .ok () => false

private def accepts (state : State) (permit : Permit) : Bool :=
  match state.check permit with | .ok () => true | .error _ => false

def runTests : Except String Unit := do
  let (state, old) ← accepted <| State.empty.admit "Main"
  let (state, owner) ← accepted <| state.admit "Main"
  let (state, other) ← accepted <| state.admit "Other"
  let state ← accepted <| state.reserve owner
  require "reservation rejects an earlier admission" (rejects state old .closing)
  require "reservation retains its owner" (accepts state owner)
  require "reservation preserves another document" (accepts state other)
  require "reservation rejects new admissions"
    (match state.admit "Main" with | .error .closing => true | _ => false)
  let state := state.release owner
  require "old admission stays invalid after scope exit" (rejects state old .stale)
  let (state, retry) ← accepted <| state.admit "Main"
  require "retry has a fresh identity" (retry != owner && retry != old)
  let state ← accepted <| state.reserve retry
  let state := (state.release owner).release old
  require "old cleanup preserves a retry's ownership" (state.isClosing "Main")
  require "old cleanup preserves another document" (accepts state other)
  let state := state.retire
  require "retirement revokes the closing owner" (rejects state retry .stale)
  require "retirement revokes other outstanding admissions" (rejects state other .stale)
  let (state, replacement) ← accepted <| state.admit "Main"
  let state ← accepted <| state.reserve replacement
  let state := (state.release retry).release other
  require "retired cleanup cannot clear replacement" (state.isClosing "Main")
  let state := state.release replacement
  require "completed scopes retain no path entries" state.entries.isEmpty
  let (state, delayed) ← accepted <| state.admit "Main"
  let (state, closer) ← accepted <| state.admit "Main"
  let state := (state.fence closer).release closer
  require "ordinary close or refresh fences delayed work" (rejects state delayed .stale)
  require "final delayed scope releases its entry" (state.release delayed).entries.isEmpty

def pureCases : Array (Case (Unit → Except String Unit)) := #[
  ⟨"model.admission.schedules", fun () => runTests⟩
]

end BeamTest.Model.AdmissionTest
