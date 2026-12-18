/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import BeamTest.Case
import Beam.Broker.Errors
import Beam.Broker.Lean
import Beam.Broker.Server
import BeamTest.Fixture
import BeamTest.Assert
import BeamTest.Broker.ClientUtil
import Beam.Cli.LeanOperation
import BeamTest.Broker.DocumentFixture
import BeamTest.Broker.FixtureChild
import Beam.Task

/-! Own source admission and refresh behavior across file observations and document scopes. -/
namespace BeamTest.Broker.DocumentAdmissionTest

open Lean
open Lean.Lsp
open Beam.Broker
open BeamTest.Assert
open BeamTest.Broker.ClientUtil (requireError requireErrorCode requireErrorData requireResponseResult)
open BeamTest.Fixture (withFixtureCleanup withScratchDir)
open BeamTest.Broker.DocumentFixture (heldSourceRead)
open BeamTest.Broker.FixtureChild (withShutdownObservedSession)

private def documentAdmissionRequests (workspaceId path : String) : Array Request :=
  let handle : Handle := {
    workspaceId, epoch := 1, session := "session", raw := Json.mkObj [("value", toJson "raw")]
  }
  let requests : Array Request := #[
    Beam.Cli.leanUpdateRequest path,
    Beam.Cli.leanSyncRequest path .errors,
    Beam.Cli.leanRefreshRequest path .errors,
    Beam.Cli.leanRunAtRequest path 1 0 0 "#check Nat",
    Beam.Cli.leanHoverRequest path 1 0 0,
    Beam.Cli.leanDocumentSymbolsRequest path 1,
    { payload := .codeActionResolve { path, version? := some 1, codeAction := { title := "fixture" } } },
    { payload := .goals { path, version? := some 1, line := 0, character := 0 } },
    Beam.Cli.leanRunWithRequest path handle "skip",
    Beam.Cli.leanReleaseRequest path handle,
    Beam.Cli.leanSaveRequest path .errors,
    Beam.Cli.leanCloseSaveRequest path .errors
  ]
  requests.map fun request => { request with workspaceId? := some workspaceId }

private def requireDocumentBoundaryFailure
    (root path : System.FilePath) (response : Response) : IO Unit := do
  discard <| requireError "document admission" "invalidParams"
    s!"document '{path}' resolves outside workspace root '{root}'; select a workspace containing the document"
    response

