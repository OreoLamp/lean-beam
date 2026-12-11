/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import BeamTest.Case
import Beam.Broker.DocumentState
import Beam.Broker.StaleDirectDeps
import Beam.Broker.Server
import BeamTest.Assert
import BeamTest.Broker.DocumentFixture

open Beam.Broker
open BeamTest.Assert.Pure

namespace BeamTest.Broker.DocumentStateTest

/-- error: invalid {...} notation, constructor for `DocumentBasis` is marked as private -/
#guard_msgs in
example : DocumentBasis := { version := 1, acceptedSeq := 1 }

/-- error: invalid {...} notation, constructor for `DocState` is marked as private -/
#guard_msgs in
example (doc : DocState) : DocState := { doc with rawSourceHash := 0 }

private def requireDoc (docs : DocumentState.Docs) (uri : String) : Except String DocState :=
  requireSome s!"document state for {uri}" (docs.get? uri)

private def mkDoc (version : Nat := 1) (moduleName? : Option String := none)
    (rawSourceHash : UInt64 := 0) : Except String DocState :=
  DocumentFixture.accepted {
    rawSourceHash, documentHash := rawSourceHash, positionBounds := Thunk.pure (.ofFileMap (Lean.FileMap.ofString "")), lakeTraceHash := default
    textMTime := default, moduleName?
  } version

@[beam_case pure "broker.document-state.tracked-module-name"]
private def checkTrackedModuleName : Except String Unit := do
  let root := System.FilePath.mk "/workspace"
  require "lean module path"
    (DocumentState.trackedModuleName? root (root / "Foo" / "Bar.lean") == some "Foo.Bar")
  require "non-lean file has no module"
    (DocumentState.trackedModuleName? root (root / "Foo" / "Bar.v") == none)
  require "outside root has no module"
    (DocumentState.trackedModuleName? root (System.FilePath.mk "/other/Foo.lean") == none)

private def checkRecordFileProgress : Except String Unit := do
  let uri := "file:///workspace/Foo.lean"
  let docs : DocumentState.Docs := Std.TreeMap.empty.insert uri (← mkDoc)
  let docs := DocumentState.recordFileProgress docs uri (some { updates := 2, done := false })
  let some doc := docs.get? uri
    | throw "recordFileProgress erased existing doc"
  require "recordFileProgress records existing doc progress"
    (doc.fileProgress? == some { updates := 2, done := false })
  let docs := DocumentState.recordFileProgress docs "file:///workspace/Missing.lean" (some {})
  require "recordFileProgress ignores unknown docs" (docs.toList.length == 1)

private def mkSnapshot
    (rawSourceHash : UInt64)
    (moduleName? : Option String := some "Foo") : DocumentState.FileSnapshot := {
  rawSourceHash
  documentHash := rawSourceHash
  positionBounds := Thunk.pure (.ofFileMap (Lean.FileMap.ofString ""))
  lakeTraceHash := default
  textMTime := default
  moduleName?
}

@[beam_case pure "broker.document-state.sync-file-decision-open"]
private def checkSyncFileDecisionOpen : Except String Unit := do
  let uri := "file:///workspace/Foo.lean"
  let decision := DocumentState.syncFileDecision {} uri
    (mkSnapshot 10)
  require "syncFileDecision opens unknown doc" (decision.action == .open)
  require "syncFileDecision open starts at version 1" (decision.version == 1)
  let some doc := decision.docs.get? uri
    | throw "syncFileDecision open did not insert doc"
  require "syncFileDecision open records hash" (doc.rawSourceHash == 10)
  require "syncFileDecision open records module" (doc.moduleName? == some "Foo")

