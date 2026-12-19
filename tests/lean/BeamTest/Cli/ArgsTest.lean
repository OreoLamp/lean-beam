/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import BeamTest.Case
import Beam.Cli.Broker
import Beam.Cli.LeanOperation
import BeamTest.Cli.Support

/-! CLI argument parsing and request sealing. -/

open Lean
open BeamTest.Assert (failureMessage require requireFailure requireJsonNull requireJsonString requireFieldAbsent)
open BeamTest.Fixture (symlink snapshot withScratchDir)
open BeamTest.Cli.Support

namespace BeamTest.Cli.ArgsTest

private def expectUsageContains (label needle : String) (action : Beam.Cli.CliM α) : IO Unit := do
  match ← action.run with
  | .ok _ => throw <| IO.userError s!"{label}: expected usage failure"
  | .error failure =>
      require label (failure.exitCode == 2 && failure.failure.error.code == "invalidParams")
      require s!"{label}: missing {needle}"
        ((failure.failure.error.message ++ failure.usage?.getD "").contains needle)

private def parsed (result : Beam.Cli.CliParse α) : Except String α :=
  result.mapError fun failure =>
    s!"unexpected CLI failure: {failure.failure.error.code}: {failure.failure.error.message}"

/-- A usage failure whose message or usage names `needle`. -/
private def refusedWith (label needle : String) (result : Beam.Cli.CliParse α) :
    Except String Beam.Cli.CliFailure := do
  match result with
  | .ok _ => throw s!"{label}: expected usage failure"
  | .error failure =>
      BeamTest.Assert.Pure.require label (failure.exitCode == 2 && failure.failure.error.code == "invalidParams")
      requireSubstringPure label needle (failure.failure.error.message ++ failure.usage?.getD "")
      pure failure

private def expectRefused (label needle : String) (result : Beam.Cli.CliParse α) : Except String Unit :=
  discard <| refusedWith label needle result

private def sampleBrokerHandle : Beam.Broker.Handle := {
  workspaceId := Beam.Cli.projectDaemonWorkspaceId
  epoch := 3
  session := "session"
  raw := Json.mkObj [("value", toJson "raw-handle")]
}

@[beam_case pure "cli.args.request-sealing"]
private def checkProjectDaemonRequestSealing : Except String Unit := do
  let selectedClient : Beam.Cli.ProjectDaemonClient := {
    endpoint := .tcp 42424
    identity := { daemonId := "selected-generation", configHash := "selected-config" }
    capability := "test-capability"
    workspaceId := "selected-workspace"
    controlDir := System.FilePath.mk "/beam-fixture/selected-control"
  }
  let selectedCancel := selectedClient.sealRequest <| Beam.Broker.Request.cancel "request"
  BeamTest.Assert.Pure.require "selected descriptor workspace should scope cancellation"
    (selectedCancel.workspaceId? == some "selected-workspace")
  BeamTest.Assert.Pure.require "selected descriptor capability should authorize cancellation"
    (selectedCancel.daemonCapability? == some "test-capability")
  let overwrittenCancel := selectedClient.sealRequest {
    Beam.Broker.Request.cancel "request" with
    workspaceId? := some "caller-selected-workspace"
    daemonCapability? := some "caller-selected-capability"
  }
  BeamTest.Assert.Pure.require "selected descriptor workspace should replace caller-supplied routing"
    (overwrittenCancel.workspaceId? == some "selected-workspace")
  BeamTest.Assert.Pure.require "selected descriptor capability should replace caller-supplied authority"
    (overwrittenCancel.daemonCapability? == some "test-capability")
  let selectedStats := selectedClient.sealRequest Beam.Broker.Request.stats
  BeamTest.Assert.Pure.require "selected descriptor workspace should scope optional workspace operations"
    (selectedStats.workspaceId? == some "selected-workspace")

