/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import BeamTest.Case
import Beam.Workspace.Protocol
import BeamTest.Assert

/-! Workspace result wire receipts, independent of lifecycle dispatch. -/

namespace BeamTest.Broker.WorkspaceResultTest

open Lean
open Beam.Workspace
open BeamTest.Assert.Pure

def checkInitResult : Except String Unit := do
  let root : System.FilePath := "/workspace"
  let previous : System.FilePath := "/previous-workspace"
  let reset : InitResult :=
    ⟨"fixture", root, .reset, false, some previous, true⟩
  let set : InitResult :=
    ⟨"fixture", root, .set, false, none, false⟩
  let rawReset := json% {
    workspace_id: "fixture", root: "/workspace", initialized: true, mode: "reset",
    runtime_reused: false, previous_root: "/previous-workspace", invalidated_handles: true
  }
  let rawSet := json% {
    workspace_id: "fixture", root: "/workspace", initialized: true, mode: "set",
    runtime_reused: false, invalidated_handles: false
  }
  for (label, input, expected) in #[("reset", rawReset, reset), ("set", rawSet, set)] do
    requireJsonEq s!"workspace {label} result encoding" (toJson expected) input
    let actual : InitResult ← expectOk s!"workspace {label} result decoding" (fromJson? input)
    require s!"workspace {label} result preserves lifecycle state"
      (actual.workspaceId == expected.workspaceId && actual.root == expected.root &&
        actual.mode == expected.mode && actual.runtimeReused == expected.runtimeReused &&
        actual.previousRoot? == expected.previousRoot? && actual.invalidatedHandles == expected.invalidatedHandles)

def checkListResult : Except String Unit := do
  let root : System.FilePath := "/workspace"
  let raw := json% {workspaces: [{workspace_id: "fixture", root: "/workspace", lean_active: true}]}
  let encoded := toJson ({ workspaces := #[⟨"fixture", root, true⟩] } : ListResult)
  requireJsonEq "workspace list result encoding" encoded raw
  let actual : ListResult ← expectOk "workspace list result decoding" (fromJson? raw)
  let #[entry] := actual.workspaces | throw "workspace list result should have exactly one entry"
  require "workspace list result preserves workspace identity and backend activity"
    (entry.workspaceId == "fixture" && entry.root == root && entry.leanActive)

def checkDropResult : Except String Unit := do
  let raw := json% {workspace_id: "fixture", dropped: true, invalidated_handles: true}
  requireJsonEq "workspace drop result encoding" (toJson (⟨"fixture", true, true, none⟩ : DropResult)) raw
  let actual : DropResult ← expectOk "workspace drop result decoding" (fromJson? raw)
  require "workspace drop result preserves lifecycle state"
    (actual.workspaceId == "fixture" && actual.dropped && actual.invalidatedHandles && actual.reason?.isNone)

def pureCases : Array (Case (Unit → Except String Unit)) := #[
  ⟨"broker.workspace-init-result-wire", fun () => checkInitResult⟩,
  ⟨"broker.workspace-list-result-wire", fun () => checkListResult⟩,
  ⟨"broker.workspace-drop-result-wire", fun () => checkDropResult⟩
]

end BeamTest.Broker.WorkspaceResultTest