@[beam_case pure "broker.document-state.sync-file-decision-unchanged"]
private def checkSyncFileDecisionUnchanged : Except String Unit := do
  let uri := "file:///workspace/Foo.lean"
  let docs : DocumentState.Docs := Std.TreeMap.empty.insert uri (← mkDoc 5 (some "OldFoo") 10)
  let docs := (DocumentState.markSavedVersion docs {} uri 5 "Foo.lean" 8).docs
  let docs := DocumentState.recordFileProgress docs uri (some { updates := 2, done := true })
  let decision := DocumentState.syncFileDecision docs uri (mkSnapshot 10 (some "Foo"))
  require "syncFileDecision unchanged has no LSP action" (decision.action == .unchanged)
  require "syncFileDecision unchanged preserves version" (decision.version == 5)
  let some doc := decision.docs.get? uri
    | throw "syncFileDecision unchanged erased doc"
  require "syncFileDecision unchanged preserves checkpointed version"
    (doc.checkpointedVersion? == some 5)
  require "syncFileDecision unchanged preserves progress" (doc.fileProgress? == some { updates := 2, done := true })
  require "syncFileDecision unchanged refreshes module" (doc.moduleName? == some "Foo")
  require "syncFileDecision unchanged preserves sync event seq" (doc.lastSyncEventSeq == 8)

@[beam_case pure "broker.document-state.sync-file-decision-change"]
private def checkSyncFileDecisionChange : Except String Unit := do
  let uri := "file:///workspace/Foo.lean"
  let docs : DocumentState.Docs := Std.TreeMap.empty.insert uri (← mkDoc 5 (some "OldFoo") 10)
  let docs := (DocumentState.markSavedVersion docs {} uri 5 "Foo.lean" 8).docs
  let docs := DocumentState.recordFileProgress docs uri (some { updates := 2, done := true })
  let decision := DocumentState.syncFileDecision docs uri (mkSnapshot 11 (some "Foo"))
  require "syncFileDecision changed emits change action" (decision.action == .change)
  require "syncFileDecision changed bumps version" (decision.version == 6)
  let some doc := decision.docs.get? uri
    | throw "syncFileDecision changed erased doc"
  require "syncFileDecision changed records hash" (doc.rawSourceHash == 11)
  require "syncFileDecision changed records module" (doc.moduleName? == some "Foo")
  require "syncFileDecision changed clears checkpointed version" (doc.checkpointedVersion?.isNone)
  require "syncFileDecision changed clears progress" (doc.fileProgress?.isNone)
  require "syncFileDecision changed preserves sync event seq" (doc.lastSyncEventSeq == 8)

private def checkMarkSyncedVersion : Except String Unit := do
  let uri := "file:///workspace/Foo.lean"
  let docs : DocumentState.Docs := Std.TreeMap.empty.insert uri (← mkDoc 3 (some "Foo"))
  let result := DocumentState.markSyncedVersion docs {} uri 3 "Foo.lean" 7
  require "markSyncedVersion applies matching version" result.applied
  let some doc := result.docs.get? uri
    | throw "markSyncedVersion erased existing doc"
  require "markSyncedVersion updates document sync event seq" (doc.lastSyncEventSeq == 7)
  let some history := result.moduleHistory.get? "Foo"
    | throw "markSyncedVersion did not update module history"
  require "markSyncedVersion updates module sync event seq" (history.lastSyncEventSeq == 7)
  require "markSyncedVersion leaves save event seq untouched" (history.lastSaveEventSeq == 0)
  require "markSyncedVersion records baseline text hash" (history.lastRawSourceHash? == some 0)
  require "markSyncedVersion does not count initial text as a change"
    (history.lastTextChangeEventSeq == 0)

  let changedDocs := result.docs.insert uri (← mkDoc 4 (some "Foo") 11)
  let changed := DocumentState.markSyncedVersion changedDocs result.moduleHistory uri 4 "Foo.lean" 8
  require "markSyncedVersion applies changed version" changed.applied
  let some changedHistory := changed.moduleHistory.get? "Foo"
    | throw "changed markSyncedVersion did not update module history"
  require "markSyncedVersion records changed text hash"
    (changedHistory.lastRawSourceHash? == some 11)
  require "markSyncedVersion records text change event seq"
    (changedHistory.lastTextChangeEventSeq == 8)

  let unchangedDocs := changed.docs.insert uri (← mkDoc 5 (some "Foo") 11)
  let unchanged := DocumentState.markSyncedVersion unchangedDocs changed.moduleHistory uri 5 "Foo.lean" 9
  require "markSyncedVersion applies unchanged text version" unchanged.applied
  let some unchangedHistory := unchanged.moduleHistory.get? "Foo"
    | throw "unchanged markSyncedVersion did not update module history"
  require "markSyncedVersion advances sync event on unchanged text"
    (unchangedHistory.lastSyncEventSeq == 9)
  require "markSyncedVersion keeps prior text change event seq for unchanged text"
    (unchangedHistory.lastTextChangeEventSeq == 8)

  let stale := DocumentState.markSyncedVersion result.docs result.moduleHistory uri 2 "Foo.lean" 8
  require "markSyncedVersion rejects stale version" (!stale.applied)
  let some staleDoc := stale.docs.get? uri
    | throw "stale markSyncedVersion erased existing doc"
  require "stale markSyncedVersion keeps sync event seq" (staleDoc.lastSyncEventSeq == 7)

