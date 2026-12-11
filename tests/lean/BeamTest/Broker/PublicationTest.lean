/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
import BeamTest.Case
import Beam.Broker.Publication
import BeamTest.Fixture
import BeamTest.Assert
import BeamTest.ExactLeafFixture

open Lean System Beam.Broker
open BeamTest.Assert (require requireFailure)
open BeamTest.ExactLeafFixture (rejectedAs userError)

namespace BeamTest.Broker.PublicationTest

private def paths (outputs : LeanSaveOutputs) : Array FilePath :=
  #[some outputs.oleanPath, outputs.oleanServerPath?, outputs.oleanPrivatePath?,
    some outputs.ileanPath, outputs.irPath?, outputs.irSigPath?, some outputs.cPath,
    outputs.bcPath?, some outputs.tracePath].filterMap id

private def artifactPaths (outputs : LeanSaveOutputs) : Array FilePath :=
  (paths outputs).filter (· != outputs.tracePath)

private def hashPaths (outputs : LeanSaveOutputs) : Array FilePath :=
  (artifactPaths outputs).map (·.addExtension "hash")

private def writeHashes (outputs : LeanSaveOutputs) : IO Unit := do
  for path in hashPaths outputs do IO.FS.writeFile path ("cached:" ++ path.toString)

private def readHashes (outputs : LeanSaveOutputs) : IO (Array String) :=
  (hashPaths outputs).mapM IO.FS.readFile

private def expectNoHashes (outputs : LeanSaveOutputs) : IO Unit := do
  for path in hashPaths outputs do
    if ← path.pathExists then
      throw <| IO.userError s!"publication retained output hash: {path}"

private def writeFamily (outputs canonical : LeanSaveOutputs) (text : String) : IO Unit := do
  for (path, target) in (paths outputs).zip (paths canonical) do
    IO.FS.writeFile path (text ++ target.fileName.getD "")

private def readFamily (outputs : LeanSaveOutputs) : IO (Array String) :=
  (paths outputs).mapM IO.FS.readFile

private inductive FailureStage where
  | preparing | committing
  deriving BEq