/-- A controlled LSP channel records document operations and answers the real sync barrier. -/
private def withDocumentAdmissionSession
    (root : System.FilePath)
    (act : ServerRuntime → IO.Ref (Array (String × Json)) → IO Unit)
    (replyBarrier : PendingRequest → Json → IO Unit := PendingRequest.resolveResponse)
    (readSource : System.FilePath → IO ByteArray := IO.FS.readBinFile) : IO Unit := do
  let workspaceId := "document-admission"
  let runtime ← ServerRuntime.create { root } workspaceId (readSource := readSource)
  withFixtureCleanup (cleanup := runtime.close) do
    withShutdownObservedSession workspaceId root (root / "shutdown") .exit fun initial => do
      let writes ← IO.mkRef (#[] : Array (String × Json))
      let opened ← IO.mkRef (none : Option TextDocumentItem)
      let session := { initial with stdin := { initial.stdin with putStr := fun text => do
        let message ← BeamTest.Fixture.parseLspFrame "document admission fixture" text
        let method ← IO.ofExcept <| message.getObjValAs? String "method"
        writes.modify (·.push (method, message))
        if method == "textDocument/didOpen" then
          let params ← IO.ofExcept <| message.getObjVal? "params"
          let params : DidOpenTextDocumentParams ← IO.ofExcept <| fromJson? params
          opened.set (some params.textDocument)
        else if method == "textDocument/didChange" then
          let params ← IO.ofExcept <| message.getObjVal? "params"
          let document ← IO.ofExcept <| params.getObjVal? "textDocument"
          let changes ← IO.ofExcept <| params.getObjValAs? (Array Json) "contentChanges"
          let [change] := changes.toList
            | throw <| IO.userError "document admission fixture expected one full change"
          opened.set <| some {
            uri := ← IO.ofExcept <| document.getObjValAs? String "uri"
            languageId := "lean"
            version := ← IO.ofExcept <| document.getObjValAs? Nat "version"
            text := ← IO.ofExcept <| change.getObjValAs? String "text"
          }
        else if method == diagnosticsBarrierMethod || method == "shutdown" then
          let id ← IO.ofExcept <| message.getObjValAs? Lean.JsonRpc.RequestID "id"
          let some pending ← PendingRequestStore.remove initial.pending id
            | throw <| IO.userError "document admission fixture request was not registered"
          if method == "shutdown" then
            PendingRequest.resolveResponse pending Json.null
          else
            let some document ← opened.get
              | throw <| IO.userError "document admission barrier preceded didOpen"
            let barrier : DiagnosticsBarrierResult := {
              version := document.version
              hasFatalSnapshot := false
              saveReadiness := {
                version := document.version
                textHash := hash document.text.crlfToLf
              }
            }
            replyBarrier pending (toJson barrier)
        else if method == "exit" then
          initial.stdin.putStr "\n"
      } }
      runtime.state.atomically do
        let state ← get
        let some workspace := state.workspaces.get? workspaceId
          | throw <| IO.userError "document admission fixture workspace is missing"
        let workspace := { workspace with lean := { nextEpoch := 2, session? := some session } }
        set { state with workspaces := state.workspaces.insert workspaceId workspace }
      withFixtureCleanup (act runtime writes) runtime.close

private def requireReleasedDocumentScopes (label : String) (runtime : ServerRuntime) : IO Unit :=
  runtime.state.atomically do
    for (_, workspace) in (← get).workspaces.toList do
      require s!"{label}: document scopes are released" workspace.documents.entries.isEmpty

private def requireNoBackend (label : String) (runtime : ServerRuntime) : IO Unit :=
  runtime.state.atomically do
    let some workspace := (← get).workspaces.get? "document-admission"
      | throw <| IO.userError s!"{label}: workspace is missing"
    require s!"{label}: no backend is allocated"
      (workspace.lean.session?.isNone && workspace.metrics.sessionStarts == 0)

/-- A content reader that counts its calls and refuses anything but a regular file, so a forbidden
read fails visibly and never blocks on a FIFO. -/
private def countingReader : IO (IO.Ref Nat × (System.FilePath → IO ByteArray)) := do
  let reads ← IO.mkRef (0 : Nat)
  pure (reads, fun path => do
    reads.modify (· + 1)
    require "a content reader receives only regular sources" ((← path.metadata).type == .file)
    IO.FS.readBinFile path)

private def updateFile (path : String) : Request :=
  { workspaceId? := some "document-admission", payload := .updateFile { path } }

/-- One rejected source input: how to create it under the root, and its documented reason. -/
private structure RejectedInput where
  label : String
  path : String
  create : System.FilePath → IO Unit := fun _ => pure ()
  reason : System.FilePath → String

private def missing (root : System.FilePath) (path : String) : String :=
  s!"document '{root / path}' does not exist in workspace '{root}'"

private def notRegular (root : System.FilePath) (path : String) : String :=
  s!"document '{root / path}' is not a regular source file in workspace '{root}'"

private def notLean (root : System.FilePath) (path : String) : String :=
  s!"document '{root / path}' is not a .lean source file in workspace '{root}'"

private def unresolvable (root : System.FilePath) (path : String) : String :=
  s!"document path '{root / path}' cannot be resolved in workspace '{root}'"

private def portableInputs : Array RejectedInput := #[
  { label := "a missing source", path := "Missing.lean", reason := (missing · "Missing.lean") },
  { label := "a missing ancestor", path := "Absent/Child.lean",
    reason := (missing · "Absent/Child.lean") },
  { label := "an empty path", path := "", reason := fun _ => "document path must not be empty" },
  { label := "a directory", path := "Directory.lean",
    create := fun root => IO.FS.createDirAll (root / "Directory.lean"),
    reason := (notRegular · "Directory.lean") },
  { label := "a non-Lean suffix", path := "notes.txt",
    create := fun root => IO.FS.writeFile (root / "notes.txt") "ordinary notes\n",
    reason := (notLean · "notes.txt") },
  { label := "a case-mismatched suffix", path := "UPPER.LEAN",
    create := fun root => IO.FS.writeFile (root / "UPPER.LEAN") "def uppercaseFixture := 1\n",
    reason := (notLean · "UPPER.LEAN") }
]

private def linkInputs : Array RejectedInput := #[
  { label := "an alias to a non-Lean file", path := "Notes.lean",
    create := fun root => do
      IO.FS.writeFile (root / "notes.txt") "ordinary notes\n"
      BeamTest.Fixture.symlink (root / "notes.txt") (root / "Notes.lean") .file,
    reason := (notLean · "notes.txt") },
  { label := "a dangling link", path := "Dangling.lean",
    create := fun root =>
      BeamTest.Fixture.symlink (root / "Missing.lean") (root / "Dangling.lean") .file,
    reason := (missing · "Dangling.lean") },
  { label := "a link loop", path := "Loop.lean",
    create := fun root => BeamTest.Fixture.symlink (root / "Loop.lean") (root / "Loop.lean") .file,
    reason := (unresolvable · "Loop.lean") }
]

/-- POSIX resolves `..` after the missing directory, so the path is missing. Windows removes
`..` lexically first, which leaves an ordinary in-root path. -/
private def dotDotThroughMissing : Array RejectedInput := #[
  { label := "`..` through a missing directory", path := "Absent/../Main.lean",
    reason := (missing · "Absent/../Main.lean") }
]

/-- POSIX reports a file used as a directory as not a directory; Windows reports the path as not
found. -/
private def fileAsDirectory : Array RejectedInput := #[
  { label := "a file used as a directory", path := "Main.lean/x",
    reason := (notRegular · "Main.lean/x") }
]

/-- POSIX reports a loop while resolving the path; Windows reports the path as not found. -/
private def pathThroughLinkLoop : Array RejectedInput := #[
  { label := "a path through a link loop", path := "Loop/Child.lean",
    create := fun root => BeamTest.Fixture.symlink (root / "Loop") (root / "Loop") .dir,
    reason := (unresolvable · "Loop/Child.lean") }
]

private def fifoInputs : Array RejectedInput := #[
  { label := "a FIFO", path := "Stream.lean", create := fun root => BeamTest.Fixture.fifo (root / "Stream.lean"),
    reason := (notRegular · "Stream.lean") }
]