@[beam_case pure "broker.document-state.line-ending-version"]
private def checkLineEndingVersion : Except String Unit := do
  let uri := "file:///workspace/Foo.lean"
  let lf := "def value := 1\n"
  let crlf := "def value := 1\r\n"
  let opened := DocumentState.syncFileDecision {} uri
    (DocumentState.FileSnapshot.ofText lf default (moduleName? := some "Foo"))
  let changed := DocumentState.syncFileDecision opened.docs uri
    (DocumentState.FileSnapshot.ofText crlf default (moduleName? := some "Foo"))
  require "line ending edits still advance the source version"
    (changed.action == .change && changed.version == 2)
  let some doc := changed.docs.get? uri
    | throw "line ending edit erased document state"
  require "source hash retains saved bytes" (doc.rawSourceHash == hash crlf)
  require "worker hash matches Lean's normalized document" (doc.documentHash == hash lf)
  require "Lake trace hash normalizes CRLF" (doc.lakeTraceHash == Lake.Hash.ofText lf && Lake.Hash.ofText lf == Lake.Hash.ofText crlf)

private def checkMarkSavedVersion : Except String Unit := do
  let uri := "file:///workspace/Foo.lean"
  let docs : DocumentState.Docs := Std.TreeMap.empty.insert uri (← mkDoc 4 (some "Foo"))
  let result := DocumentState.markSavedVersion docs {} uri 4 "Foo.lean" 9
  require "markSavedVersion applies matching version" result.applied
  let some doc := result.docs.get? uri
    | throw "markSavedVersion erased existing doc"
  require "markSavedVersion records checkpointed version" (doc.checkpointedVersion? == some 4)
  require "markSavedVersion updates document sync event seq" (doc.lastSyncEventSeq == 9)
  let some history := result.moduleHistory.get? "Foo"
    | throw "markSavedVersion did not update module history"
  require "markSavedVersion updates module sync event seq" (history.lastSyncEventSeq == 9)
  require "markSavedVersion updates module save event seq" (history.lastSaveEventSeq == 9)
  require "markSavedVersion records text hash" (history.lastRawSourceHash? == some 0)
  require "markSavedVersion leaves text change event seq untouched"
    (history.lastTextChangeEventSeq == 0)

  let stale := DocumentState.markSavedVersion result.docs result.moduleHistory uri 3 "Foo.lean" 10
  require "markSavedVersion rejects stale version" (!stale.applied)
  let some staleDoc := stale.docs.get? uri
    | throw "stale markSavedVersion erased existing doc"
  require "stale markSavedVersion keeps sync event seq" (staleDoc.lastSyncEventSeq == 9)

