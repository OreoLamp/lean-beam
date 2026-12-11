/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import BeamTest.Case
import BeamTest.LSP.Requests.Support

open Lean
open BeamTest.LSP.Scenario
open BeamTest.LSP.Requests.Support

namespace BeamTest.LSP.Requests.Search.BasicTest

private def invalidParamsJson : Json :=
  Json.mkObj [("code", toJson "invalidParams")]

def checkSearchImported : ScenarioM Unit := do
  let doc ← openDoc "tests/scenario/docs/SimpleProof.lean"
  syncDoc doc

  let exact : Beam.LSP.Search.Result ← awaitResponseAs
    (← sendSearch doc { query := "Nat.add_comm" })
  let some first := exact.hits[0]?
    | throw <| IO.userError "search imported: expected Nat.add_comm hit"
  unless first.name == "Nat.add_comm" && first.kind == .theorem &&
      first.module?.any (·.startsWith "Init.") do
    throw <| IO.userError s!"search imported exact: unexpected first hit {(toJson first).compress}"

  let tokenized : Beam.LSP.Search.Result ← awaitResponseAs
    (← sendSearch doc { query := "nat add comm" })
  unless tokenized.hits.any (·.name == "Nat.add_comm") do
    throw <| IO.userError
      s!"search imported tokenized: expected Nat.add_comm, got {(toJson tokenized).compress}"

  closeDoc doc

def checkSearchLocal : ScenarioM Unit := do
  let doc ← openDoc "tests/scenario/docs/RunAtPlaceholders.lean"
  syncDoc doc

  let thmRes : Beam.LSP.Search.Result ← awaitResponseAs
    (← sendSearch doc { query := "termSorry" })
  unless thmRes.hits.any (fun h => h.name == "termSorry" && h.kind == .theorem) do
    throw <| IO.userError s!"search local theorem: unexpected result {(toJson thmRes).compress}"

  let defRes : Beam.LSP.Search.Result ← awaitResponseAs
    (← sendSearch doc { query := "termHole" })
  unless defRes.hits.any (fun h => h.name == "termHole" && h.kind == .def) do
    throw <| IO.userError s!"search local def: unexpected result {(toJson defRes).compress}"

  changeDoc doc { line := 0, character := 0, insert := "private def localPrivateSearchHelper : Nat := 7\n" }
  syncDoc doc
  let privRes : Beam.LSP.Search.Result ← awaitResponseAs
    (← sendSearch doc { query := "localPrivateSearchHelper" })
  unless privRes.hits.any (fun h => h.name == "localPrivateSearchHelper" && h.kind == .def) do
    throw <| IO.userError s!"search local private def: unexpected result {(toJson privRes).compress}"
  if privRes.hits.any (fun h => h.name.contains "_private") then
    throw <| IO.userError s!"search local private def leaked raw private name: {(toJson privRes).compress}"

  closeDoc doc

def checkSearchFiltering : ScenarioM Unit := do
  let doc ← openDoc "tests/scenario/docs/SimpleProof.lean"
  syncDoc doc

  let res : Beam.LSP.Search.Result ← awaitResponseAs (← sendSearch doc {
    query := "add"
    modulePrefix? := some "Init.Data.Nat"
    kind? := some .theorem
  })
  if res.hits.isEmpty then
    throw <| IO.userError "search filtering: expected non-empty Init.Data.Nat theorems"
  for hit in res.hits do
    unless hit.kind == .theorem do
      throw <| IO.userError s!"search filtering: wrong kind in {(toJson hit).compress}"
    unless hit.module?.any (fun m => m == "Init.Data.Nat" || m.startsWith "Init.Data.Nat.") do
      throw <| IO.userError s!"search filtering: wrong module in {(toJson hit).compress}"
    if hit.name.contains "._" then
      throw <| IO.userError s!"search filtering: leaked internal name {(toJson hit).compress}"

  closeDoc doc

def checkSearchTruncation : ScenarioM Unit := do
  let doc ← openDoc "tests/scenario/docs/SimpleProof.lean"
  syncDoc doc

  let res : Beam.LSP.Search.Result ← awaitResponseAs (← sendSearch doc {
    query := "add"
    limit? := some 3
  })
  unless res.hits.size == 3 && res.truncated && res.totalMatches > 3 do
    throw <| IO.userError s!"search truncation: unexpected result {(toJson res).compress}"

  closeDoc doc

def checkSearchInvalidParams : ScenarioM Unit := do
  let doc ← openDoc "tests/scenario/docs/SimpleProof.lean"
  syncDoc doc

  expectErrorContains (← sendSearch doc { query := "   " }) invalidParamsJson
  expectErrorContains (← sendSearch doc { query := "Nat", limit? := some 0 }) invalidParamsJson
  expectErrorContains (← sendSearch doc { query := "Nat", limit? := some 51 }) invalidParamsJson

  closeDoc doc

def checkSearchStaleVersion : ScenarioM Unit := do
  let doc ← openDoc "tests/scenario/docs/SimpleProof.lean"
  syncDoc doc

  expectContentModified (← sendSearch doc { version? := some 0, query := "Nat.add_comm" })

  closeDoc doc

def run : ScenarioM Unit := do
  checkSearchImported
  checkSearchLocal
  checkSearchFiltering
  checkSearchTruncation
  checkSearchInvalidParams
  checkSearchStaleVersion

/-- One Lean server with the Beam plugin runs this family. -/
@[beam_case inprocess "lsp.search" needs "lean-worker"]
def case : IO Unit := BeamTest.LSP.Scenario.run run

end BeamTest.LSP.Requests.Search.BasicTest