/-- Every request kind rejects each input with its exact reason before any content read, backend
start or document write, and releases its admission, on a cold runtime and on a warm one. -/
private def checkRejectedInputs (inputs : Array RejectedInput) : IO Unit := withScratchDir fun base => do
  let root ← Beam.resolveExistingPath base
  IO.FS.writeFile (root / "Main.lean") "def sourceInputFixture : Nat := 1\n"
  for input in inputs do input.create root
  let (reads, readSource) ← countingReader
  let rejectAll := fun (phase : String) (runtime : ServerRuntime) => do
    for input in inputs do
      for request in documentAdmissionRequests "document-admission" input.path do
        discard <| requireError s!"{phase} {input.label} ({repr request.op.key})" "invalidParams"
          (input.reason root) (← runtime.dispatchRequest request)
      requireReleasedDocumentScopes s!"{phase} {input.label}" runtime
  let cold ← ServerRuntime.create { root } "document-admission" (readSource := readSource)
  withFixtureCleanup (cleanup := cold.close) do
    rejectAll "cold" cold
    require "cold rejections never read source" ((← reads.get) == 0)
    requireNoBackend "cold rejections" cold
  withDocumentAdmissionSession root (readSource := readSource) fun runtime writes => do
    require "the warm fixture opens its source" (← runtime.dispatchRequest (updateFile "Main.lean")).ok
    let before ← writes.get
    let readCount ← reads.get
    rejectAll "warm" runtime
    require "warm rejections never read source" ((← reads.get) == readCount)
    require "warm rejections write no document operations" ((← writes.get) == before)

@[beam_case inprocess "broker.document-admission.rejected-inputs"]
private def checkPortableRejectedInputs : IO Unit := checkRejectedInputs portableInputs

@[beam_case inprocess "broker.document-admission.rejected-link-inputs" needs "symlinks"]
private def checkLinkRejectedInputs : IO Unit := checkRejectedInputs linkInputs

@[beam_case inprocess "broker.document-admission.rejected-dot-dot-through-missing" on posix]
private def checkDotDotThroughMissing : IO Unit := checkRejectedInputs dotDotThroughMissing

@[beam_case inprocess "broker.document-admission.rejected-file-as-directory" on posix]
private def checkFileAsDirectory : IO Unit := checkRejectedInputs fileAsDirectory

@[beam_case inprocess "broker.document-admission.rejected-path-through-link-loop" needs "symlinks"
    on posix]
private def checkPathThroughLinkLoop : IO Unit := checkRejectedInputs pathThroughLinkLoop

@[beam_case inprocess "broker.document-admission.rejected-fifo-input" on posix]
private def checkFifoRejectedInput : IO Unit := checkRejectedInputs fifoInputs

@[beam_case inprocess "broker.document-admission.alias-shares-document" needs "symlinks"]
private def checkAliasSharesDocument : IO Unit := withScratchDir fun base => do
  let root ← Beam.resolveExistingPath base
  IO.FS.writeFile (root / "Main.lean") "def aliasFixture : Nat := 1\n"
  BeamTest.Fixture.symlink (root / "Main.lean") (root / "Alias.txt") .file
  withDocumentAdmissionSession root fun runtime writes => do
    for path in #["Main.lean", "Alias.txt"] do
      require s!"{path} follows the canonical Lean target"
        (← runtime.dispatchRequest (updateFile path)).ok
    require "aliases of one Lean target share one didOpen"
      ((← writes.get).map Prod.fst == #["textDocument/didOpen", importBasisCaptureMethod])

@[beam_case inprocess "broker.document-admission.contents-not-filtered"]
private def checkContentsNotFiltered : IO Unit := withScratchDir fun base => do
  let root ← Beam.resolveExistingPath base
  withDocumentAdmissionSession root fun runtime _ => do
    for (path, text) in #[("Empty.lean", ""), ("Space λ.lean", "-- λ\r\ndef crlfFixture := 1\r\n"),
        ("Malformed.lean", "this is not valid Lean\n")] do
      IO.FS.writeFile (root / path) text
      let response ← runtime.dispatchRequest (updateFile path)
      require s!"admission does not filter the contents of {path}: {(toJson response).compress}"
        response.ok

/-- A tracked source replaced by a directory fails refresh with its reason and stays tracked. -/
@[beam_case inprocess "broker.document-admission.refresh-replaced-source"]
private def checkRefreshReplacedSource : IO Unit := withScratchDir fun base => do
  let root ← Beam.resolveExistingPath base
  let main := root / "Main.lean"
  IO.FS.writeFile main "def replacedFixture : Nat := 1\n"
  withDocumentAdmissionSession root fun runtime writes => do
    require "the fixture opens its source" (← runtime.dispatchRequest (updateFile "Main.lean")).ok
    let before ← writes.get
    IO.FS.removeFile main
    IO.FS.createDir main
    discard <| requireError "refresh of a replaced source" "invalidParams" (notRegular root "Main.lean")
      (← runtime.dispatchRequest {
        workspaceId? := some "document-admission", payload := .refreshFile { path := "Main.lean" }
      })
    require "a failed refresh preserves the tracked document" ((← writes.get) == before)
    requireReleasedDocumentScopes "refresh of a replaced source" runtime

