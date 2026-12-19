/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import BeamTest.Case
import Beam.Broker.LakeHelper
import Beam.Daemon.Registry
import Beam.System
import BeamTest.Assert
import BeamTest.Fixture
import BeamTest.ExactLeafFixture
import Beam.Task

open BeamTest.Fixture (withScratchDir withFixtureCleanup)
open BeamTest.ExactLeafFixture (rejectedAs missingEntry wrongEntryType userError)

namespace BeamTest.SystemContractTest

open BeamTest.Assert (require)
private def invalidArgument (error : IO.Error) : Bool := match error with
  | .invalidArgument .. => true
  | _ => false

private def otherSystemError (error : IO.Error) : Bool := match error with
  | .otherError .. => true
  | _ => false

private def permissionDenied (error : IO.Error) : Bool := match error with
  | .permissionDenied .. => true
  | _ => false

private def concurrentCreation (root : System.FilePath) : IO Unit := do
  for round in [:16] do
    let path := root / s!"concurrent-{round}"
    let tasks ← (List.range 8).mapM fun _ =>
      Beam.dedicatedTask <| Beam.preparePrivateDir path
    for task in tasks do
      let observation ← IO.ofExcept (← IO.wait task)
      require s!"concurrent creator observed a non-private leaf: {repr observation}" (observation == .privateDir)

/-- Run one of the tools every Windows host has, requiring success. -/
private def windowsTool (name : String) (args : Array String) : IO String := do
  BeamTest.Fixture.run (← BeamTest.Fixture.Program.windows name) args