@[beam_case pure "broker.document-state.accepted-basis"]
private def checkAcceptedBasis : Except String Unit := do
  let uri := "file:///workspace/Foo.lean"
  let opened := DocumentState.syncFileDecision {} uri { mkSnapshot 10 with readSeq := 1 }
  let original ← requireDoc opened.docs uri
  let originalBasis := DocumentState.basis original
  require "open captures its accepted version" (originalBasis.version == 1)
  let unchanged := DocumentState.syncFileDecision opened.docs uri { mkSnapshot 10 with readSeq := 3 }
  let unchangedDoc ← requireDoc unchanged.docs uri
  require "unchanged read advances ordering without changing basis"
    (unchangedDoc.syncSnapshotSeq == 3 && DocumentState.basis unchangedDoc == originalBasis)
  let changed := DocumentState.syncFileDecision unchanged.docs uri { mkSnapshot 20 with readSeq := 5 }
  let changedDoc ← requireDoc changed.docs uri
  require "change renews accepted basis"
    (changedDoc.version == 2 && DocumentState.basis changedDoc != originalBasis)
  let superseded := DocumentState.syncFileDecision changed.docs uri { mkSnapshot 30 with readSeq := 4 }
  let supersededDoc ← requireDoc superseded.docs uri
  require "superseded read preserves actual accepted basis"
    (DocumentState.basis supersededDoc == DocumentState.basis changedDoc &&
     supersededDoc.rawSourceHash == 20)
  let reverted := DocumentState.syncFileDecision changed.docs uri { mkSnapshot 10 with readSeq := 6 }
  let revertedDoc ← requireDoc reverted.docs uri
  require "accepted A to B to A does not revive A's identity"
    (revertedDoc.rawSourceHash == original.rawSourceHash &&
     DocumentState.basis revertedDoc != originalBasis &&
     DocumentState.matchBasis reverted.docs uri originalBasis == .superseded (some 3))
  let reopened := DocumentState.syncFileDecision (superseded.docs.erase uri) uri
    { mkSnapshot 10 with readSeq := 7 }
  let reopenedDoc ← requireDoc reopened.docs uri
  require "identical-text reopen renews basis despite equal public version"
    (reopenedDoc.version == original.version && reopenedDoc.rawSourceHash == original.rawSourceHash &&
     DocumentState.basis reopenedDoc != originalBasis)
  require "matching basis is current"
    (DocumentState.matchBasis unchanged.docs uri originalBasis == .current)
  require "advanced basis is superseded"
    (DocumentState.matchBasis changed.docs uri originalBasis == .superseded (some 2))
  require "same-version reopened basis is superseded"
    (DocumentState.matchBasis reopened.docs uri originalBasis == .superseded (some 1))
  require "absent basis is superseded without a current version"
    (DocumentState.matchBasis {} uri originalBasis == .superseded none)
  let replacementProgress := some ({ updates := 17, done := false } : SyncFileProgress)
  for docs in [changed.docs, reopened.docs] do
    let docs := DocumentState.recordFileProgress docs uri replacementProgress
    let guarded := DocumentState.recordFileProgressForBasis docs uri originalBasis
      (some { updates := 99, done := true })
    let doc ← requireDoc guarded uri
    require "old completion preserves updated and same-version reopened progress"
      (doc.fileProgress? == replacementProgress)
    let before ← requireDoc docs uri
    require "refused progress leaves history marks unchanged"
      (doc.lastSyncEventSeq == before.lastSyncEventSeq &&
       doc.checkpointedVersion? == before.checkpointedVersion?)
    let history : DocumentState.ModuleHistories := Std.TreeMap.empty.insert "Foo" {
      path := "Foo.lean", lastSyncEventSeq := 11, lastSaveEventSeq := 9
      lastRawSourceHash? := some 42, lastTextChangeEventSeq := 10
    }
    let marked := DocumentState.markSyncedBasis docs history uri originalBasis "Foo.lean" 99
    require "late sync refuses updated and same-version replacement marks" (!marked.applied)
    let retained ← requireDoc marked.docs uri
    let some retainedHistory := marked.moduleHistory.get? "Foo"
      | throw "refused late sync erased module history"
    require "late sync preserves replacement progress and history"
      (retained.fileProgress? == replacementProgress && retained.lastSyncEventSeq == before.lastSyncEventSeq &&
       retainedHistory.lastSyncEventSeq == 11 && retainedHistory.lastSaveEventSeq == 9 &&
       retainedHistory.lastRawSourceHash? == some 42 && retainedHistory.lastTextChangeEventSeq == 10)
  let marked := DocumentState.markSyncedBasis unchanged.docs {} uri originalBasis "Foo.lean" 21
  require "same acceptance still records a completed sync" marked.applied
  let matchingProgress := some ({ updates := 6, done := true } : SyncFileProgress)
  let progressed := DocumentState.recordFileProgressForBasis unchanged.docs uri originalBasis matchingProgress
  require "unchanged acceptance still records matching progress"
    ((← requireDoc progressed uri).fileProgress? == matchingProgress)