/-- Plain close removes only a tracked document, once, without reading contents. -/
@[beam_case inprocess "broker.document-admission.plain-close"]
private def checkPlainClose : IO Unit := withScratchDir fun base => do
  let root ← Beam.resolveExistingPath base
  IO.FS.writeFile (root / "Main.lean") "def closeFixture : Nat := 1\n"
  IO.FS.writeFile (root / "notes.txt") "ordinary notes\n"
  let (reads, readSource) ← countingReader
  withDocumentAdmissionSession root (readSource := readSource) fun runtime writes => do
    require "the fixture opens its source" (← runtime.dispatchRequest (updateFile "Main.lean")).ok
    let readCount ← reads.get
    for (path, closed) in #[("Never.lean", false), ("notes.txt", false),
        ("Main.lean", true), ("Main.lean", false)] do
      let result ← requireResponseResult s!"close {path}" (← runtime.dispatchRequest {
        workspaceId? := some "document-admission", payload := .close { path }
      })
      requireJsonBool s!"close {path}" "closed" closed result
    require "plain close sends exactly one didClose"
      (((← writes.get).filter (fun write => write.1 == "textDocument/didClose")).size == 1)
    require "cleanup never reads contents" ((← reads.get) == readCount)
    requireReleasedDocumentScopes "plain close" runtime

/-- A path through a missing directory gets one reason, naming the path one way, whichever request
meets it. Today close says it "cannot be resolved" and names it as requested; source admission says
it "does not exist" and names it joined to the root. Windows removes `..` lexically, so there the
path is an ordinary in-root path. -/
@[beam_case inprocess "broker.document-admission.unresolvable-path-named-alike" bug "T1-3 N2"
    "close and update name the path alike" on posix]
private def checkUnresolvablePathNamedAlike : IO Unit := withScratchDir fun base => do
  let root ← Beam.resolveExistingPath base
  IO.FS.writeFile (root / "Main.lean") "def fixture : Nat := 1\n"
  withDocumentAdmissionSession root fun runtime _ => do
    let path := "Absent/../Main.lean"
    let updated ← requireErrorCode "update" "invalidParams" (← runtime.dispatchRequest (updateFile path))
    let closed ← requireErrorCode "close" "invalidParams" (← runtime.dispatchRequest {
      workspaceId? := some "document-admission", payload := .close { path } })
    require s!"close and update name the path alike: '{closed.message}' vs '{updated.message}'"
      (closed.message == updated.message)

/-- A source whose ancestor the process cannot traverse is a genuine I/O failure, not a missing or
rejected input, and it never reaches the content reader. Root traverses mode-000 directories. -/
@[beam_case inprocess "broker.document-admission.inaccessible-source" needs "unprivileged" on posix]
private def checkInaccessibleSource : IO Unit := withScratchDir fun root => do
  let reads ← IO.mkRef (0 : Nat)
  let readSource := fun (path : System.FilePath) => do
    reads.modify (· + 1)
    IO.FS.readBinFile path
  let cold ← ServerRuntime.create { root } "document-admission" (readSource := readSource)
  withFixtureCleanup (cleanup := cold.close) do
    let denied := root / "Denied"
    let deniedSource := denied / "Main.lean"
    IO.FS.createDir denied
    IO.FS.writeFile deniedSource "def deniedSourceFixture := 1\n"
    BeamTest.Fixture.setModeBits denied 0o000
    withFixtureCleanup (cleanup := BeamTest.Fixture.setModeBits denied 0o700) do
      match ← deniedSource.metadata.toBaseIO with
      | .error (.permissionDenied ..) => pure ()
      | .ok _ => BeamTest.hostSkip "unprivileged" "a mode-000 directory does not bind this process"
      | .error error => throw error
      let response ← cold.dispatchRequest {
        workspaceId? := some "document-admission"
        payload := .updateFile { path := deniedSource.toString }
      }
      require "source resolution preserves a genuine permission failure"
        (response.error?.any (·.code == "internalError"))
      requireReleasedDocumentScopes "inaccessible source" cold
      require "an inaccessible source never invokes the content reader" ((← reads.get) == 0)

@[beam_case inprocess "broker.document-admission.source-encoding"]
private def checkSourceEncoding : IO Unit := withScratchDir fun base => do
  let root ← Beam.resolveExistingPath base
  let path := root / "Encoding.lean"
  let source := "-- valid λ\r\ndef encodingFixture := 1\r\n"
  let invalid := ByteArray.mk #[0xff]
  let requireEncodingFailure := fun label response => discard <| requireError label "invalidParams"
    s!"document '{path}' is not valid UTF-8 source in workspace '{root}'" response
  let cold ← ServerRuntime.create { root } "document-admission"
  withFixtureCleanup (cleanup := cold.close) do
    IO.FS.writeBinFile path invalid
    for request in documentAdmissionRequests "document-admission" path.toString do
      requireEncodingFailure "cold source encoding" (← cold.dispatchRequest request)
    requireReleasedDocumentScopes "cold source encoding" cold
    requireNoBackend "invalid source encoding" cold
    withDocumentAdmissionSession root fun runtime writes => do
      IO.FS.writeFile path source
      let before ← requireResponseResult "valid UTF-8 source" (← runtime.dispatchRequest {
        workspaceId? := some "document-admission", payload := .updateFile { path := path.toString }
      })
      let version ← IO.ofExcept <| before.getObjValAs? Nat "version"
      let sent ← writes.get
      IO.FS.writeBinFile path invalid
      for request in documentAdmissionRequests "document-admission" path.toString do
        requireEncodingFailure "warm source encoding" (← runtime.dispatchRequest request)
      require "invalid source encoding preserves the tracked document" ((← writes.get) == sent)
      requireReleasedDocumentScopes "warm source encoding" runtime
      IO.FS.writeFile path source
      let repaired ← requireResponseResult "repaired UTF-8 source" (← runtime.dispatchRequest {
        workspaceId? := some "document-admission", payload := .updateFile { path := path.toString }
      })
      require "repair preserves the last accepted source version"
        ((← IO.ofExcept <| repaired.getObjValAs? Nat "version") == version)
      requireJsonBool "repair preserves the last accepted source contents" "changed" false repaired
      IO.FS.writeBinFile path invalid
      for closed in #[true, false] do
        let result ← requireResponseResult "close an invalid UTF-8 source" (← runtime.dispatchRequest {
          workspaceId? := some "document-admission", payload := .close { path := path.toString }
        })
        requireJsonBool "close an invalid UTF-8 source" "closed" closed result
      require "invalid source cleanup sends exactly one didClose"
        ((← writes.get).map Prod.fst == (sent.map Prod.fst).push "textDocument/didClose")
      requireReleasedDocumentScopes "invalid source cleanup" runtime