/-- A position printed by the CLI uses the public convention and converts back to the same LSP
position, so callers can paste it into a position argument. -/
@[beam_case pure "cli.args.public-positions"]
private def checkPublicPositions : Except String Unit := do
  let diagnostic : Beam.Broker.StreamDiagnostic := {
    path := "A.lean", uri := "file:///w/A.lean", severity? := some .error, message := "boom"
    range := { start := { line := 2, character := 4 }, «end» := { line := 2, character := 9 } }
  }
  requireSubstringPure "stderr diagnostics print 1-based lines and 0-based characters"
    "A.lean:3:4: boom" (Beam.Cli.formatStreamDiagnostic diagnostic)
  for line in [0, 1, 41] do
    BeamTest.Assert.Pure.require s!"public line round-trips for LSP line {line}"
      (Beam.LSP.Lib.PublicPosition.lineToLsp? (Beam.LSP.Lib.PublicPosition.lineOfLsp line) == some line)
  BeamTest.Assert.Pure.require "public line 0 is rejected" (Beam.LSP.Lib.PublicPosition.lineToLsp? 0).isNone

@[beam_case pure "cli.args.sync-wait-specs"]
private def checkSyncWaitSpecs : Except String Unit := do
  let okResp :=
    (Beam.Broker.Response.success <| toJson ({
      path := "Demo.lean"
      version := 5
      : Beam.Broker.SyncFileResult
    })).withFileProgress { updates := 2, done := true }
  BeamTest.Assert.Pure.require "sync complete message should include version and progress"
    ((Beam.Cli.syncWaitSpec "Demo.lean").completeMsg okResp ==
      "beam: sync complete for Demo.lean (version 5, fp updates=2)")
  BeamTest.Assert.Pure.require "refresh complete message should share sync-like formatting"
    ((Beam.Cli.refreshWaitSpec "Demo.lean").completeMsg okResp ==
      "beam: refresh complete for Demo.lean (version 5, fp updates=2)")
  let publicTodoSpec := Beam.Cli.leanTodoWaitSpec "Demo.lean"
    (some { start := { line := 1, character := 0 }, «end» := { line := 2, character := 3 } }) "todo"
  BeamTest.Assert.Pure.require "todo wait action should accept public wrapper label"
    (publicTodoSpec.action == "todo")
  requireSubstringPure "todo start message should use public wrapper label"
    "beam: querying todo for Demo.lean:2:0-3:3"
    publicTodoSpec.startMsg
  requireSubstringPure "todo complete message should use public wrapper label"
    "beam: todo complete for Demo.lean:2:0-3:3"
    (publicTodoSpec.completeMsg okResp)
  let publicDefinitionSpec := Beam.Cli.leanDefinitionWaitSpec "Demo.lean" 1 2 "definition"
  BeamTest.Assert.Pure.require "definition wait action should accept public wrapper label"
    (publicDefinitionSpec.action == "definition")
  requireSubstringPure "definition start message should use public wrapper label"
    "beam: running definition on Demo.lean:2:2"
    publicDefinitionSpec.startMsg
  let publicSignatureHelpSpec := Beam.Cli.leanSignatureHelpWaitSpec "Demo.lean" 1 2 "signature-help"
  BeamTest.Assert.Pure.require "signature-help wait action should accept public wrapper label"
    (publicSignatureHelpSpec.action == "signature-help")
  requireSubstringPure "signature-help start message should use public wrapper label"
    "beam: running signature-help on Demo.lean:2:2"
    publicSignatureHelpSpec.startMsg
  let publicDocumentSymbolsSpec := Beam.Cli.leanDocumentSymbolsWaitSpec "Demo.lean" "document-symbols"
  BeamTest.Assert.Pure.require "document-symbols wait action should accept public wrapper label"
    (publicDocumentSymbolsSpec.action == "document-symbols")
  requireSubstringPure "document-symbols complete message should use public wrapper label"
    "beam: document-symbols complete for Demo.lean"
    (publicDocumentSymbolsSpec.completeMsg okResp)
  let publicGoalsSpec := Beam.Cli.leanGoalsWaitSpec "Demo.lean" 1 2 .before (some "goals")
  BeamTest.Assert.Pure.require "goals wait action should accept public wrapper label"
    (publicGoalsSpec.action == "goals")
  requireSubstringPure "goals start message should use public wrapper label"
    "beam: running goals on Demo.lean:2:2"
    publicGoalsSpec.startMsg

  let notReadyResp := Beam.Broker.Response.success <| toJson ({
      path := "Demo.lean"
      version := 6
      readiness := {
        blockingErrorCount := 1
        saveReady := false
        reason := "documentErrors"
      }
      : Beam.Broker.SyncFileResult
    })
  requireSubstringPure "sync not-ready message"
    "saveReady=false (documentErrors, blockingErrorCount=1)"
    ((Beam.Cli.syncWaitSpec "Demo.lean").completeMsg notReadyResp)

