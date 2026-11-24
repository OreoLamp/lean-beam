/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import Beam.Broker.Protocol
import Beam.LSP.Todo

open Lean

/-
CLI request builders. Each builds a typed broker request directly; MCP argument names, defaults,
and validation live in `Beam.Lean.Operation` and are not shared with the CLI.
-/
namespace Beam.Cli

open Beam.Broker

def leanRunAtRequest
    (path : String)
    (version : Nat)
    (line character : Nat)
    (text : String)
    (storeHandle : Bool := false)
    (profile : Bool := false) : Request := {
  payload := .runAt {
    path
    version? := some version
    line
    character
    text
    storeHandle? := if storeHandle then some true else none
    profile? := if profile then some true else none
  }
}

def leanRunWithRequest
    (path : String)
    (handle : Handle)
    (text : String)
    (linear : Bool := false)
    (profile : Bool := false) : Request := {
  payload := .runWith {
    path
    text
    storeHandle? := some true
    linear? := some linear
    profile? := if profile then some true else none
    handle
  }
}

def leanReleaseRequest (path : String) (handle : Handle) : Request := {
  payload := .release { path, handle }
}

def leanHoverRequest
    (path : String)
    (version : Nat)
    (line character : Nat) : Request := {
  payload := .hover { path, version? := some version, line, character }
}

def leanSignatureHelpRequest
    (path : String)
    (version : Nat)
    (line character : Nat) : Request := {
  payload := .signatureHelp { path, version? := some version, line, character }
}

def leanDefinitionRequest
    (path : String)
    (version : Nat)
    (line character : Nat) : Request := {
  payload := .definition { path, version? := some version, line, character }
}

def leanReferencesRequest
    (path : String)
    (version : Nat)
    (line character : Nat)
    (includeDeclaration : Bool := true) : Request := {
  payload := .references {
    path
    version? := some version
    line
    character
    includeDeclaration? := some includeDeclaration
  }
}

def leanDocumentSymbolsRequest
    (path : String)
    (version : Nat) : Request := {
  payload := .documentSymbols { path, version? := some version }
}

def leanWorkspaceSymbolsRequest
    (query : String) : Request := {
  payload := .workspaceSymbols { query }
}

def leanGoalsRequest
    (path : String)
    (version : Nat)
    (line character : Nat)
    (mode : GoalMode) : Request := {
  payload := .goals { path, version? := some version, line, character, mode? := some mode }
}

def leanTodoRequest
    (path : String)
    (version : Nat)
    (range? : Option Lean.Lsp.Range)
    (kinds? : Option (Array Beam.LSP.Todo.TodoKind)) : Request := {
  payload := .todo {
    path
    version? := some version
    range? := range?.map .chars
    kinds?
  }
}

def leanCloseRequest (path : String) : Request := {
  payload := .close { path }
}

def leanUpdateRequest (path : String) : Request := {
  payload := .updateFile { path }
}

def leanSyncRequest
    (path : String)
    (diagnosticScope : DiagnosticScope) : Request := {
  payload := .syncFile { path, diagnosticScope? := some diagnosticScope }
}

def leanRefreshRequest
    (path : String)
    (diagnosticScope : DiagnosticScope) : Request := {
  payload := .refreshFile { path, diagnosticScope? := some diagnosticScope }
}

def leanSaveRequest
    (path : String)
    (diagnosticScope : DiagnosticScope) : Request := {
  payload := .saveOlean { path, diagnosticScope? := some diagnosticScope }
}

def leanCloseSaveRequest
    (path : String)
    (diagnosticScope : DiagnosticScope) : Request := {
  payload := .close {
    path
    saveArtifacts? := some true
    diagnosticScope? := some diagnosticScope
  }
}

end Beam.Cli
