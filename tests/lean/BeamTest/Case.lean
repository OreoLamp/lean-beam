/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import Lean.Elab.Term

/-!
Case registration for `beam-fast-test`. A module registers each standalone check with
`@[beam_case suite "id"]` and each parameterized table with `@[beam_cases suite]`; the runner
collects every registration it imports with `beam_cases% suite`. Pure checks have type
`Except String Unit`; the other suites' checks have type `IO Unit`.
-/

open Lean Elab Meta

namespace BeamTest

/-- A named check. The runner determines its prerequisites and invokes its body. -/
structure Case (Check : Type) where
  id : String
  check : Check

/-- The runner's suites, in run order. -/
inductive Suite where
  | pure
  | runtime
  | loopback
  | worker
  deriving BEq, Inhabited

def Suite.name : Suite → String
  | .pure => "pure"
  | .runtime => "runtime"
  | .loopback => "loopback"
  | .worker => "worker"

def Suite.all : Array Suite := #[.pure, .runtime, .loopback, .worker]

/-- A registered declaration: one case named `id?`, or, without it, a table of cases. -/
structure CaseEntry where
  suite : Suite
  id? : Option String
  decl : Name
  deriving Inhabited

initialize caseExtension : SimplePersistentEnvExtension CaseEntry (Array CaseEntry) ←
  registerSimplePersistentEnvExtension {
    addEntryFn := Array.push
    addImportedFn := Array.flatten
  }

private def parseSuite (stx : Ident) : CoreM Suite :=
  match Suite.all.find? (·.name == stx.getId.toString) with
  | some suite => pure suite
  | none =>
      throwErrorAt stx m!"unknown suite `{stx.getId}`; expected one of {Suite.all.map (·.name)}"

private def checkType (suite : Suite) : Expr :=
  if suite == .pure then mkApp2 (mkConst ``Except [0, 0]) (mkConst ``String) (mkConst ``Unit)
  else mkApp (mkConst ``IO) (mkConst ``Unit)

private def register (decl : Name) (suite : Suite) (id? : Option String) (expected : Expr) :
    AttrM Unit := do
  let actual := (← getConstInfo decl).type
  unless ← MetaM.run' (isDefEq actual expected) do
    throwError m!"`{.ofConstName decl}` has type{indentExpr actual}\nbut a `{suite.name}` registration needs{indentExpr expected}"
  modifyEnv (caseExtension.addEntry · { suite, id?, decl })

syntax (name := beam_case) "beam_case " ident ppSpace str : attr
syntax (name := beam_cases) "beam_cases " ident : attr

initialize
  registerBuiltinAttribute {
    name := `beam_case
    descr := "Register a standalone check as one `beam-fast-test` case."
    add := fun decl stx kind => do
      unless kind == .global do throwError "`beam_case` must be global"
      let `(attr| beam_case $suite:ident $id:str) := stx | throwUnsupportedSyntax
      let suite ← parseSuite suite
      register decl suite (some id.getString) (checkType suite)
  }
  registerBuiltinAttribute {
    name := `beam_cases
    descr := "Register a table of parameterized `beam-fast-test` cases."
    add := fun decl stx kind => do
      unless kind == .global do throwError "`beam_cases` must be global"
      let `(attr| beam_cases $suite:ident) := stx | throwUnsupportedSyntax
      let suite ← parseSuite suite
      register decl suite none
        (mkApp (mkConst ``Array [0]) (mkApp (mkConst ``Case) (checkType suite)))
  }

/-- A case as the runner invokes it. -/
abbrev Runnable := Case (Unit → IO Unit)

def Case.ofPure (id : String) (check : Except String Unit) : Runnable := ⟨id, fun () => IO.ofExcept check⟩
def Case.ofIO (id : String) (check : IO Unit) : Runnable := ⟨id, fun () => check⟩
def Case.liftPure (cases : Array (Case (Except String Unit))) : Array Runnable :=
  cases.map fun case => .ofPure case.id case.check
def Case.liftIO (cases : Array (Case (IO Unit))) : Array Runnable :=
  cases.map fun case => .ofIO case.id case.check

/-- Every case registered for `suite` in the imported modules, in no particular order. -/
elab "beam_cases% " suite:ident : term => do
  let suite ← parseSuite suite
  let entries := (caseExtension.getState (← getEnv)).filter (·.suite == suite)
  let parts ← entries.mapM fun entry => do
    let check ← Term.exprToSyntax (mkConst entry.decl)
    match entry.id?, suite == .pure with
    | some id, true => `(#[Case.ofPure $(quote id) $check])
    | some id, false => `(#[Case.ofIO $(quote id) $check])
    | none, true => `(Case.liftPure $check)
    | none, false => `(Case.liftIO $check)
  Term.elabTerm (← `(Array.flatten (#[$parts,*] : Array (Array Runnable)))) none

end BeamTest