/-- Global selectors parse before any path is resolved; command text stays opaque. -/
@[beam_case pure "cli.args.global-args"]
private def checkGlobalArgs : Except String Unit := do
  let selectors ← parsed <| Beam.Cli.parseGlobalArgs {} [
    "--root", "relative-root", "--session-dir", "/beam-fixture/session", "stats"]
  BeamTest.Assert.Pure.require "global selectors are kept as written for resolution"
    (selectors == { root? := some "relative-root", sessionDir? := some "/beam-fixture/session", args := ["stats"] })
  let literal := [
    "run-at", "Demo.lean", "1", "0", "0", "--",
    "--root", "/beam-fixture/literal-root", "--session-dir", "/beam-fixture/literal-session", "--pretty"]
  BeamTest.Assert.Pure.require "command-level text is opaque to global parsing"
    ((← parsed <| Beam.Cli.parseGlobalArgs {} literal) == { args := literal })
  for args in [["sync", "Demo.lean", "--pretty"], ["sync", "--pretty"]] do
    let failure ← refusedWith s!"misplaced --pretty in {args}" "place it before the command"
      (Beam.Cli.parseGlobalArgs {} args)
    requireSubstringPure "placement names the command" "lean-beam --pretty sync ..." failure.failure.error.message
  expectRefused "relative session directory" "--session-dir requires an absolute path"
    (Beam.Cli.parseGlobalArgs {} ["--session-dir", "relative-session", "status"])
  for (option, args) in [("--root", ["--root", "/a", "--root", "/b", "status"]),
      ("--session-dir", ["--session-dir", "/a", "--session-dir", "/b", "status"])] do
    expectRefused s!"repeated {option}" s!"{option} was specified more than once" (Beam.Cli.parseGlobalArgs {} args)
  -- A failure keeps the format selected before it, and only that.
  for (args, detail, format) in [
      (["--pretty", "--root"], "--root requires PATH", Beam.Cli.JsonOutputFormat.pretty),
      (["--root"], "--root requires PATH", .compact),
      (["--root", "/r", "--pretty", "--session-dir", "relative"], "--session-dir requires an absolute path", .pretty),
      (["--root", "/r", "--session-dir", "relative", "--pretty"], "--session-dir requires an absolute path", .compact)] do
    let failure ← refusedWith s!"{args}" detail (Beam.Cli.parseGlobalArgs {} args)
    BeamTest.Assert.Pure.require s!"{args} selects its format" (failure.jsonOutputFormat == format)

/-- The message for `path` given as `field`: the product echoes a bounded preview of a long argument
(`cli.args.argument-errors` owns that bound), so the expectation depends on the scratch path. -/
private def echoed (field : String) (path : System.FilePath) (message : String → String) : String :=
  (Beam.Cli.CliFailure.argument field path.toString message).failure.error.message