@[beam_case pure "broker.document-state.worker-failure-projection"]
private def checkWorkerFailure : Except String Unit := do
  let uri := "file:///workspace/Foo.lean"
  let sibling := "file:///workspace/Other.lean"
  let snapshot := { (mkSnapshot 10) with readSeq := 10 }
  let opened := DocumentState.syncFileDecision {} uri snapshot
  let original ← requireDoc opened.docs uri
  let expected := DocumentState.basis original
  let docs := (DocumentState.markSavedVersion opened.docs {} uri original.version "Foo.lean" 5).docs
  let docs := DocumentState.recordFileProgress docs uri (some { updates := 3, done := true })
  let docs := docs.insert sibling (← mkDoc 2)
  let error : Error := { code := "workerCrashed", message := "fixture worker stopped" }
  let some failed := DocumentState.recordWorkerErrorForBasis docs uri expected error
    | throw "first current worker failure was ignored"
  let doc ← requireDoc failed uri
  require "failure retains its original acceptance" (DocumentState.basis doc == expected)
  require "failure retains checkpoint and history"
    (doc.checkpointedVersion? == some original.version && doc.lastSyncEventSeq == 5)
  require "failure records its cause" (doc.workerError?.map (·.message) == some error.message)
  require "repeated failures do not establish another transition"
    (DocumentState.recordWorkerErrorForBasis failed uri expected
      { code := "workerExited", message := "later failure" }).isNone
  require "a late error cannot recreate a closed document"
    (DocumentState.recordWorkerErrorForBasis (failed.erase uri) uri expected error).isNone
  let older := DocumentState.syncFileDecision failed uri { snapshot with readSeq := 9 }
  let retained ← requireDoc older.docs uri
  require "an old read cannot recover a failed worker"
    (older.action == .unchanged && DocumentState.basis retained == expected && retained.workerError?.isSome)
  let recovered := DocumentState.syncFileDecision failed uri { snapshot with readSeq := 11 }
  let replacement ← requireDoc recovered.docs uri
  require "same-source recovery reopens without a version change"
    (recovered.action == .reopen && replacement.version == original.version)
  require "recovery has a fresh accepted identity"
    (DocumentState.basis replacement != expected)
  require "recovery preserves the unchanged source's checkpoint association"
    (replacement.checkpointedVersion? == some original.version && replacement.lastSyncEventSeq == 5)
  require "recovery clears obsolete worker progress and error"
    (replacement.workerError?.isNone && replacement.fileProgress?.isNone)
  require "a late old error cannot invalidate the replacement"
    (DocumentState.recordWorkerErrorForBasis recovered.docs uri expected error).isNone
  let changed := DocumentState.syncFileDecision failed uri
    { snapshot with rawSourceHash := 11, readSeq := 11 }
  let changedDoc ← requireDoc changed.docs uri
  require "changed-source recovery advances version and clears checkpoint"
    (changed.action == .reopen && changedDoc.version == original.version + 1 &&
     changedDoc.checkpointedVersion?.isNone)
  require "recovery preserves the sibling document"
    ((← requireDoc recovered.docs sibling).version == 2)