private def checkBeforeReplacement (stage : FailureStage) : IO Unit := BeamTest.Fixture.withScratchDir fun root => do
  let canonical : LeanSaveOutputs := {
    oleanPath := root / "Boundary.olean", ileanPath := root / "Boundary.ilean",
    cPath := root / "Boundary.c", tracePath := root / "Boundary.trace"
  }
  for path in #[canonical.oleanPath, canonical.cPath, canonical.tracePath] do
    IO.FS.writeFile path ("old:" ++ path.fileName.getD "")
  writeHashes canonical
  let priorHashes ← readHashes canonical
  let plan ← Publication.create canonical
  writeFamily plan.outputs canonical "candidate:"
  let faults ← IO.mkRef (0 : Nat)
  let restored ← IO.mkRef (#[] : Array FilePath)
  let failedPath := if stage == .preparing then canonical.cPath else canonical.oleanPath
  let fault : IO.Error := .permissionDenied (some failedPath.toString) 13 "controlled boundary failure"
  let hardLink := fun source target => do
    if stage == .preparing && source == canonical.cPath then
      unless (← IO.FS.readFile (plan.outputs.oleanPath.addExtension "previous")) ==
          "old:Boundary.olean" do
        throw <| IO.userError "backup failure did not follow a real prepared backup"
      faults.modify (· + 1)
      throw fault
    IO.FS.hardLink source target
  let rename := fun source target => do
    if stage == .committing && source == plan.outputs.oleanPath then
      if ← canonical.tracePath.pathExists then
        throw <| IO.userError "first replacement preceded trace invalidation"
      expectNoHashes canonical
      faults.modify (· + 1)
      throw fault
    if source == plan.outputs.tracePath.addExtension "previous" then
      throw <| IO.userError "rollback attempted to restore the old trace"
    if source == plan.outputs.oleanPath.addExtension "previous" ||
        source == plan.outputs.cPath.addExtension "previous" then
      if ← canonical.tracePath.pathExists then
        throw <| IO.userError "artifact restoration preceded trace invalidation"
      IO.FS.rename source target
      restored.modify (·.push target)
    else
      IO.FS.rename source target
  let removeFile := fun path => do
    if stage == .preparing && (paths canonical).contains path then
      throw <| IO.userError "backup preparation failure attempted canonical cleanup"
    IO.FS.removeFile path
  plan.ready
  let outcome ←
    (Publication.Internal.promote plan rename removeFile (hardLink := hardLink)).toBaseIO
  match outcome with
  | .error (.permissionDenied (some filename) 13 _) =>
      unless filename == failedPath.toString do
        throw <| IO.userError "boundary failure lost its original typed error"
  | .error error => throw error
  | .ok () => throw <| IO.userError "controlled boundary failure unexpectedly succeeded"
  unless (← faults.get) == 1 do
    throw <| IO.userError "controlled boundary failure was not reached exactly once"
  let expectedRestore := if stage == .preparing then #[] else #[canonical.cPath, canonical.oleanPath]
  unless (← restored.get) == expectedRestore do
    throw <| IO.userError "rollback did not recover the complete prepared beforeimages in reverse"
  for path in #[canonical.oleanPath, canonical.cPath] do
    unless (← IO.FS.readFile path) == "old:" ++ path.fileName.getD "" do
      throw <| IO.userError "boundary failure changed an original artifact"
  if ← canonical.ileanPath.pathExists then
    throw <| IO.userError "boundary failure created an originally absent output"
  if stage == .preparing then
    unless (← IO.FS.readFile canonical.tracePath) == "old:Boundary.trace" &&
        (← readHashes canonical) == priorHashes do
      throw <| IO.userError "backup preparation failure invalidated the prior checkpoint"
  else
    if ← canonical.tracePath.pathExists then
      throw <| IO.userError "failed canonical commit restored the prior trace"
    expectNoHashes canonical
  unless (← readFamily plan.outputs) ==
      (paths canonical).map (fun path => "candidate:" ++ path.fileName.getD "") do
    throw <| IO.userError "boundary failure consumed a candidate before the first replacement"
  for path in #[plan.outputs.oleanPath, plan.outputs.cPath] do
    if ← (path.addExtension "previous").pathExists then
      throw <| IO.userError "successful boundary recovery retained an artifact backup"
  plan.dispose true
  for candidate in paths plan.outputs do
    let directory := candidate.parent.getD "."
    if (← directory.pathExists) || (← (FilePath.mk (directory.toString ++ ".claim")).pathExists) then
      throw <| IO.userError "successfully recovered boundary attempt was not disposable"

private def checkCommittedCleanupFailure : IO Unit := BeamTest.Fixture.withScratchDir fun root => do
  let canonical : LeanSaveOutputs := {
    oleanPath := root / "Cleanup.olean", ileanPath := root / "Cleanup.ilean",
    cPath := root / "Cleanup.c", tracePath := root / "Cleanup.trace"
  }
  writeFamily canonical canonical "old:"
  let plan ← Publication.create canonical
  writeFamily plan.outputs canonical "new:"
  let backup := plan.outputs.oleanPath.addExtension "previous"
  let faults ← IO.mkRef (0 : Nat)
  let removeFile := fun path => do
    if path == backup then
      faults.modify (· + 1)
      throw <| IO.Error.hardwareFault 5 "controlled committed-backup cleanup failure"
    IO.FS.removeFile path
  plan.ready
  Publication.Internal.promote plan IO.FS.rename removeFile
  unless (← faults.get) == 1 do
    throw <| IO.userError "committed cleanup failpoint was not reached once"
  unless (← readFamily canonical) ==
      (paths canonical).map (fun path => "new:" ++ path.fileName.getD "") do
    throw <| IO.userError "backup cleanup failure changed the committed checkpoint"
  -- Refill consumed candidates so the retry exercises authority, not the file precheck.
  writeFamily plan.outputs canonical "retry:"
  requireFailure "committed cleanup failure regained readiness" "no longer preparing" plan.ready
  requireFailure "committed cleanup failure regained promotion authority" "no promotion authority" plan.promote
  unless (← readFamily canonical) ==
      (paths canonical).map (fun path => "new:" ++ path.fileName.getD "") do
    throw <| IO.userError "committed cleanup retry changed canonical output bytes"
  plan.dispose true
  unless (← IO.FS.readFile backup) == "old:Cleanup.olean" do
    throw <| IO.userError "committed cleanup failure lost its retained backup"
  for candidate in paths plan.outputs do
    let directory := candidate.parent.getD "."
    let claim := FilePath.mk (directory.toString ++ ".claim")
    unless (← directory.isDir) && (← claim.symlinkMetadata).type == .file do
      throw <| IO.userError "committed cleanup failure lost its owned recovery paths"

private def checkRollback (failRestore : Bool) : IO Unit := BeamTest.Fixture.withScratchDir fun root => do
  let canonical : LeanSaveOutputs := {
    oleanPath := root / "Rollback.olean", ileanPath := root / "Rollback.ilean",
    cPath := root / "Rollback.c", tracePath := root / "Rollback.trace"
  }
  -- The middle output has no prior artifact; rollback must unlink it rather than restore it.
  for path in #[canonical.oleanPath, canonical.cPath, canonical.tracePath] do
    IO.FS.writeFile path ("old:" ++ path.fileName.getD "")
  writeHashes canonical
  let traceHash := canonical.tracePath.addExtension "hash"
  IO.FS.writeFile traceHash "preserved trace hash"
  let plan ← Publication.create canonical
  writeFamily plan.outputs canonical "new:"
  let cBackup := plan.outputs.cPath.addExtension "previous"
  let traceBackup := plan.outputs.tracePath.addExtension "previous"
  let publicationError : IO.Error :=
    .permissionDenied (some canonical.tracePath.toString) 13 "controlled trace rename failure"
  let restoreError : IO.Error := .hardwareFault 5 "controlled backup restore failure"
  let publicationFaults ← IO.mkRef (0 : Nat)
  let restoreFaults ← IO.mkRef (0 : Nat)
  let continuedRestore ← IO.mkRef false
  let continuedRemoval ← IO.mkRef false
  let rename := fun source target => do
    if source == plan.outputs.tracePath then
      unless target == canonical.tracePath do
        throw <| IO.userError "trace rename targeted an unexpected path"
      unless (← (artifactPaths canonical).mapM IO.FS.readFile) ==
          (artifactPaths canonical).map (fun path => "new:" ++ path.fileName.getD "") do
        throw <| IO.userError "controlled publication failure preceded real artifact replacements"
      for path in artifactPaths plan.outputs do
        if ← path.pathExists then
          throw <| IO.userError "controlled publication failure preceded candidate consumption"
      if ← canonical.tracePath.pathExists then
        throw <| IO.userError "controlled publication failure retained the old trace"
      expectNoHashes canonical
      publicationFaults.modify (· + 1)
      throw publicationError
    if failRestore && source == cBackup then
      unless (← IO.FS.readFile target) == "new:Rollback.c" &&
          (← IO.FS.readFile source) == "old:Rollback.c" do
        throw <| IO.userError "controlled rollback failure did not reach a real backup restore"
      restoreFaults.modify (· + 1)
      throw restoreError
    IO.FS.rename source target
    if source == plan.outputs.oleanPath.addExtension "previous" then
      unless (← restoreFaults.get) == (if failRestore then 1 else 0) do
        throw <| IO.userError "rollback restored an earlier artifact before the controlled failure"
      continuedRestore.set true
  let removeFile := fun path => do
    IO.FS.removeFile path
    if path == canonical.ileanPath then
      unless (← restoreFaults.get) == (if failRestore then 1 else 0) do
        throw <| IO.userError "rollback removed the new output before the controlled failure"
      continuedRemoval.set true
  plan.ready
  let outcome : Except IO.Error Unit ←
    try Publication.Internal.promote plan rename removeFile *> pure (.ok ())
    catch error => pure (.error error)
  match outcome with
  | .error (.permissionDenied (some filename) 13 _) =>
    unless !failRestore && filename == canonical.tracePath.toString do
      throw <| IO.userError "publication lost the rollback failure"
  | .error (.userError _) =>
    unless failRestore do
      throw <| IO.userError "successful rollback lost the typed publication error"
  | _ => throw <| IO.userError "controlled publication failure did not reach the caller"
  unless (← publicationFaults.get) == 1 &&
      (← restoreFaults.get) == (if failRestore then 1 else 0) do
    throw <| IO.userError "controlled publication/rollback failpoints were not each reached once"
  unless (← continuedRestore.get) && (← continuedRemoval.get) do
    throw <| IO.userError "rollback stopped before restoring/removing earlier artifacts"
  unless (← IO.FS.readFile canonical.oleanPath) == "old:Rollback.olean" do
    throw <| IO.userError "rollback did not restore the pre-existing artifact"
  unless (← IO.FS.readFile canonical.cPath) ==
      (if failRestore then "new:Rollback.c" else "old:Rollback.c") do
    throw <| IO.userError "rollback left unexpected bytes at the controlled restore target"
  if ← canonical.ileanPath.pathExists then
    throw <| IO.userError "rollback retained an initially absent output"
  if ← canonical.tracePath.pathExists then
    throw <| IO.userError "rollback republished the old trace"
  expectNoHashes canonical
  unless (← IO.FS.readFile traceHash) == "preserved trace hash" do
    throw <| IO.userError "rollback changed the excluded trace hash"
  -- Refill every consumed candidate so a retry reaches the phase guard, not a file precheck.
  writeFamily plan.outputs canonical "retry:"
  let existing := #[canonical.oleanPath, canonical.cPath]
  let afterRollback ← existing.mapM IO.FS.readFile
  requireFailure "failed publication regained readiness" "no longer preparing" plan.ready
  requireFailure "failed publication regained promotion authority" "no promotion authority" plan.promote
  if (← canonical.ileanPath.pathExists) || (← canonical.tracePath.pathExists) then
    throw <| IO.userError "failed publication retry changed the canonical output set"
  unless (← existing.mapM IO.FS.readFile) == afterRollback do
    throw <| IO.userError "failed publication retry changed canonical artifact bytes"
  expectNoHashes canonical
  plan.dispose true
  for candidate in paths plan.outputs do
    let directory := candidate.parent.getD "."
    let claim := FilePath.mk (directory.toString ++ ".claim")
    if failRestore then
      unless (← directory.isDir) && (← claim.symlinkMetadata).type == .file do
        throw <| IO.userError "failed rollback disposal removed retained ownership paths"
    else if (← directory.pathExists) || (← claim.pathExists) then
      throw <| IO.userError "successful rollback was not disposable"
  if failRestore then
    unless (← IO.FS.readFile cBackup) == "old:Rollback.c" &&
        (← IO.FS.readFile traceBackup) == "old:Rollback.trace" do
      throw <| IO.userError "failed rollback disposal removed recovery backups"

/-- A symbolic link at a canonical output is replaced by a regular file; the link's read-only
target keeps its bytes and mode. The trace link is what a Lake-written read-only trace becomes
after the target was moved aside. -/
@[beam_case inprocess "broker.publication.symlinked-outputs" on posix]
private def checkSymlinkedOutputs : IO Unit := BeamTest.Fixture.withScratchDir fun root => do
  let canonical : LeanSaveOutputs := {
    oleanPath := root / "Link.olean", ileanPath := root / "Link.ilean",
    cPath := root / "Link.c", tracePath := root / "Link.trace"
  }
  let elsewhere := root / "elsewhere"
  IO.FS.createDir elsewhere
  let linked := #[canonical.oleanPath, canonical.tracePath]
  let mut targets : Array FilePath := #[]
  for path in paths canonical do
    if linked.contains path then
      let target := elsewhere / (path.fileName.getD "")
      IO.FS.writeFile target ("target:" ++ path.fileName.getD "")
      IO.setAccessRights target { user := { read := true }, group := { read := true }, other := { read := true } }
      BeamTest.Fixture.symlink target path .file
      targets := targets.push target
    else
      IO.FS.writeFile path ("old:" ++ path.fileName.getD "")
  let plan ← Publication.create canonical
  writeFamily plan.outputs canonical "new:"
  plan.ready
  plan.promote
  for path in paths canonical do
    unless (← path.symlinkMetadata).type == .file do
      throw <| IO.userError s!"publication left a non-regular output: {path}"
  unless (← readFamily canonical) == (paths canonical).map (fun path => "new:" ++ path.fileName.getD "") do
    throw <| IO.userError "publication over symbolic links did not install the new bytes"
  for target in targets do
    unless (← IO.FS.readFile target) == "target:" ++ target.fileName.getD "" do
      throw <| IO.userError s!"publication wrote through a symbolic link into {target}"
    let mode ← BeamTest.Fixture.modeBits target
    unless mode == 0o444 do
      throw <| IO.userError s!"publication changed the mode of {target} to {Beam.permissionModeText mode}"
  plan.dispose true

/-- The full canonical family with prior bytes and output hashes, plus hashes publication must
keep: the trace's own, an unwritten archive's, and an unrelated module's. -/
private def withPriorFamily (check : LeanSaveOutputs → Array FilePath → IO Unit) : IO Unit :=
  BeamTest.Fixture.withScratchDir fun root => do
    let canonical : LeanSaveOutputs := {
      oleanPath := root / "Main.olean",
      oleanServerPath? := some (root / "Main.olean.server"),
      oleanPrivatePath? := some (root / "Main.olean.private"),
      ileanPath := root / "Main.ilean", irPath? := some (root / "Main.ir"),
      irSigPath? := some (root / "Main.ir.sig"), cPath := root / "Main.c",
      bcPath? := some (root / "Main.bc"), tracePath := root / "Main.trace"
    }
    writeFamily canonical canonical "prior:"
    writeHashes canonical
    let preserved := #[canonical.tracePath.addExtension "hash", root / "Main.ltar.hash",
      root / "Unrelated.olean.hash"]
    for path in preserved do IO.FS.writeFile path ("preserved:" ++ path.toString)
    check canonical preserved

