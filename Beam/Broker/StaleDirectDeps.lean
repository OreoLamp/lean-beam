/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import Lean
import Beam.Broker.DocumentState
import Beam.JsonFields

open Lean

namespace Beam.Broker

/-!
Data used by the supported sync/readiness path to explain stale direct dependencies after a failed
diagnostics barrier.

This is intentionally scoped to the sync/readiness recovery path rather than exposed as a standalone
dependency-inspection surface.
-/

/-- One typed recovery action emitted by broker sync/save errors, rendered per transport surface. -/
inductive RecoveryStep where
  | save (path : String)
  | refresh (path : String)
  deriving BEq, Repr

namespace RecoveryStep

/-- Quote one shell argument. Paths of ordinary characters keep the familiar double-quoted form;
anything else is single-quoted with embedded quotes escaped, so no character is interpreted. -/
private def shellArgument (text : String) : String :=
  let ordinary := !text.isEmpty && text.toList.all fun (c : Char) =>
    c.isAlphanum || "/._-+@%:,=".toList.contains c
  if ordinary then s!"\"{text}\"" else "'" ++ text.replace "'" "'\\''" ++ "'"

/-- The step as a POSIX shell command for CLI users. -/
def toCliString : RecoveryStep → String
  | .save path => s!"lean-beam save {shellArgument path}"
  | .refresh path => s!"lean-beam refresh {shellArgument path}"

/-- The step as an MCP tool call with its exact JSON arguments (the caller adds `workspace`). -/
def toMcpString : RecoveryStep → String
  | .save path => s!"lean_save {(Json.mkObj [("path", toJson path)]).compress}"
  | .refresh path =>
      s!"lean_sync {(Json.mkObj [("path", toJson path), ("refresh", toJson true)]).compress}"

end RecoveryStep

instance : ToJson RecoveryStep where
  toJson
    | .save path => Json.mkObj [("action", toJson "save"), ("path", toJson path)]
    | .refresh path => Json.mkObj [("action", toJson "refresh"), ("path", toJson path)]

instance : FromJson RecoveryStep where
  fromJson? j := do
    Beam.requireOnlyJsonFields "recovery step" #["action", "path"] j
    let action ← j.getObjValAs? String "action"
    let path ← j.getObjValAs? String "path"
    match action with
    | "save" => pure (.save path)
    | "refresh" => pure (.refresh path)
    | other => throw s!"unrecognized recovery action '{other}'"

structure StaleDirectDepHint where
  module : String
  path : String
  needsSave : Bool
  deriving Inhabited

def staleDirectDepHintJson (hint : StaleDirectDepHint) : Json :=
  Json.mkObj [
    ("module", toJson hint.module),
    ("path", toJson hint.path),
    ("needsSave", toJson hint.needsSave)
  ]

def staleSyncErrorData
    (targetPath : String)
    (hints : Array StaleDirectDepHint)
    (completionBlockingDiagnostics : Array SyncBlockingDiagnostic := #[]) : Json :=
  let saveHints := hints.filter (·.needsSave)
  let recoveryPlan : Array RecoveryStep :=
    (saveHints.map fun hint => .save hint.path) ++
    #[.refresh targetPath]
  Json.mkObj [
    ("targetPath", toJson targetPath),
    ("staleDirectDeps", Json.arr <| hints.map staleDirectDepHintJson),
    ("saveDeps", Json.arr <| saveHints.map (fun hint => toJson hint.path)),
    ("completionBlockingDiagnostics", toJson completionBlockingDiagnostics),
    ("recoveryPlan", Json.arr <| recoveryPlan.map toJson)
  ]

/--
Stale direct dependencies of a target whose last successful barrier was at `targetLastSyncEventSeq`.

A dependency is stale only when its observed source change or saved checkpoint is newer than that
boundary. A successful barrier establishes that the worker's loaded imports were current, and a
worker opened later loads its imports through `lake setup-file`, which rebuilds out-of-date
dependencies from disk; opening records the open event as the boundary. An unsaved dependency edit
older than the boundary is therefore not stale for this target. `needsSave` is set when the
dependency's current source differs from its latest saved (or initially synced) content and changed
after its latest save.
-/
def collectStaleDirectDepHints
    (imports : Array String)
    (targetLastSyncEventSeq : Nat)
    (history : DocumentState.ModuleHistories)
    : Array StaleDirectDepHint :=
  imports.foldl (init := #[]) fun hints moduleName =>
    match history.get? moduleName with
    | some moduleHistory =>
        let contentMatchesSaved :=
          match moduleHistory.lastLakeTraceHash?, moduleHistory.lastSavedLakeTraceHash? with
          | some currentHash, some savedHash => currentHash == savedHash
          | _, _ => false
        let needsSave :=
          !contentMatchesSaved &&
          moduleHistory.lastSaveEventSeq < moduleHistory.lastTextChangeEventSeq
        if moduleHistory.lastTextChangeEventSeq > targetLastSyncEventSeq ||
            moduleHistory.lastSaveEventSeq > targetLastSyncEventSeq then
          hints.push {
            module := moduleName
            path := moduleHistory.path
            needsSave
          }
        else
          hints
    | none =>
        hints

end Beam.Broker