private def checkPositionBounds : Except String Unit := do
  for (text, line, character, valid) in #[
      ("", 0, 0, true), ("", 0, 1, false), ("", 1, 0, false),
      ("α🙂\r\n", 0, 3, true), ("α🙂\r\n", 0, 4, false),
      ("α🙂\n", 0, 2, true), ("α🙂\n", 1, 0, true),
      ("α🙂\n", 1, 1, false), ("α🙂\n", 2, 0, false)] do
    let snapshot := DocumentState.FileSnapshot.ofText text default
    require s!"accepted UTF-16 bounds for {repr text} at {line}:{character}"
      ((snapshot.positionBounds.get.validate { line, character }).isOk == valid)
  -- Supplementary-plane characters count as two UTF-16 code units: "a𝔸😀" has 3 code points,
  -- 9 UTF-8 bytes and 5 UTF-16 code units, and only the last count bounds the column.
  let supplementary := (DocumentState.FileSnapshot.ofText "a𝔸😀\nb\n" default).positionBounds.get
  require "the last UTF-16 column of a supplementary-plane line is admitted"
    (supplementary.validate { line := 0, character := 5 }).isOk
  match supplementary.validate { line := 0, character := 6 } with
  | .ok () => throw "a column past the UTF-16 length was admitted"
  | .error message =>
      let expected := "position 1:6 is outside the document: character 6 is beyond max character 5 for line 1"
      require s!"supplementary-plane bound message: expected {expected.quote}, got {message.quote}"
        (message == expected)
  let uri := "file:///workspace/Bounds.lean"
  let initial := DocumentState.FileSnapshot.ofText "longer\n" default 1
  let opened := DocumentState.syncFileDecision {} uri initial
  let unchanged := DocumentState.syncFileDecision opened.docs uri {
    initial with readSeq := 2
                 positionBounds := ⟨fun _ => .ofFileMap (Lean.FileMap.ofString "")⟩ }
  let current ← requireDoc unchanged.docs uri
  require "unchanged source keeps its accepted bounds"
    ((current.positionBounds.validate { line := 0, character := 5 }).isOk)
  for (older, newer, valid) in #[("x\n", "longer\n", true), ("longer\n", "x\n", false)] do
    let opened := DocumentState.syncFileDecision {} uri
      (DocumentState.FileSnapshot.ofText older default 1)
    let accepted := DocumentState.syncFileDecision opened.docs uri
      (DocumentState.FileSnapshot.ofText newer default 3)
    let late := DocumentState.syncFileDecision accepted.docs uri
      (DocumentState.FileSnapshot.ofText older default 2)
    let current ← requireDoc late.docs uri
    require "a late source read preserves the accepted version" (current.version == 2)
    require "a late source read preserves shorter and longer accepted bounds"
      ((current.positionBounds.validate { line := 0, character := 5 }).isOk == valid)

/-- One step of a dependency's history: a sync or a save of the given text at an event. -/
private inductive HistoryStep where
  | sync (text : String) (eventSeq : Nat)
  | save (text : String) (eventSeq : Nat)

/-- The importer's last successful barrier: an event, or a fresh open at an event. -/
private inductive Boundary where
  | syncedAt (eventSeq : Nat)
  | openedAt (eventSeq : Nat)

private def dependencyHistory (steps : List HistoryStep) : DocumentState.ModuleHistories :=
  steps.foldl (init := {}) fun history step => match step with
    | .sync text seq =>
        DocumentState.updateModuleHistorySync history "App.Dep" "App/Dep.lean" (hash text) seq
          (some (Lake.Hash.ofText text))
    | .save text seq =>
        DocumentState.updateModuleHistorySave history "App.Dep" "App/Dep.lean" (hash text) seq
          (some (Lake.Hash.ofText text))