private def familyText (canonical : LeanSaveOutputs) (text : String) : Array String :=
  (paths canonical).map (text ++ ·.fileName.getD "")

private def requirePreserved (label : String) (preserved : Array FilePath) : IO Unit := do
  require s!"{label} changed trace, unwritten archive or unrelated hashes"
    ((← preserved.mapM IO.FS.readFile) == preserved.map ("preserved:" ++ ·.toString))

/-- Nothing canonical changed: prior bytes, output hashes and preserved hashes. -/
private def requireUntouched (label : String) (canonical : LeanSaveOutputs) (preserved : Array FilePath) :
    IO Unit := do
  require s!"{label} changed canonical outputs" ((← readFamily canonical) == familyText canonical "prior:")
  require s!"{label} invalidated canonical hashes"
    ((← readHashes canonical) == (hashPaths canonical).map ("cached:" ++ ·.toString))
  requirePreserved label preserved

/-- An abandoned plan keeps no authority: late private output can neither become ready nor promote. -/
@[beam_case inprocess "broker.publication.abandoned-plan"]
def abandonedPlan : IO Unit := withPriorFamily fun canonical preserved => do
  let abandoned ← Publication.create canonical
  require "private candidates carry no indexable artifact extension"
    ((paths abandoned.outputs).all (·.toString.endsWith ".candidate"))
  abandoned.dispose false
  -- A genuinely late producer, after the broker has returned its failure.
  writeFamily abandoned.outputs canonical "late:"
  requireFailure "abandoned preparation regained readiness" "no longer preparing" abandoned.ready
  requireFailure "abandoned plan promoted late outputs" "no promotion authority" abandoned.promote
  requireUntouched "late producer" canonical preserved
  abandoned.dispose true