/-- `--session-dir` accepts a real or absent directory and refuses every linked leaf. -/
@[beam_case inprocess "cli.args.session-dir-exact-leaf" needs "symlinks"]
private def checkSessionDirExactLeaf : IO Unit := withScratchDir fun root => do
  BeamTest.ExactLeafFixture.create root
  for path in [root / "target", root / "absent-session"] do
    match ← (Beam.Cli.parseCliOptions ["--session-dir", path.toString, "status"]).run with
    | .ok _ => pure ()
    | .error _ => throw <| IO.userError s!"session selection rejected a real or absent directory: {path}"
  for name in BeamTest.ExactLeafFixture.linkedLeaves do
    match ← (Beam.Cli.parseCliOptions ["--session-dir", (root / name).toString, "status"]).run with
    | .error failure =>
        require s!"linked session directory {name}: expected invalidParams, got {failure.failure.error.code}"
          (failure.failure.error.code == "invalidParams")
    | .ok _ => throw <| IO.userError s!"session selection followed a link: {name}"

/-- A root behind an unreadable ancestor is a permission failure, not a missing root. -/
@[beam_case inprocess "cli.args.root-unreadable-ancestor" needs "unprivileged" on posix]
private def checkCliRootUnreadableAncestor : IO Unit := withScratchDir fun scratch => do
  let ancestor := scratch / "unreadable-root-ancestor"
  let requested := ancestor / "workspace"
  IO.FS.createDirAll requested
  IO.setAccessRights ancestor {}
  try
    if ← requested.pathExists then
      hostSkip "unprivileged" "host privileges bypass the mode-000 ancestor"
    else
      require "an unreadable ancestor is not reported as missing"
        ((← expectCliErrorMessage "unreadable ancestor"
          (Beam.Cli.parseCliOptions ["--pretty", "--root", requested.toString, "status"])) ==
          echoed "--root" requested (s!"permission denied while resolving workspace root: {·}"))
  finally
    IO.setAccessRights ancestor { user := { read := true, write := true, execution := true } }

/-- Explicit roots and session directories resolve to distinct, typed errors. -/
@[beam_case inprocess "cli.args.root-parsing"]
private def checkCliRootParsing : IO Unit := withScratchDir fun scratch => do
  let missing := scratch / "missing-root"
  require "a missing root has concise wording"
    ((← expectCliErrorMessage "missing root" (Beam.Cli.parseCliOptions ["--root", missing.toString, "serve"])) ==
      echoed "--root" missing (s!"workspace root does not exist: {·}"))
  let file := scratch / "root-file"
  IO.FS.writeFile file "not a workspace"
  expectUsageContains "a file root" (echoed "--root" file (s!"workspace root is not a directory: {·}"))
    (Beam.Cli.parseCliOptions ["--root", file.toString, "status"])
  let loop := scratch / "root-loop"
  BeamTest.Fixture.symlink loop loop .dir
  require "a root loop is not reported as missing"
    ((← expectCliErrorMessage "root loop" (Beam.Cli.parseCliOptions ["--root", loop.toString, "status"])) ==
      echoed "--root" loop (s!"workspace root cannot be resolved: {·}"))
  match ← (Beam.Cli.parseCliOptions ["--pretty", "--root", missing.toString, "status"]).run with
  | .ok _ => throw <| IO.userError "a missing root resolved"
  | .error failure => require "a resolution failure keeps the selected format" (failure.jsonOutputFormat == .pretty)
  let root := scratch / "cli-root"
  let control := root / "shared-control"
  IO.FS.createDirAll control
  let opts ← cliValue <| Beam.Cli.parseCliOptions ["--root", root.toString, "--session-dir", control.toString, "stats"]
  require "explicit CLI root should be canonicalized" (opts.explicitRoot? == some (← Beam.resolveExistingPath root))
  require "explicit session directory should remain an exact selection"
    (opts.explicitControlDir? == some (← Beam.resolveExistingPath control))
  require "global selectors should not leak into command arguments" (opts.args == ["stats"])
  -- The exact session selection is checked at parse time, before any command reads through it.
  let linkedControl := root / "linked-control"
  symlink control linkedControl .dir
  require "a symbolic-link session directory leaf is refused at parse time"
    ((← expectCliErrorMessage "symbolic-link session directory"
      (Beam.Cli.parseCliOptions ["--root", root.toString, "--session-dir", linkedControl.toString, "stats"])) ==
      echoed "--session-dir" linkedControl (s!"--session-dir does not accept a symbolic-link leaf: '{·}'"))
  require "a refused session directory link writes nothing through it" (← control.readDir).isEmpty