private def boundarySeq : Boundary → Except String Nat
  | .syncedAt seq => pure seq
  | .openedAt seq => do
      let uri := "file:///workspace/App/Main.lean"
      let opened := DocumentState.syncFileDecision {} uri
        (DocumentState.FileSnapshot.ofText "import App.Dep\n" default 1) seq
      pure (← requireDoc opened.docs uri).lastSyncEventSeq

/-- The stale direct-dependency rule: a dependency changed or saved after the importer's boundary is
stale, and it needs a save unless its current text matches its saved text. `none` is no hint. -/
@[beam_case pure "broker.document-state.stale-direct-dependencies"]
def staleDirectDependencies : Except String Unit := do
  let (a, b) := ("def x := 1\n", "def x := 2\n")
  let edited : List HistoryStep := [.sync a 10, .sync b 20]
  let reverted := edited ++ [.sync a 30]
  let savedThenEdited := reverted ++ [.save b 40, .sync a 50]
  let rows : List (String × List HistoryStep × Boundary × Option Bool) := [
    ("an edit after the boundary needs a save", edited, .syncedAt 10, some true),
    ("a revert to the saved text needs no save", reverted, .syncedAt 10, some false),
    ("a save after the boundary needs no save", reverted ++ [.save b 40], .syncedAt 30, some false),
    ("an edit after a save needs a save", savedThenEdited, .syncedAt 40, some true),
    ("a revert to the last save needs no save", savedThenEdited ++ [.sync b 60], .syncedAt 40, some false),
    ("a sync without a text change after the boundary is not stale",
      [.sync a 2, .sync b 4, .sync b 10], .syncedAt 7, none),
    ("an importer opened after the save is not stale", reverted ++ [.save b 40], .openedAt 41, none),
    ("an importer opened after an unsaved edit is not stale", savedThenEdited, .openedAt 51, none),
    ("an importer synced before an unsaved edit needs its save", savedThenEdited, .syncedAt 45, some true)
  ]
  for (label, steps, boundary, expected) in rows do
    let hints := collectStaleDirectDepHints #["App.Dep", "App.Unknown"] (← boundarySeq boundary)
      (dependencyHistory steps)
    requireEq label (hints.map fun hint => (hint.module, hint.path, hint.needsSave))
      (expected.toArray.map fun needsSave => ("App.Dep", "App/Dep.lean", needsSave))

/-- The documented stale-version message, with and without an observed disk change. -/
@[beam_case pure "broker.document-state.version-mismatch-message"]
def versionMismatchMessage : Except String Unit := do
  let uri := "file:///workspace/Main.lean"
  for (observed, expected) in [(false,
      "document version mismatch for file:///workspace/Main.lean: requested version 1, accepted version 2"),
    (true, "document version mismatch for file:///workspace/Main.lean: requested version 1, " ++
      "accepted version 2; source changed on disk since its last synchronization")] do
    let failure := documentVersionMismatchFailure 1 2 uri observed
    requireEq s!"message with observedDiskChange={observed}"
      (failure.error.code, failure.error.message) ("contentModified", expected)

@[beam_case pure "broker.document-state.position-bounds"]
def positionBounds : Except String Unit := checkPositionBounds

@[beam_case pure "broker.document-state.record-file-progress"]
def recordFileProgress : Except String Unit := checkRecordFileProgress

@[beam_case pure "broker.document-state.mark-synced-version"]
def markSyncedVersion : Except String Unit := checkMarkSyncedVersion

@[beam_case pure "broker.document-state.mark-saved-version"]
def markSavedVersion : Except String Unit := checkMarkSavedVersion

end BeamTest.Broker.DocumentStateTest
