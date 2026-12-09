/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import BeamTest.Case
import Beam.LSP.Todo
import BeamTest.Assert

open BeamTest.Assert.Pure

/-!
The lexical `sorry` fallback scanner. Char literals and raw strings must not desynchronize it.
`Todo/BasicTest.lean` owns the request semantics through a live LSP session.
-/

namespace BeamTest.LSP.Requests.Todo.ScannerTest

private def sorries (source : String) : Array (Beam.LSP.Todo.TodoKind × Lean.Lsp.Range) :=
  (Beam.LSP.Todo.scanSourceTokenSorries source).map fun item => (item.kind, item.range)

private def range (line startCharacter endCharacter : Nat) : Lean.Lsp.Range :=
  { start := { line, character := startCharacter }, «end» := { line, character := endCharacter } }

def literals : Except String Unit := do
  -- Without the char rule, `'"'` opens a string that ends at the next quote, exposing `sorry`.
  require "char literal '\"' does not swallow the following string"
    (sorries "def q : Char := '\"'\ndef m : String := \"do not sorry here\"\n").isEmpty
  require "escaped char literal '\\'' does not swallow the following string"
    (sorries "def e : Char := '\\''\ndef m : String := \"sorry\"\n").isEmpty
  require "raw strings do not produce false sorries"
    (sorries "def a := r\"sorry\"\ndef b := r#\"sorry \"still\" sorry\"#\n").isEmpty
  -- Positive control for the rows above: a prime identifier is not a char literal.
  let found := sorries "def x' := sorry\ndef r := sorry\n"
  require s!"prime identifier and real sorry tokens keep their exact ranges, got {repr found}"
    (found == #[(.sorry, range 0 10 15), (.sorry, range 1 9 14)])

def pureCases : Array (Case (Unit → Except String Unit)) := #[
  ⟨"lsp.todo-scanner", fun () => literals⟩
]

end BeamTest.LSP.Requests.Todo.ScannerTest