@[beam_case inprocess "broker.document-admission.source-observation-failures"]
private def checkSourceObservationFailures : IO Unit := withScratchDir fun root => do
  let path := root / "Fault.lean"
  let errors : Array (String × Option IO.Error) := #[
    ("deleted during read", none),
    ("permission", some <| .permissionDenied (some path.toString) 0 "fixture permission failure"),
    ("resource", some <| .resourceExhausted (some path.toString) 0 "fixture resource failure"),
    ("hardware", some <| .hardwareFault 0 "fixture hardware failure"),
    ("invalid read argument", some <| .invalidArgument (some path.toString) 0 "fixture read failure"),
    ("unexpected reader fault", some <| .userError "fixture unexpected reader fault")
  ]
  for (label, error?) in errors do
    IO.FS.writeFile path "def observationFixture := 1\n"
    let reads ← IO.mkRef (0 : Nat)
    let readSource := fun selected => do
      reads.modify (· + 1)
      let bytes ← IO.FS.readBinFile selected
      if let some error := error? then throw error
      -- Exercise the actual mtime race, after strict admission and a successful content read.
      IO.FS.removeFile selected
      pure bytes
    withDocumentAdmissionSession root (readSource := readSource) fun runtime writes => do
      let response ← runtime.dispatchRequest {
        workspaceId? := some "document-admission", payload := .updateFile { path := path.toString }
      }
      let some error := response.error?
        | throw <| IO.userError s!"{label}: expected an observation failure"
      require s!"{label}: preserves the observation failure category"
        (error.code == if error?.isNone then "invalidParams" else "internalError")
      require s!"{label}: exercises a real content read" ((← reads.get) == 1)
      require s!"{label}: failure precedes backend document writes" (← writes.get).isEmpty
      requireReleasedDocumentScopes label runtime

private def admissionSource := "def admissionFixture : Nat := 1\n"

/-- A workspace beside an external tree and a sibling, with links into and out of it. -/
private structure AdmissionFixture where
  root : System.FilePath
  inside : System.FilePath
  outside : System.FilePath
  sibling : System.FilePath

private def admissionFixture (base : System.FilePath) : IO AdmissionFixture := do
  let selectedRoot := base / "workspace"
  let external := base / "external"
  let sibling := base / "workspace-other"
  IO.FS.createDirAll (selectedRoot / "sub")
  IO.FS.createDirAll (external / "nested")
  IO.FS.createDirAll sibling
  let root ← Beam.resolveExistingPath selectedRoot
  let inside := root / "Main.lean"
  let outside := external / "Other.lean"
  for path in #[inside, outside, external / "nested" / "Other.lean", sibling / "Other.lean"] do
    IO.FS.writeFile path admissionSource
  BeamTest.Fixture.symlink inside (root / "inside-alias.lean") .file
  BeamTest.Fixture.symlink outside (root / "outside-alias.lean") .file
  BeamTest.Fixture.symlink (external / "nested") (root / "outside-directory") .dir
  BeamTest.Fixture.symlink (root / "sub") (base / "root-alias") .dir
  BeamTest.Fixture.symlink root (base / "workspace-alias") .dir
  pure { root, inside, outside, sibling }

