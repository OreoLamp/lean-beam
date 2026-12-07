/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import Beam.Installation.Components
import BeamTest.Broker.JsonAssert
import BeamTest.Case

/-!
The Lean manifest reader against the checked-in corpus that the native writer materializes. The
native validator reads the same records, so neither validator is the other's oracle.
-/

open Lean BeamTest.Broker.JsonAssert

namespace BeamTest.Installation.ManifestTest

private structure ContractRow where
  name : String
  valid : Bool
  deriving FromJson, BEq

private structure ContractCase extends ContractRow where
  record : Json
  deriving FromJson

/-- Check every record's verdict, after refusing a corpus that cannot show both verdicts. -/
private def validateCorpus (cases : Array ContractCase) : Except String Unit := do
  if cases.isEmpty then throw "manifest corpus materializes no cases"
  unless cases.any (·.valid) do throw "manifest corpus has no accepted case"
  unless cases.any (!·.valid) do throw "manifest corpus has no rejected case"
  for item in cases do
    let accepted : Except String Unit := do
      let components ← item.record.getObjValAs? Beam.Installation.Components "components"
      let artifacts ← item.record.getObjValAs? (Array Beam.Installation.Artifact) "artifacts"
      components.validate artifacts
    unless accepted.isOk == item.valid do throw s!"manifest contract disagreement: {item.name}"

/-- A corpus missing a verdict class is refused by its own guard, not by a record. -/
def corpusGuard : Except String Unit := do
  let accepted : ContractCase := { name := "accepted", valid := true, record := Json.null }
  let rejected : ContractCase := { name := "rejected", valid := false, record := Json.null }
  for (label, cases, expected) in [("empty", #[], "manifest corpus materializes no cases"),
      ("no accepted", #[rejected], "manifest corpus has no accepted case"),
      ("no rejected", #[accepted], "manifest corpus has no rejected case")] do
    let refused := match validateCorpus cases with
      | .error error => error == expected
      | .ok () => false
    Pure.require s!"{label} corpus was not refused by its guard" refused

private def readJson (α) [FromJson α] (path : System.FilePath) : IO α := do
  IO.ofExcept <| Json.parse (← IO.FS.readFile path) >>= fromJson?

/-- The checked-in records carry exactly the declared contract rows, and the reader agrees with each. -/
def corpus : IO Unit := do
  let declared ← readJson (Array ContractRow) "tests/fixtures/installation-manifest-contract.json"
  let cases ← readJson (Array ContractCase) "tests/fixtures/installation-manifest-corpus.json"
  require "the checked-in corpus differs from the declared contract rows"
    (cases.map (·.toContractRow) == declared)
  IO.ofExcept <| (validateCorpus cases).mapError IO.userError

def pureCases : Array (Case (Unit → Except String Unit)) := #[
  ⟨"installation.manifest.corpus-guard", fun () => corpusGuard⟩
]

def runtimeCases : Array (Case (IO Unit)) := #[
  ⟨"installation.manifest.corpus", corpus⟩
]

end BeamTest.Installation.ManifestTest