/-- Promotion installs the complete family once, in a private path of its own, and invalidates
only the written outputs' hashes. -/
@[beam_case inprocess "broker.publication.complete-family"]
def completeFamily : IO Unit := withPriorFamily fun canonical preserved => do
  let other ← Publication.create canonical
  let plan ← Publication.create canonical
  require "publication attempts use distinct private paths" (plan.outputs.oleanPath != other.outputs.oleanPath)
  other.dispose true
  writeFamily plan.outputs canonical "next:"
  plan.ready
  plan.promote
  require "promotion installs the complete artifact and trace family"
    ((← readFamily canonical) == familyText canonical "next:")
  expectNoHashes canonical
  requirePreserved "promotion" preserved
  -- Refill the consumed candidates, so the second promotion meets authority, not the file check.
  writeFamily plan.outputs canonical "again:"
  requireFailure "a committed plan regained readiness" "no longer preparing" plan.ready
  requireFailure "a committed plan was promoted again" "no promotion authority" plan.promote
  require "a refused second promotion changed canonical outputs"
    ((← readFamily canonical) == familyText canonical "next:")
  plan.dispose true

/-- A missing candidate is refused before any canonical output or hash changes. -/
@[beam_case inprocess "broker.publication.missing-candidate"]
def missingCandidate : IO Unit := withPriorFamily fun canonical preserved => do
  let plan ← Publication.create canonical
  writeFamily plan.outputs canonical "invalid:"
  IO.FS.removeFile plan.outputs.tracePath
  plan.ready
  requireFailure "missing trace was accepted" "save candidate is not a regular file" plan.promote
  requireUntouched "a refused missing candidate" canonical preserved
  plan.dispose true