@[beam_case inprocess "broker.document-admission.document-admission" needs "symlinks"]
private def checkDocumentAdmission : IO Unit := withScratchDir fun base => do
  let { root, inside, outside, sibling } ← admissionFixture base
  let source := admissionSource
  let (reads, readSource) ← countingReader
  let cold ← ServerRuntime.create { root } "document-admission" (readSource := readSource)
  withFixtureCleanup (cleanup := cold.close) do
    for path in #[outside.toString, (sibling / "Other.lean").toString,
        "../external/Other.lean", "outside-alias.lean", "outside-directory/Other.lean"] do
      let canonical ← Beam.resolvePathAgainstRoot root (System.FilePath.mk path)
      for request in documentAdmissionRequests "document-admission" path do
        requireDocumentBoundaryFailure root canonical (← cold.dispatchRequest request)
    require "plain close permits cleanup without opening an external document"
      (← cold.dispatchRequest {
        workspaceId? := some "document-admission"
        payload := .close { path := outside.toString }
      }).ok
    let stats ← requireResponseResult "rejected document stats" <|
      ← cold.dispatchRequest { Request.stats with workspaceId? := some "document-admission" }
    let session ← requireObjVal "rejected document stats" "session" stats
    requireJsonBool "rejected document session" "active" false session
    let metrics ← requireObjVal "rejected document stats" "metrics" stats
    require "rejected documents start no session"
      ((← IO.ofExcept <| metrics.getObjValAs? Nat "sessionStarts") == 0)
    require "external documents are rejected before any content read" ((← reads.get) == 0)
  withDocumentAdmissionSession root fun runtime writes => do
    for path in #["Main.lean", inside.toString, "sub/../Main.lean", "inside-alias.lean"] do
      let response ← runtime.dispatchRequest {
        workspaceId? := some "document-admission", payload := .updateFile { path }
      }
      require "in-root aliases are admitted" response.ok
    require "in-root aliases share one didOpen"
      ((← writes.get).map Prod.fst == #["textDocument/didOpen", importBasisCaptureMethod])
    for request in documentAdmissionRequests "document-admission" outside.toString do
      requireDocumentBoundaryFailure root (← Beam.resolveExistingPath outside)
        (← runtime.dispatchRequest request)
    require "plain close remains harmless for an untracked external path"
      (← runtime.dispatchRequest {
        workspaceId? := some "document-admission"
        payload := .close { path := outside.toString }
      }).ok
    require "rejected document requests do not write to an existing session"
      ((← writes.get).map Prod.fst == #["textDocument/didOpen", importBasisCaptureMethod])
    let dependencyRoot := root / ".lake" / "packages" / "dependency"
    let dependency := dependencyRoot / "Dep.lean"
    IO.FS.createDirAll dependencyRoot
    IO.FS.writeFile dependency source
    let response ← runtime.dispatchRequest {
      workspaceId? := some "document-admission"
      payload := .updateFile { path := dependency.toString }
    }
    require "dependency sources physically within the root are admitted" response.ok
    let gone := root / "Gone.lean"
    IO.FS.writeFile gone source
    require "deleted-source fixture opens its document" (← runtime.dispatchRequest {
      workspaceId? := some "document-admission", payload := .syncFile { path := gone.toString }
    }).ok
    let before ← writes.get
    -- This owned fixture simulates an editor deleting a tracked source file.
    IO.FS.removeFile gone
    let failedRefresh ← runtime.dispatchRequest {
      workspaceId? := some "document-admission", payload := .refreshFile { path := gone.toString }
    }
    discard <| requireError "refresh of a deleted source" "invalidParams"
      s!"document '{gone}' does not exist in workspace '{root}'" failedRefresh
    require "failed refresh leaves the tracked document open" ((← writes.get) == before)
    for _ in [:2] do
      require "plain close remains available after source deletion" (← runtime.dispatchRequest {
        workspaceId? := some "document-admission", payload := .close { path := gone.toString }
      }).ok
    require "repeated missing-source close sends exactly one didClose"
      ((← writes.get).map Prod.fst == (before.map Prod.fst).push "textDocument/didClose")
    runtime.state.atomically do
      let some workspace := (← get).workspaces.get? "document-admission"
        | throw <| IO.userError "deleted-source fixture workspace is missing"
      let some session := workspace.lean.session?
        | throw <| IO.userError "deleted-source fixture session is missing"
      require "missing-source close removes the tracked document"
        (!(session.docs.contains (sessionUri gone)))
      require "missing-source cleanup releases every admission" workspace.documents.entries.isEmpty
  withDocumentAdmissionSession (base / "workspace-alias") fun runtime writes => do
    let response ← runtime.dispatchRequest {
      workspaceId? := some "document-admission", payload := .updateFile { path := "Main.lean" }
    }
    require "a symlinked workspace root admits its canonical document" response.ok
    require "a symlinked workspace root opens exactly one document"
      ((← writes.get).map Prod.fst == #["textDocument/didOpen", importBasisCaptureMethod])

private inductive RefreshRace where
  | retargetAlias
  | newerUpdate
  | pendingSync
  deriving BEq

/-- Refresh keeps its admitted identity and preserves newer accepted reads and their live permits. -/
private def checkRefreshAdmittedIdentity (race : RefreshRace) : IO Unit := withScratchDir fun base => do
  IO.FS.createDirAll (base / "workspace")
  let root ← Beam.resolveExistingPath (base / "workspace")
  let path := root / "Refresh.lean"
  let alias := root / "alias.lean"
  let outside := base / "Outside.lean"
  let newerRead := race != .retargetAlias
  let heldBarrier ← Std.Mutex.new
    (race == .pendingSync, (none : Option (PendingRequest × Json)))
  let barrierEntered ← IO.Promise.new
  let releaseBarrier : IO Unit := do
    let held? ← heldBarrier.atomically do
      let (_, pending?) ← get
      set (false, (none : Option (PendingRequest × Json)))
      pure pending?
    if let some (pending, result) := held? then pending.resolveResponse result
  let newerTask? ← IO.mkRef (none : Option (Task (Except IO.Error Response)))
  IO.FS.writeFile path "def admittedFixture : Nat := 1\n"
  let (readSource, readEntered, releaseRead) ← heldSourceRead path
  BeamTest.Fixture.symlink path alias .file
  IO.FS.writeFile outside "def outsideFixture := 2\n"
  withDocumentAdmissionSession root (readSource := readSource) (replyBarrier := fun pending result => do
    let hold ← heldBarrier.atomically do
      let (armed, _) ← get
      if armed then set (false, some (pending, result))
      pure armed
    if hold then
      barrierEntered.resolve ()
    else
      pending.resolveResponse result) fun runtime writes => do
    let newerDoc ← IO.mkRef (none : Option DocState)
    let newerPermit? ← IO.mkRef (none : Option DocumentAdmission.Permit)
    let uri := sessionUri (← Beam.resolveExistingPath path)
    let prior ← IO.ofExcept <| BeamTest.Broker.DocumentFixture.accepted <|
      DocumentState.FileSnapshot.ofText "def prior := 0\n" default
    runtime.state.atomically do
      let state ← get
      let some workspace := state.workspaces.get? "document-admission"
        | throw <| IO.userError "refresh fixture workspace is missing"
      let some session := workspace.lean.session?
        | throw <| IO.userError "refresh fixture session is missing"
      let session := { session with docs := session.docs.insert uri prior }
      let workspace := { workspace with
        nextFileSnapshotSeq := prior.syncSnapshotSeq + 1
        lean := { workspace.lean with session? := some session } }
      set { state with workspaces := state.workspaces.insert "document-admission" workspace }
    let task ← Beam.dedicatedTask <| runtime.dispatchRequest {
      workspaceId? := some "document-admission"
      payload := .refreshFile { path := alias.toString }
    }
    try
      let some (some ()) ← Beam.waitTaskWithTimeout readEntered 5000
        | throw <| IO.userError "refresh fixture did not capture its admitted read"
      require "refresh does not close before its source read completes" (← writes.get).isEmpty
      if newerRead then
        -- The old read retains its captured bytes; newer reads see the changed regular file.
        IO.FS.writeFile path "def newestFixture : Nat := 2\n"
        if race == .pendingSync then
          let newer ← Beam.dedicatedTask <| runtime.dispatchRequest {
            workspaceId? := some "document-admission"
            payload := .syncFile { path := path.toString }
          }
          newerTask?.set (some newer)
          let some (some ()) ← Beam.waitTaskWithTimeout barrierEntered.result? 5000
            | throw <| IO.userError "newer sync did not reach its diagnostics barrier"
          newerPermit?.set <| some <| ← runtime.state.atomically do
            let some workspace := (← get).workspaces.get? "document-admission"
              | throw <| IO.userError "pending-sync fixture workspace is missing"
            let some (permit, phase) := workspace.documents.entries.head?
              | throw <| IO.userError "pending sync has no admission permit"
            require "newer sync retains a live permit" (phase == .reading && permit.uri == uri)
            pure permit
        else
          let updated ← runtime.dispatchRequest {
            workspaceId? := some "document-admission"
            payload := .updateFile { path := path.toString }
          }
          require "a newer source read completes while refresh is held" updated.ok
        newerDoc.set <| ← runtime.state.atomically do
          let state ← get
          pure <| state.workspaces.get? "document-admission"
            |>.bind (·.lean.session?) |>.bind (·.docs.get? uri)
      else
        IO.FS.removeFile alias
        BeamTest.Fixture.symlink outside alias .file
      releaseRead
      let some (.ok response) ← Beam.waitTaskWithTimeout task 5000
        | throw <| IO.userError "refresh did not complete its admitted snapshot"
      require "refresh of the admitted source succeeds" response.ok
      let sent ← writes.get
      let expected :=
        if race == .pendingSync then
          #["textDocument/didChange", "textDocument/didSave", importBasisCaptureMethod,
            diagnosticsBarrierMethod, diagnosticsBarrierMethod]
        else if newerRead then
          #["textDocument/didChange", "textDocument/didSave", importBasisCaptureMethod,
            diagnosticsBarrierMethod]
        else
          #["textDocument/didClose", "textDocument/didOpen", importBasisCaptureMethod,
            diagnosticsBarrierMethod]
      require "refresh only closes its current admitted source read" (sent.map Prod.fst == expected)
      if newerRead then
        let some newer ← newerDoc.get
          | throw <| IO.userError "refresh fixture lost its newer document"
        let current ← runtime.state.atomically do
          let state ← get
          pure <| state.workspaces.get? "document-admission"
            |>.bind (·.lean.session?) |>.bind (·.docs.get? uri)
        let some current := current
          | throw <| IO.userError "old refresh erased the newer document"
        require "old refresh preserves the newer read, source and accepted basis"
          (DocumentState.basis current == DocumentState.basis newer &&
            current.rawSourceHash == newer.rawSourceHash &&
            current.syncSnapshotSeq == newer.syncSnapshotSeq)
      if let some permit ← newerPermit?.get then
        runtime.state.atomically do
          let some workspace := (← get).workspaces.get? "document-admission"
            | throw <| IO.userError "pending-sync fixture workspace is missing"
          require "stale refresh does not revoke the newer pending sync"
            ((workspace.documents.check permit).isOk)
        let some newer ← newerTask?.get
          | throw <| IO.userError "pending-sync fixture lost its task"
        require "newer sync still awaits its controlled barrier" (!(← IO.hasFinished newer))
        releaseBarrier
        let some (.ok response) ← Beam.waitTaskWithTimeout newer 5000
          | throw <| IO.userError "newer sync did not complete after its barrier"
        require "newer sync succeeds after stale refresh" response.ok
        runtime.state.atomically do
          let some workspace := (← get).workspaces.get? "document-admission"
            | throw <| IO.userError "pending-sync fixture workspace is missing"
          require "refresh and newer sync release their own permits"
            workspace.documents.entries.isEmpty
      for (method, message) in sent do
        let params ← IO.ofExcept <| message.getObjVal? "params"
        if method == diagnosticsBarrierMethod then
          require "refresh barrier retains the admitted canonical URI"
            (params == toJson (WaitForDiagnosticsParams.mk uri (if newerRead then 2 else 1)))
        else
          let document ← IO.ofExcept <| params.getObjVal? "textDocument"
          require "refresh retains the admitted canonical URI"
            ((← IO.ofExcept <| document.getObjValAs? String "uri") == uri)
    finally
      releaseBarrier
      releaseRead
      let some _ ← Beam.waitTaskWithTimeout task 5000
        | throw <| IO.userError "refresh fixture left a source read running"
      if let some newer ← newerTask?.get then
        let some _ ← Beam.waitTaskWithTimeout newer 5000
          | throw <| IO.userError "refresh fixture left a newer sync running"