/-- The current user's SID, as `whoami /user /fo csv /nh` prints it: `"domain\user","S-1-..."`. -/
private def currentUserSid : IO String := do
  let line := (← windowsTool "whoami" #["/user", "/fo", "csv", "/nh"]).trimAscii.toString
  match line.splitOn "," with
  | [_, sid] => pure (sid.replace "\"" "")
  | _ => throw <| IO.userError s!"unexpected `whoami /user` output: {line.quote}"

private def requirePathRefusals (label : String) (path : System.FilePath)
    (expected : IO.Error → Bool) : IO Unit := do
  rejectedAs expected (Beam.observeEntry path) s!"{label}: entry observation lost its refusal"
  require s!"{label}: predicate admitted an observation failure" (!(← Beam.regularNonSymlinkFile path))
  rejectedAs expected (Beam.pathIsLink path) s!"{label}: link observation lost its refusal"
  rejectedAs expected (Beam.observePrivateDir path) s!"{label}: directory observation lost its refusal"
  rejectedAs expected (Beam.preparePrivateDirLeaf path) s!"{label}: leaf creation lost its refusal"

private def deniedByHost (path : System.FilePath) : IO Bool := do
  match ← path.symlinkMetadata.toBaseIO with
  | .error (.permissionDenied ..) => pure true
  | .ok _ => pure false
  | .error error => throw error

private def inspect (root : System.FilePath) : IO Unit := do
  let missing := root / "absent"
  require "missing leaf was not absent" ((← Beam.observeEntry missing) == .absent)
  require "missing ancestors were not absent"
    ((← Beam.observeEntry (root / "absent-parent/child")) == .absent)
  require "ordinary file was not recognized" ((← Beam.observeEntry (root / "file")) == .file)
  require "directory was not recognized" ((← Beam.observeEntry (root / "target")) == .directory)
  for name in ["file-link", "dangling-file"] do
    require "file-link observation followed its target"
      ((← Beam.observeEntry (root / name)) == .symlink)
  for name in ["link", "dangling"] do
    let expected := if System.Platform.isWindows then .junction else .symlink
    require "directory-link observation lost the leaf kind"
      ((← Beam.observeEntry (root / name)) == expected)
  require "ordinary file was rejected" (← Beam.regularNonSymlinkFile (root / "file"))
  for name in ["absent", "target", "file-link", "dangling-file", "link", "dangling"] do
    require s!"non-file entry was admitted as a regular file: {name}"
      (!(← Beam.regularNonSymlinkFile (root / name)))
  if !System.Platform.isWindows then
    require "FIFO became a regular file" ((← Beam.observeEntry (root / "fifo")) == .other)
    require "FIFO was admitted as a file" (!(← Beam.regularNonSymlinkFile (root / "fifo")))
  require "an absent leaf became a link" (!(← Beam.pathIsLink missing))
  require "an absent leaf became another observation" ((← Beam.observePrivateDir missing) == .absent)
  require "a directory link was not observed" (← Beam.pathIsLink (root / "link"))
  require "directory observation followed a link" ((← Beam.observePrivateDir (root / "link")) == .symlink)
  require "ordinary file became a directory" ((← Beam.observePrivateDir (root / "file")) == .notDirectory)
  let ordinary ← Beam.fileExecuteBits (root / "file")
  let executable ← Beam.fileExecuteBits (root / "executable")
  if System.Platform.isWindows then
    require "Windows execution rights were inferred from POSIX mode bits"
      (ordinary.isNone && executable.isNone)
  else
    require "POSIX execute-bit observation did not distinguish the two regular files"
      (ordinary == some false && executable == some true)
  let dangling := root / "dangling"
  require "a dangling link became absent" (← Beam.pathIsLink dangling)
  require "a dangling link became absent" ((← Beam.observePrivateDir dangling) == .symlink)
  for path in [root / "link", dangling, root / "file"] do
    let before ← Beam.observePrivateDir path
    require "preparation altered an existing leaf" ((← Beam.preparePrivateDir path) == before)
    require "leaf creation altered an existing leaf" ((← Beam.preparePrivateDirLeaf path) == before)
  let invalidPath := if System.Platform.isWindows then root / "invalid<leaf"
    else System.FilePath.mk ((root / "link").toString ++ String.singleton (Char.ofNat 0))
  let invalidPathError := if System.Platform.isWindows then otherSystemError else invalidArgument
  requirePathRefusals "invalid path" invalidPath invalidPathError
  if !System.Platform.isWindows then
    let blockedChild := root / "blocked/child"
    if ← deniedByHost blockedChild then
      requirePathRefusals "denied path" blockedChild permissionDenied
    else
      hostSkip "unprivileged" "host privileges bypass the mode-000 ancestor"
  if !System.Platform.isWindows then
    rejectedAs wrongEntryType (Beam.pathIsLink (root / "file/child")) "a non-directory ancestor became absent"
    rejectedAs wrongEntryType (Beam.observePrivateDir (root / "file/child")) "a non-directory ancestor became absent"
  let privatePath := root / "private"
  require "private directory creation failed" ((← Beam.preparePrivateDir privatePath) == .privateDir)
  require "existing private directory changed" ((← Beam.preparePrivateDir privatePath) == .privateDir)
  let nonPrivate := root / "non-private"
  let before ← Beam.observePrivateDir nonPrivate
  let expected := if System.Platform.isWindows then .nonPrivate .windowsDacl
    else .nonPrivate (.posixMode 493) -- 0755
  require s!"fixture lost its permission failure: {repr before}" (before == expected)
  require "preparation adopted or repaired an existing directory" ((← Beam.preparePrivateDir nonPrivate) == before)
  require "leaf creation adopted or repaired an existing directory"
    ((← Beam.preparePrivateDirLeaf nonPrivate) == before)
  let missingParent := root / "missing-parent"
  rejectedAs missingEntry (Beam.preparePrivateDirLeaf (missingParent / "child"))
    "leaf creation accepted a missing parent"
  require "leaf creation recreated a missing parent" (!(← missingParent.pathExists))
  if System.Platform.isWindows then
    match ← Beam.observePrivateDir (root / "owner-denied") with
    | .nonPrivate .windowsDacl => pure ()
    | result => throw <| IO.userError s!"a deny ACE was treated as full owner access: {repr result}"

private def permissionSnapshot (path : System.FilePath) : IO String := do
  if System.Platform.isWindows then
    windowsTool "icacls" #[path.toString]
  else
    pure (repr (← BeamTest.Fixture.lstatIdentity path)).pretty

private def foreignOwner (directory : System.FilePath) : IO Unit := do
  let beforeIdentity ← permissionSnapshot directory
  let expected := Beam.PrivateDirObservation.nonPrivate .posixOwner
  let observed ← Beam.observePrivateDir directory
  require s!"foreign ownership was not rejected distinctly: {repr observed}" (observed == expected)
  require "preparation adopted a foreign directory" ((← Beam.preparePrivateDir directory) == expected)
  let diagnostic ← try
    Beam.ensurePrivateDir "test directory" directory
    pure ""
  catch error => pure error.toString
  require s!"foreign-owner rejection lost its path, cause, or recovery advice: {diagnostic}"
    (diagnostic.contains s!"unsafe test directory {directory}:" &&
      diagnostic.contains "not owned by the current effective user" &&
      diagnostic.contains "Select a dedicated directory")
  require "foreign-owner inspection changed the host directory identity or permissions"
    ((← permissionSnapshot directory) == beforeIdentity)

/-- A directory link is a junction on Windows (the link kind Beam must refuse there) and a symbolic
link on POSIX; a file link is a symbolic link everywhere. -/
private def createFixture (root : System.FilePath) : IO Unit := do
  ExactLeafFixture.create root
  IO.FS.writeFile (root / "executable") "static inspection must not execute this file"
  IO.FS.createDir (root / "non-private")

private def setInspectionPermissions (root : System.FilePath) : IO Unit := do
  if System.Platform.isWindows then
    discard <| windowsTool "icacls" #[(root / "non-private").toString, "/grant", "*S-1-1-0:(OI)(CI)RX"]
    let user ← currentUserSid
    let denied := root / "owner-denied"
    IO.FS.createDir denied
    discard <| windowsTool "icacls" #[denied.toString, "/inheritance:r", "/grant:r", s!"*{user}:(OI)(CI)F"]
    discard <| windowsTool "icacls" #[denied.toString, "/deny", s!"*{user}:(WD)"]
  else
    BeamTest.Fixture.setModeBits (root / "file") 0o600
    BeamTest.Fixture.setModeBits (root / "executable") 0o700
    BeamTest.Fixture.setModeBits (root / "non-private") 0o755
    IO.FS.createDir (root / "blocked")
    IO.FS.createDir (root / "blocked/child")
    BeamTest.Fixture.setModeBits (root / "blocked") 0o000

@[beam_case inprocess "system.exact-leaf.inspect" needs "unprivileged"]
def checkExactLeaf : IO Unit := withScratchDir fun root => do
  let check := do
    createFixture root
    setInspectionPermissions root
    let beforeTarget ← Beam.observePrivateDir (root / "target")
    let beforeNonPrivate ← Beam.observePrivateDir (root / "non-private")
    let beforeTargetMarker ← permissionSnapshot (root / "target")
    let beforeNonPrivateMarker ← permissionSnapshot (root / "non-private")
    inspect root
    require "inspection changed the target directory's private-directory classification"
      ((← Beam.observePrivateDir (root / "target")) == beforeTarget)
    require "inspection adopted or repaired the non-private directory"
      ((← Beam.observePrivateDir (root / "non-private")) == beforeNonPrivate)
    let targetMarker ← permissionSnapshot (root / "target")
    let nonPrivateMarker ← permissionSnapshot (root / "non-private")
    require "inspection changed directory ownership or permissions"
      (targetMarker == beforeTargetMarker && nonPrivateMarker == beforeNonPrivateMarker)
    require "inspection changed the linked directory target sentinel"
      ((← IO.FS.readFile (root / "target/sentinel")) == "existing leaf must stay unchanged")
    require "inspection changed ordinary file bytes" ((← IO.FS.readFile (root / "file")) == "ordinary file")
    require "inspection changed executable sentinel bytes" ((← IO.FS.readFile (root / "executable")) ==
        "static inspection must not execute this file")
    require "inspection recreated the dangling link target" (!(← (root / "missing-file").pathExists))
    require "inspection recreated the dangling directory target" (!(← (root / "missing-target").pathExists))
  -- Restore permissions before scratch removal, even when an assertion fails.
  let cleanup := if System.Platform.isWindows then do
    if ← (root / "owner-denied").pathExists then
      discard <| windowsTool "icacls" #[(root / "owner-denied").toString, "/remove:d", s!"*{← currentUserSid}"]
  else do
    if ← (root / "blocked").pathExists then
      BeamTest.Fixture.setModeBits (root / "blocked") 0o700
  withFixtureCleanup check cleanup

@[beam_case inprocess "system.exact-leaf.create-race"]
def checkConcurrentCreation : IO Unit := withScratchDir fun root => do
  concurrentCreation root

/-- `readPublishedFile` returns the file's exact text, whatever its size, and reports a missing file
and text that is not UTF-8. -/
@[beam_case inprocess "system.published-file.read"]
def readsPublishedFile : IO Unit := withScratchDir fun root => do
  let file := root / "published.json"
  rejectedAs missingEntry (Beam.readPublishedFile file) "a missing file was read"
  -- Windows reads in 64 KiB chunks.
  for text in ["", "{\"a\":\r\n\"α\"}", "".pushn 'x' 65536, "".pushn 'y' 200001] do
    IO.FS.writeFile file text
    require s!"a {text.utf8ByteSize}-byte file changed on the way" ((← Beam.readPublishedFile file) == text)
  IO.FS.writeBinFile file ⟨#[0xff, 0xfe]⟩
  rejectedAs userError (Beam.readPublishedFile file) "bytes that are not UTF-8 were read as text"

/-- A Windows rename publishes a name before it closes its `DELETE` handle. Both files Beam waits for
this way, the Lake helper's reply and the session descriptor, are readable in that window, where an
ordinary read is refused. A holder that shares nothing is still refused. -/
@[beam_case inprocess "system.published-file.rename-in-progress" on windows]
def readsDuringRename : IO Unit := withScratchDir fun root => do
  let file := root / "published.json"
  IO.FS.writeFile file "{}"
  let (delete, genericWrite) : UInt32 × UInt32 := (0x10000, 0x40000000)
  let shareAll : UInt32 := 7
  BeamTest.Fixture.withHeldFile file delete shareAll do
    rejectedAs permissionDenied (IO.FS.readFile file) "an ordinary read does not meet the rename"
    require "the helper reply was not read" ((← Beam.Broker.LakeHelperJob.readJson file).compress == "{}")
    require "the session descriptor was not read"
      ((← Beam.Daemon.readRegistryAt file) matches .invalid .missingSchema)
  BeamTest.Fixture.withHeldFile file genericWrite 0 do
    rejectedAs otherSystemError (Beam.readPublishedFile file) "a file held without sharing was read"

def checkForeignOwner : IO Unit := do
  let euid ← BeamTest.Fixture.effectiveUid
  -- Prefer a foreign directory whose mode is 0700, so ownership alone makes it non-private.
  let mut candidates : Array (Bool × System.FilePath) := #[]
  for path in ["/root", "/var/root", "/"] do
    let path := System.FilePath.mk path
    let identity ← match ← (BeamTest.Fixture.lstatIdentity path).toBaseIO with
      | .ok identity => pure identity
      | .error (.noFileOrDirectory ..) => continue
      | .error error => throw error
    -- S_IFDIR is 0o040000 within S_IFMT 0o170000.
    if identity.mode &&& 0o170000 == 0o040000 && identity.uid != euid then
      candidates := candidates.push (identity.mode &&& 0o7777 != 0o700, path)
  match candidates.find? (!·.1) <|> candidates[0]? with
  | some (_, path) => foreignOwner path
  | none => hostSkip "foreign-owned-directory" "no existing foreign-owned directory is observable"

@[beam_case inprocess "system.exact-leaf.foreign-owner" needs "foreign-owned-directory" on posix]
def foreignOwnerCase : IO Unit := checkForeignOwner

end BeamTest.SystemContractTest