/-- A hash that cannot be removed fails publication before the first canonical artifact is
replaced; the old trace is already gone, so Lake will not trust the old artifacts. -/
@[beam_case inprocess "broker.publication.hash-obstruction"]
def hashObstruction : IO Unit := withPriorFamily fun canonical preserved => do
  let some bitcode := canonical.bcPath? | throw <| IO.userError "the prior family has no bitcode output"
  let blockedHash := bitcode.addExtension "hash"
  IO.FS.removeFile blockedHash
  IO.FS.createDir blockedHash
  let plan ← Publication.create canonical
  writeFamily plan.outputs canonical "blocked:"
  plan.ready
  match ← plan.promote.toBaseIO with
  | .ok _ => throw <| IO.userError "hash unlink failure was accepted"
  | .error (.noFileOrDirectory ..) =>
      throw <| IO.userError "hash obstruction unexpectedly reported a missing file"
  | .error _ => pure ()
  require "hash unlink failure replaced canonical artifact bytes"
    ((← (artifactPaths canonical).mapM IO.FS.readFile) == (artifactPaths canonical).map ("prior:" ++ ·.fileName.getD ""))
  require "hash unlink failure occurred after a candidate was renamed"
    ((← readFamily plan.outputs) == familyText canonical "blocked:")
  require "hash unlink failure retained the old trace" !(← canonical.tracePath.pathExists)
  require "hash obstruction was removed" (← blockedHash.isDir)
  requirePreserved "hash unlink failure" preserved
  plan.dispose true