/-- Number and enum errors name the field, and echo a bounded, escaped preview. -/
@[beam_case pure "cli.args.argument-errors"]
private def checkArgumentErrors : Except String Unit := do
  expectRefused "a negative number" "-1" (Beam.Cli.parseNatArg "character" "-1")
  expectRefused "a word number" "one" (Beam.Cli.parseNatArg "version" "one")
  expectRefused "a zero line" "1-based positive integer" (Beam.Cli.parseLineArg "line" "0")
  expectRefused "an unknown todo kind" "alien" (Beam.Cli.parseLeanTodoArgs ["--kind", "alien"])
  expectRefused "an unknown goals mode" "unknown" (Beam.Cli.parseLeanGoalsModeArg "unknown")
  for (character, preview) in [('x', "".pushn 'x' 128), ('\x1b', String.join (List.replicate 128 "\\u001b"))] do
    let value := "".pushn character 100000
    let failure ← refusedWith "a large argument" "99872 characters omitted" (Beam.Cli.parseNatArg "version" value)
    let argument := failure.failure.error.data?.bind (·.getObjVal? "argument" |>.toOption)
    BeamTest.Assert.Pure.require s!"a large argument echo is bounded with its field and omitted length: {argument.map (·.compress)}"
      (argument == some (json% {field: "version", preview: $(preview), omittedChars: 99872}))
  let failure ← refusedWith "a control-bearing argument" "Ω-bad"
    (Beam.Cli.parseNatArg "version" "Ω-bad\n\r\t\x1b[31m\x7f\u0085")
  for control in ['\n', '\r', '\t', '\x1b', '\x7f', '\u0085'] do
    BeamTest.Assert.Pure.require s!"control {control.toNat} is escaped" !(failure.failure.error.message.contains control)

@[beam_case inprocess "cli.args.project-root-selection"]
private def checkProjectRootSelection : IO Unit := withScratchDir fun scratch => do
  let root := scratch / "cli-root-selection"
  let leanRoot := root / "lean"
  let rocqRoot := leanRoot / "rocq"
  let nested := rocqRoot / "src"
  IO.FS.createDirAll nested
  IO.FS.writeFile (leanRoot / "lean-toolchain") "leanprover/lean4:stable\n"
  IO.FS.writeFile (rocqRoot / "_RocqProject") "\n"
  let expectedLeanRoot ← Beam.resolveExistingPath leanRoot
  require "Rocq project markers should not affect Lean root inference"
    ((← cliValue <| Beam.Cli.inferInspectionRoot nested) == expectedLeanRoot)
  let explicitLean ← Beam.resolveExistingPath leanRoot
  require "an explicit root should select the requested Lean workspace"
    ((← cliValue <| Beam.Cli.inspectionRoot { explicitRoot? := some explicitLean }) == explicitLean)

  IO.FS.writeFile (rocqRoot / "lean-toolchain") "leanprover/lean4:stable\n"
  let sharedRoot ← Beam.resolveExistingPath rocqRoot
  require "root inference should select the nearest Lean project"
    ((← cliValue <| Beam.Cli.inferInspectionRoot rocqRoot) == sharedRoot)
  -- Session control never infers its project from the working directory.
  for action in ["stop", "recover"] do
    expectUsageContains s!"{action} without --root is a usage error"
      s!"{action} requires an explicit --root PATH" (Beam.Cli.explicitProjectRoot {} action)
  -- A served or attached root must carry a Lean project marker.
  let unmarked := root / "unmarked"
  IO.FS.createDirAll unmarked
  let unmarked ← Beam.resolveExistingPath unmarked
  expectUsageContains "a directory without project markers is a usage error"
    ("workspace root is not a Lean/Lake project: expected lean-toolchain, " ++
      s!"lakefile.toml, or lakefile.lean in {unmarked}")
    (Beam.Cli.requireLeanProjectRoot unmarked)

