/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import Lean.Server.FileWorker.RequestHandling
import Beam.LSP.DiagnosticsBarrier
import Beam.LSP.Goals
import Beam.LSP.ImportBasis
import Beam.LSP.RunAt
import Beam.LSP.Save
import Beam.LSP.Search
import Beam.LSP.Todo

open Lean
open Lean.Server

namespace Beam.LSP

/-- One request Beam's plugin serves: its method name and the registration of its handler. -/
structure Registration where
  method : String
  register : IO Unit

/--
Every request the plugin registers, in one table: `initialize` registers exactly these, and tests take
the method list from here. Request implementations and wire types live with the owning request
families under `Beam.LSP.*`.
-/
def registrations : Array Registration := #[
  ⟨RunAt.method, registerLspRequestHandler RunAt.method RunAt.Params RunAt.Result RunAt.handleRunAt⟩,
  ⟨Goals.afterMethod, registerLspRequestHandler Goals.afterMethod Goals.Params Lib.ProofState
    (fun p => Goals.handle p true)⟩,
  ⟨Goals.prevMethod, registerLspRequestHandler Goals.prevMethod Goals.Params Lib.ProofState
    (fun p => Goals.handle p false)⟩,
  ⟨Todo.method, registerLspRequestHandler Todo.method Todo.TodoParams Todo.TodoResult Todo.handleTodo⟩,
  ⟨RunAt.runWithMethod, registerLspRequestHandler RunAt.runWithMethod RunAt.RunWithParams RunAt.Result
    RunAt.handleRunWith⟩,
  ⟨RunAt.releaseHandleMethod, registerLspRequestHandler RunAt.releaseHandleMethod RunAt.ReleaseHandleParams
    Json RunAt.handleReleaseHandle⟩,
  ⟨Save.saveArtifactsMethod, registerLspRequestHandler Save.saveArtifactsMethod Save.SaveArtifactsParams
    Save.SaveArtifactsCompletion Save.handleSaveArtifacts⟩,
  ⟨Save.saveReadinessMethod, registerLspRequestHandler Save.saveReadinessMethod Save.SaveReadinessParams
    Save.SaveReadinessResult Save.handleSaveReadiness⟩,
  ⟨DiagnosticsBarrier.method, registerLspRequestHandler DiagnosticsBarrier.method
    Lean.Lsp.WaitForDiagnosticsParams DiagnosticsBarrier.Result DiagnosticsBarrier.handle⟩,
  ⟨ImportBasis.captureMethod, registerLspRequestHandler ImportBasis.captureMethod ImportBasis.CaptureParams
    ImportBasis.CaptureResult ImportBasis.handleCapture⟩,
  ⟨ImportBasis.checkMethod, registerLspRequestHandler ImportBasis.checkMethod ImportBasis.CheckParams
    ImportBasis.CheckResult ImportBasis.handleCheck⟩,
  ⟨Search.method, registerLspRequestHandler Search.method Search.Params Search.Result Search.handle⟩
]

/-- Root plugin module for Beam's Lean LSP extensions. -/
initialize
  for registration in registrations do registration.register

end Beam.LSP