/-- Missing output hashes do not prevent publication. -/
@[beam_case inprocess "broker.publication.missing-hashes"]
def missingHashes : IO Unit := withPriorFamily fun canonical preserved => do
  for path in hashPaths canonical do IO.FS.removeFile path
  let plan ← Publication.create canonical
  writeFamily plan.outputs canonical "uncached:"
  plan.ready
  plan.promote
  require "missing hashes prevented complete publication"
    ((← readFamily canonical) == familyText canonical "uncached:")
  expectNoHashes canonical
  requirePreserved "uncached publication" preserved
  plan.dispose true

@[beam_cases inprocess]
def failureCases : Array (Case (IO Unit)) := #[
  ⟨"broker.publication.rollback", checkRollback false⟩,
  ⟨"broker.publication.rollback-restore-failure", checkRollback true⟩,
  ⟨"broker.publication.failure-while-preparing", checkBeforeReplacement .preparing⟩,
  ⟨"broker.publication.failure-while-committing", checkBeforeReplacement .committing⟩,
  ⟨"broker.publication.committed-cleanup-failure", checkCommittedCleanupFailure⟩
]

/-- Admission must fail before removing the old trace, invalidating hashes, or copying a link target. -/
private def rejectedPublication (root : System.FilePath) (leaf : String) : IO Unit := do
  let canonical : LeanSaveOutputs := {
    oleanPath := root / leaf, ileanPath := root / s!"{leaf}.ilean",
    cPath := root / s!"{leaf}.c", tracePath := root / s!"{leaf}.trace"
  }
  let stable := #[canonical.ileanPath, canonical.cPath, canonical.tracePath,
    canonical.oleanPath.addExtension "hash", canonical.ileanPath.addExtension "hash",
    canonical.cPath.addExtension "hash"]
  for path in stable do IO.FS.writeFile path "prior bytes"
  let before ← Beam.observeEntry canonical.oleanPath
  let plan ← Publication.create canonical
  try
    for path in #[plan.outputs.oleanPath, plan.outputs.ileanPath,
        plan.outputs.cPath, plan.outputs.tracePath] do
      IO.FS.writeFile path "candidate bytes"
    plan.ready
    rejectedAs userError plan.promote s!"publication admitted a non-file target: {leaf}"
    require "rejected publication changed the target entry"
      ((← Beam.observeEntry canonical.oleanPath) == before)
    for path in stable do
      require "rejection changed an artifact, trace, or hash" ((← IO.FS.readFile path) == "prior bytes")
    require "rejection modified a linked file's target"
      ((← IO.FS.readFile (root / "file")) == "ordinary file")
  finally
    plan.dispose true