@[beam_case pure "cli.args.profile-argument-parsing"]
private def checkProfileArgumentParsing : Except String Unit := do
  for (selector, args) in [
      ("stdin", ["--stdin"]),
      ("text-file", ["--text-file", "ProfileProof.lean"]),
      ("raw text", ["--", "exact h"]),
      ("argv text", ["exact", "h"])] do
    let (enabled, remaining) ← parsed <|
      Beam.Cli.parseProfileArg ("--profile" :: args)
    BeamTest.Assert.Pure.require s!"--profile before {selector} should enable profiling" enabled
    BeamTest.Assert.Pure.require s!"--profile before {selector} should preserve the text selector" (remaining == args)

  for (selector, args) in [
      ("stdin", ["--stdin"]),
      ("text-file", ["--text-file", "ProfileProof.lean"]),
      ("raw text", ["--", "exact h"]),
      ("argv text", ["exact", "h"])] do
    let (enabled, remaining) ← parsed <| Beam.Cli.parseProfileArg args
    BeamTest.Assert.Pure.require s!"profiling should default off before {selector}" (!enabled)
    BeamTest.Assert.Pure.require s!"profiling should leave {selector} unchanged when absent" (remaining == args)

  for args in [["--", "ring", "--profile"], ["ring", "--profile"],
      ["--", "--profile"], ["--stdin", "--profile"],
      ["--text-file", "Proof.lean", "--profile"]] do
    expectRefused "misplaced profiling flag should explain its position"
      "place it before the Lean text selector" <| Beam.Cli.parseProfileArg args

  for text in ["exact h --profile", "--profile\nexact h", "trace \"--profile\""] do
    let args := ["--", text]
    let (enabled, remaining) ← parsed <| Beam.Cli.parseProfileArg args
    BeamTest.Assert.Pure.require "profiling flag guard must not scan complete Lean text" (!enabled && remaining == args)
    let literal ← parsed <| Beam.Cli.parseTextArgInput "run-at ProfileProof.lean 1 0 0" remaining
    BeamTest.Assert.Pure.require "complete Lean text must be preserved" (literal == .argv text)

  let (fileEnabled, fileArgs) ← parsed <| Beam.Cli.parseProfileArg ["--text-file", "--profile"]
  BeamTest.Assert.Pure.require "a profiling-looking file name must not be interpreted as a flag"
    (!fileEnabled && fileArgs == ["--text-file", "--profile"])
  let (enabled, literalArgs) ← parsed <|
    Beam.Cli.parseProfileArg ["--profile", "--", "exact h", "--profile"]
  BeamTest.Assert.Pure.require "an enabled profile must leave subsequent Lean arguments unchanged"
    (enabled && literalArgs == ["--", "exact h", "--profile"])

  expectRefused "duplicate profiling selector should fail" "duplicate --profile" <|
    Beam.Cli.parseProfileArg ["--profile", "--profile", "--stdin"]

/-- The envelope fields that the project-daemon client seals in later. -/
private def requireUnsealed (label : String) (request : Beam.Broker.Request) : Except String Unit :=
  BeamTest.Assert.Pure.require s!"{label} leaves routing to the daemon client"
    (request.workspaceId?.isNone && request.clientRequestId?.isNone && request.daemonCapability?.isNone)

private def requirePosition (label : String) (request : Beam.Broker.RequestPosition)
    (version line character : Nat) : Except String Unit :=
  BeamTest.Assert.Pure.require s!"{label} carries the path, accepted version and position"
    (request.path == "Demo.lean" && request.version? == some version &&
      request.line == line && request.character == character)