/-- POSIX resolves `..` after a link through the link's target, so these spellings leave the root
(or stay in it) only through the link. Windows removes `..` lexically before following links. -/
@[beam_case inprocess "broker.document-admission.dot-dot-after-link" needs "symlinks" on posix]
private def checkDotDotAfterLink : IO Unit := withScratchDir fun base => do
  let { root, .. } ← admissionFixture base
  let (_, readSource) ← countingReader
  let cold ← ServerRuntime.create { root } "document-admission" (readSource := readSource)
  withFixtureCleanup (cleanup := cold.close) do
    for path in #["outside-directory/../Other.lean",
        (base / "root-alias" / ".." / ".." / "external" / "Other.lean").toString] do
      let canonical ← Beam.resolvePathAgainstRoot root (System.FilePath.mk path)
      for request in documentAdmissionRequests "document-admission" path do
        requireDocumentBoundaryFailure root canonical (← cold.dispatchRequest request)
  withDocumentAdmissionSession root fun runtime _ => do
    let response ← runtime.dispatchRequest {
      workspaceId? := some "document-admission"
      payload := .updateFile { path := (base / "root-alias" / ".." / "Main.lean").toString }
    }
    require "an in-root alias through a link is admitted" response.ok

@[beam_case inprocess "broker.document-admission.refresh-fences-older-read"]
private def checkRefreshFencesOlderRead : IO Unit := withScratchDir fun root => do
  let path := root / "Refresh.lean"
  IO.FS.writeFile path "def admittedFixture : Nat := 1\n"
  let (readSource, readEntered, releaseRead) ← heldSourceRead path
  withDocumentAdmissionSession root (readSource := readSource) fun runtime writes => do
    let older ← Beam.dedicatedTask <| runtime.dispatchRequest {
      workspaceId? := some "document-admission"
      payload := .updateFile { path := path.toString }
    }
    try
      let some (some ()) ← Beam.waitTaskWithTimeout readEntered 5000
        | throw <| IO.userError "older source read did not capture its admitted contents"
      IO.FS.writeFile path "def refreshedFixture : Nat := 2\n"
      require "current refresh completes while an older read is held" (← runtime.dispatchRequest {
        workspaceId? := some "document-admission"
        payload := .refreshFile { path := path.toString }
      }).ok
      let before ← runtime.state.atomically do
        let some workspace := (← get).workspaces.get? "document-admission"
          | throw <| IO.userError "older-read fixture workspace is missing"
        let some session := workspace.lean.session?
          | throw <| IO.userError "older-read fixture session is missing"
        DocumentState.requireDocState session.docs (sessionUri path)
      let sent ← writes.get
      releaseRead
      let some (.ok response) ← Beam.waitTaskWithTimeout older 5000
        | throw <| IO.userError "older admitted read did not finish"
      let some error := response.error?
        | throw <| IO.userError "old admission survived refresh"
      require "current refresh rejects the older admission" (error.code == "contentModified")
      requireJsonString "refresh retains a typed admission failure" "reason"
        "documentAdmissionExpired" (← requireErrorData "older refresh admission" error)
      require "older read sends no document operations after refresh" ((← writes.get) == sent)
      runtime.state.atomically do
        let some workspace := (← get).workspaces.get? "document-admission"
          | throw <| IO.userError "older-read fixture workspace is missing"
        let some session := workspace.lean.session?
          | throw <| IO.userError "older-read fixture session is missing"
        let current ← DocumentState.requireDocState session.docs (sessionUri path)
        require "older read preserves the refreshed basis and contents"
          (DocumentState.basis current == DocumentState.basis before &&
            current.rawSourceHash == before.rawSourceHash &&
            current.syncSnapshotSeq == before.syncSnapshotSeq)
        require "refresh and old-read scopes release their own permits"
          workspace.documents.entries.isEmpty
    finally
      releaseRead
      let some _ ← Beam.waitTaskWithTimeout older 5000
        | throw <| IO.userError "older-read fixture left a source read running"

@[beam_cases inprocess]
def refreshRaceCases : Array (Case (IO Unit)) := #[
  ⟨"broker.document-admission.refresh-admitted-identity", checkRefreshAdmittedIdentity .retargetAlias⟩,
  ⟨"broker.document-admission.refresh-admitted-identity-newerupdate", checkRefreshAdmittedIdentity .newerUpdate⟩,
  ⟨"broker.document-admission.refresh-admitted-identity-pendingsync", checkRefreshAdmittedIdentity .pendingSync⟩
]

end BeamTest.Broker.DocumentAdmissionTest