/-- POSIX beforeimages retain a non-directory leaf itself, including dangling links and FIFOs. -/
private def posixPublicationBeforeimage (root : System.FilePath) (leaf : String) : IO Unit := do
  let canonical : LeanSaveOutputs := {
    oleanPath := root / leaf, ileanPath := root / s!"{leaf}.ilean",
    cPath := root / s!"{leaf}.c", tracePath := root / s!"{leaf}.trace"
  }
  for path in #[canonical.ileanPath, canonical.cPath, canonical.tracePath] do
    IO.FS.writeFile path "prior bytes"
  let before ← Beam.observeEntry canonical.oleanPath
  let plan ← Publication.create canonical
  try
    for path in #[plan.outputs.oleanPath, plan.outputs.ileanPath,
        plan.outputs.cPath, plan.outputs.tracePath] do IO.FS.writeFile path "candidate bytes"
    plan.ready
    let rename := fun source target => do
      if source == plan.outputs.cPath then throw <| IO.userError "controlled publication failure"
      IO.FS.rename source target
    let result ← (Publication.Internal.promote plan rename IO.FS.removeFile).toBaseIO
    match result with
    | .error (.userError "controlled publication failure") => pure ()
    | .error error => throw error
    | .ok _ => throw <| IO.userError "controlled publication failure did not occur"
    let after ← Beam.observeEntry canonical.oleanPath
    require s!"rollback changed {leaf} from {repr before} to {repr after}"
      (after == before)
    require "rollback lost an earlier output" ((← IO.FS.readFile canonical.ileanPath) == "prior bytes")
    require "rollback restored the old trace" (!(← canonical.tracePath.pathExists))
    require "publication followed the old link" ((← IO.FS.readFile (root / "file")) == "ordinary file")
    require "publication created a dangling link's target" (!(← (root / "missing-file").pathExists))
  finally
    plan.dispose true

/-- Publication never follows, replaces or rolls back through a linked or special output leaf. -/
@[beam_case inprocess "broker.publication.exact-leaf" needs "symlinks"]
def checkPublicationSafety : IO Unit := BeamTest.Fixture.withScratchDir fun root => do
  BeamTest.ExactLeafFixture.create root
  for name in BeamTest.ExactLeafFixture.linkedLeaves do
    if System.Platform.isWindows || name == "link" then rejectedPublication root name
    if !System.Platform.isWindows && (name == "file-link" || name == "dangling-file") then
      posixPublicationBeforeimage root name
  if !System.Platform.isWindows then posixPublicationBeforeimage root "fifo"

end BeamTest.Broker.PublicationTest