/-- Typed builder decisions only. Wire names belong to `RequestProtocolTest.flatRequestEncoding`. -/
@[beam_case pure "cli.args.lean-operation-requests"]
private def checkLeanOperationRequests : Except String Unit := do
  let path := "Demo.lean"

  -- The CLI builds typed broker requests directly; MCP input adapters are not shared with it.
  for (label, request, storeHandle?, profile?) in [
      ("runAt", Beam.Cli.leanRunAtRequest path 12 4 2 "exact h", none, none),
      ("runAt --profile", Beam.Cli.leanRunAtRequest path 12 4 2 "exact h" (profile := true), none, some true),
      ("runAt handle", Beam.Cli.leanRunAtRequest path 12 4 2 "exact h" (storeHandle := true), some true, none),
      ("runAt handle --profile",
        Beam.Cli.leanRunAtRequest path 12 4 2 "exact h" (storeHandle := true) (profile := true),
        some true, some true)] do
    requireUnsealed label request
    let .runAt runAt := request.payload | throw s!"{label} built another operation"
    requirePosition label runAt.toRequestPosition 12 4 2
    BeamTest.Assert.Pure.require s!"{label} omits unselected options and sets selected ones"
      (runAt.text == "exact h" && runAt.storeHandle? == storeHandle? && runAt.profile? == profile?)
  expectRefused "runAt missing text should fail at the CLI boundary"
    "usage: lean-beam" (Beam.Cli.parseTextArgInput "run-at Demo.lean 12 4 2" [])

  for (label, request) in [
      ("hover", Beam.Cli.leanHoverRequest path 13 7 3),
      ("signature help", Beam.Cli.leanSignatureHelpRequest path 13 7 3),
      ("definition", Beam.Cli.leanDefinitionRequest path 13 7 3)] do
    requireUnsealed label request
    match label, request.payload with
    | "hover", .hover position | "signature help", .signatureHelp position
    | "definition", .definition position => requirePosition label position 13 7 3
    | _, _ => throw s!"{label} built another operation"
  -- The CLI has no reference limit (MCP defaults to 50) and includes the declaration by default.
  for (includeDeclaration, request) in [
      (true, Beam.Cli.leanReferencesRequest path 13 7 3),
      (false, Beam.Cli.leanReferencesRequest path 13 7 3 false)] do
    let label := s!"references includeDeclaration={includeDeclaration}"
    requireUnsealed label request
    let .references references := request.payload | throw s!"{label} built another operation"
    requirePosition label references.toRequestPosition 13 7 3
    BeamTest.Assert.Pure.require s!"{label} sends the explicit choice and no limit"
      (references.includeDeclaration? == some includeDeclaration && references.limit?.isNone)
  let .documentSymbols symbols := (Beam.Cli.leanDocumentSymbolsRequest path 13).payload
    | throw "document symbols built another operation"
  BeamTest.Assert.Pure.require "document symbols carry the path and version" (symbols.path == path && symbols.version? == some 13)
  let .workspaceSymbols query := (Beam.Cli.leanWorkspaceSymbolsRequest "Demo").payload
    | throw "workspace symbols built another operation"
  BeamTest.Assert.Pure.require "workspace symbols carry the query" (query.query == "Demo")
  let .goals goals := (Beam.Cli.leanGoalsRequest path 13 7 3 .before).payload
    | throw "goals built another operation"
  requirePosition "goals" goals.toRequestPosition 13 7 3
  BeamTest.Assert.Pure.require "goals request carries an explicit mode" (goals.mode? == some .before)

  -- CLI run-with always stores a follow-up handle and sends `linear` explicitly.
  for (label, request, linear, profile?) in [
      ("runWith", Beam.Cli.leanRunWithRequest path sampleBrokerHandle "simp", false, none),
      ("runWith --profile", Beam.Cli.leanRunWithRequest path sampleBrokerHandle "simp" (profile := true),
        false, some true),
      ("runWith --linear --profile",
        Beam.Cli.leanRunWithRequest path sampleBrokerHandle "simp" (linear := true) (profile := true),
        true, some true)] do
    requireUnsealed label request
    let .runWith runWith := request.payload | throw s!"{label} built another operation"
    BeamTest.Assert.Pure.require s!"{label} carries path, text, handle and selectors"
      (runWith.path == path && runWith.text == "simp" &&
        runWith.handle.session == sampleBrokerHandle.session && runWith.handle.epoch == sampleBrokerHandle.epoch &&
        runWith.storeHandle? == some true && runWith.linear? == some linear && runWith.profile? == profile?)
  expectRefused "runWith missing text should fail at the CLI boundary"
    "usage: lean-beam" (Beam.Cli.parseTextArgInput "run-with Demo.lean HANDLE" [])

  let .release release := (Beam.Cli.leanReleaseRequest path sampleBrokerHandle).payload
    | throw "release built another operation"
  BeamTest.Assert.Pure.require "release carries the path and handle"
    (release.path == path && release.handle.session == sampleBrokerHandle.session)
  let .updateFile update := (Beam.Cli.leanUpdateRequest path).payload
    | throw "update built another operation"
  BeamTest.Assert.Pure.require "update carries the path" (update.path == path)
  let .close close := (Beam.Cli.leanCloseRequest path).payload
    | throw "close built another operation"
  BeamTest.Assert.Pure.require "close closes without saving or a diagnostic scope"
    (close.path == path && close.saveArtifacts?.isNone && close.diagnosticScope?.isNone)

  let .syncFile sync := (Beam.Cli.leanSyncRequest path .all).payload
    | throw "sync built another operation"
  BeamTest.Assert.Pure.require "sync carries diagnosticScope and no replay request"
    (sync.path == path && sync.diagnosticScope? == some .all && sync.diagnosticsInResult?.isNone)
  let .refreshFile refresh := (Beam.Cli.leanRefreshRequest path .all).payload
    | throw "refresh built another operation"
  BeamTest.Assert.Pure.require "refresh carries diagnosticScope" (refresh.path == path && refresh.diagnosticScope? == some .all)
  let .saveOlean save := (Beam.Cli.leanSaveRequest path .all).payload
    | throw "save built another operation"
  BeamTest.Assert.Pure.require "save carries diagnosticScope" (save.path == path && save.diagnosticScope? == some .all)
  let .close closeSave := (Beam.Cli.leanCloseSaveRequest path .all).payload
    | throw "close-save should use the close operation"
  BeamTest.Assert.Pure.require "close-save requests artifact save with its diagnostic scope"
    (closeSave.path == path && closeSave.saveArtifacts? == some true && closeSave.diagnosticScope? == some .all)

@[beam_case pure "cli.args.diagnostic-scope"]
private def checkDiagnosticScopeArgs : Except String Unit := do
  let parsers : Array (String × (List String → Beam.Cli.CliParse Beam.Broker.DiagnosticScope)) := #[
    ("sync", Beam.Cli.parseLeanSyncArgs),
    ("refresh", Beam.Cli.parseLeanRefreshArgs),
    ("save", Beam.Cli.parseLeanSaveArgs),
    ("close-save", Beam.Cli.parseLeanCloseSaveArgs)
  ]
  for (label, parse) in parsers do
    BeamTest.Assert.Pure.require s!"{label} diagnostic scope should default to errors"
      ((← parsed <| parse []) == .errors)
    BeamTest.Assert.Pure.require s!"{label} diagnostic scope should accept +all-diagnostics"
      ((← parsed <| parse ["+all-diagnostics"]) == .all)
    expectRefused s!"{label} diagnostic scope should reject obsolete +full"
      "+all-diagnostics" (parse ["+full"])

end BeamTest.Cli.ArgsTest
