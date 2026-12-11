/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import BeamTest.Case
import Beam.Cli.ClientDoctor
import BeamTest.Cli.Support

/-! CLI presentation: responses, progress, diagnostics, hints and final output. -/

open Lean
open BeamTest.Assert (failureMessage require requireFailure requireJsonNull requireJsonString requireFieldAbsent)
open BeamTest.Fixture (symlink snapshot withScratchDir)
open BeamTest.Cli.Support

namespace BeamTest.Cli.PresentationTest

@[beam_case pure "cli.presentation.client-response"]
private def checkClientResponsePresentation : Except String Unit := do
  let semantic := Beam.Broker.Response.success Json.null
  let presented :=
    (Beam.Cli.prepareControlResponse semantic (some "visible-request")).json
  BeamTest.Assert.Pure.requireJsonString
    "presented response" "client_request_id" "visible-request" presented
  match fromJson? (α := Beam.Broker.Response) presented with
  | .ok response =>
      throw s!"presentation-decorated response decoded as semantic response: {(toJson response).compress}"
  | .error _ => pure ()

private inductive StdoutFault where
  /-- The first write fails after a prefix reached the stream. -/
  | write
  /-- Writes succeed; the flush fails. -/
  | flush
deriving BEq

/-- Run `action` through `Cli.run` with a stdout that fails as `fault` says, counting attempts. -/
private def runWithFailingStdout (fault : StdoutFault) (action : Beam.Cli.CliM Unit)
    (output : Beam.Cli.FailureOutput) : IO (Exit × Nat) := do
  let attempts ← IO.mkRef 0
  let exit ← capture do
    let stdout ← IO.getStdout
    let failing := match fault with
      | .write => { stdout with putStr := fun text => do
          attempts.modify (· + 1)
          stdout.putStr (text.take 12).toString
          throw <| IO.userError "fixture stdout write failed" }
      | .flush => { stdout with flush := do
          attempts.modify (· + 1)
          throw <| IO.userError "fixture stdout flush failed" }
    IO.withStdout failing <| Beam.Cli.run (action *> pure 0) output
  pure (exit, ← attempts.get)

/-- A final output is attempted once. When its write or flush fails the CLI exits 1 and writes
nothing after it: a failed write leaves only its prefix, a failed flush the whole output, and no
failure response replaces either. The reference is the same action on a working stdout. -/
private def requireNoReplacement (label : String) (action : Beam.Cli.CliM Unit)
    (output : Beam.Cli.FailureOutput := .jsonAndDiagnostic) (stderr : String := "") : IO Unit := do
  let reference ← capture <| Beam.Cli.run (action *> pure 0) output
  require s!"{label}: the reference run writes its output\n{reference.stderr}" (!reference.stdout.isEmpty)
  for fault in [StdoutFault.write, .flush] do
    let label := s!"{label} ({if fault == .write then "write" else "flush"} fails)"
    let (exit, attempts) ← runWithFailingStdout fault action output
    require s!"{label}: exit {exit.code}\n{exit.stderr}" (exit.code == 1)
    require s!"{label}: {attempts} attempts" (attempts == 1)
    let expected := if fault == .write then (reference.stdout.take 12).toString else reference.stdout
    require s!"{label}: stdout {repr exit.stdout}, expected {repr expected}" (exit.stdout == expected)
    require s!"{label}: stderr names '{stderr}'\n{exit.stderr}" (exit.stderr.contains stderr)

@[beam_case inprocess "cli.presentation.final-response-write"]
private def checkFinalResponseWrite : IO Unit := do
  let saved := Json.mkObj [("module", toJson "Main"), ("sourceHash", toJson "committed")]
  let typedSave : Beam.Broker.SaveOleanResult := {
    module := "Main", sourceHash := "committed", olean := "/beam-fixture/Main.olean"
    ilean := "/beam-fixture/Main.ilean", c := "/beam-fixture/Main.c", trace := "/beam-fixture/Main.olean.trace"
    sync := {
      path := "Main.lean", version := 1, diagnostics := { counts := {} }
      readiness := { saveReady := true, reason := "ok" }
    }
  }
  let cases : Array (String × Option Beam.Output.Operation × Beam.Broker.Response) := #[
    ("control success", none, Beam.Broker.Response.success saved),
    ("committed error", none, Beam.Broker.errorResponseFor .contentModified "checkpoint saved, document changed"
      (some <| Json.mkObj [("saved", saved), ("closed", toJson false)])),
    ("operation success", some (.broker .saveOlean), Beam.Broker.Response.success (toJson typedSave))
  ]
  for (label, operation?, response) in cases do
    let write := match operation? with
      | some operation => Beam.Cli.printOperationResponse operation response (some "writer-test")
      | none => Beam.Cli.printResponse response (some "writer-test")
    -- The typed failure keeps the guard, the correlation and the exact received response.
    let sink ← IO.mkRef ({} : IO.FS.Stream.Buffer)
    let failing := { IO.FS.Stream.ofBuffer sink with
      putStr := fun _ => throw <| IO.userError "fixture final writer failed" }
    let outcome ← IO.withStdout failing write.run
    let .error failure := outcome
      | throw <| IO.userError s!"{label}: failed final writer returned success"
    require s!"{label}: the failure guards against a replacement response" failure.responseStarted
    require s!"{label}: the failure keeps caller correlation" (failure.clientRequestId? == some "writer-test")
    let some data := failure.failure.error.data?
      | throw <| IO.userError s!"{label}: the failure lost the received response"
    require s!"{label}: the failure retains the exact received response"
      ((data.getObjVal? "operationResponse").toOption == some (toJson response))
    requireNoReplacement label write (stderr := "could not write the final JSON response")
  -- A raw owner-cleanup error replaces the typed writer failure; the owner scope keeps the guard.
  requireNoReplacement "owner cleanup" (stderr := "fixture owner cleanup failed") <|
    Beam.Cli.withOwnerResponse fun printReadiness => do
      try
        printReadiness <| Beam.Broker.Response.success <| Json.mkObj [("state", toJson "running")]
      finally
        let cleanup : IO Unit := throw <| IO.userError "fixture owner cleanup failed"
        cleanup
  -- Reports take the same writer guard in both formats.
  withScratchDir fun root => do
    for (mode, json, output) in [("text", false, Beam.Cli.FailureOutput.text), ("json", true, .json)] do
      requireNoReplacement s!"{mode} doctor report" (output := output) <|
        Beam.Cli.doctor root (fun _ => pure ["fixture inspection complete"]) { explicitRoot? := some root } json

@[beam_case pure "cli.presentation.workspace-output"]
private def checkWorkspaceOutputPresentation : Except String Unit := do
  let first : Beam.WorkspaceOutput.Chunk := { source := .stderr, text := "config line 9791 ünïcödé " }
  let (state, initial) := ({} : Beam.Cli.WorkspaceOutputFormat).render first
  BeamTest.Assert.Pure.require "ordinary fragments must not wait for a newline" (initial == first.text)
  let (state, marker) := state.render { first with text := "935 ünïcödé", omittedBefore := true }
  BeamTest.Assert.Pure.require "omission marker must have its own line"
    (marker == "\nbeam: earlier workspace output omitted\n")
  let (state, remainder) := state.render { first with text := " ✔ continuation" }
  BeamTest.Assert.Pure.require "a truncated line may span multiple chunks" remainder.isEmpty
  let (state, recovered) := state.render { first with text := "\nconfig line 9793 ünïcödé ✔\nlast fragment" }
  BeamTest.Assert.Pure.require "resume at the next complete line without losing its Unicode text"
    (recovered == "config line 9793 ünïcödé ✔\nlast fragment")
  let (_, ending) := state.render { first with text := " complete\n" }
  BeamTest.Assert.Pure.require "ordinary fragments after recovery remain unchanged" (ending == " complete\n")
  let (_, atStart) := ({} : Beam.Cli.WorkspaceOutputFormat).render
    { first with text := "partial\nnext\n", omittedBefore := true }
  BeamTest.Assert.Pure.require "a gap at a line boundary must not add an empty line"
    (atStart == "beam: earlier workspace output omitted\nnext\n")

private inductive WaitEvent where
  /-- Poll `offset` ns after the base with the output counter; expect this reminder, if any. -/
  | poll (offset output : Nat) (expected : Option Nat)
  /-- Shown progress or a diagnostic `offset` ns after the base. -/
  | touch (offset : Nat)
  /-- Beam wrote its own line; the counter now reads `output`. -/
  | observe (output : Nat)

/-- Waiting reminders own their cadence here, so no installed case asserts a wall-clock window.
Times start at a non-zero monotonic base and the counter at a non-zero value, so a reminder must
report time since `start`, not uptime, and `start` must keep the counter it was given. -/
@[beam_case pure "cli.presentation.wait-reminders"]
private def checkWaitReminders : Except String Unit := do
  let s (seconds : Nat) : Nat := seconds * 1_000_000_000
  let base := s 100
  let scripts : List (String × List WaitEvent) := [
    ("quiet waits repeat at exact 5 s boundaries, reporting time since start",
      [.poll (s 5 - 1) 7 none, .poll (s 5) 7 (some 5), .poll (s 10 - 1) 7 none, .poll (s 10) 7 (some 10),
        .poll (s 17) 7 (some 17), .poll (s 22 - 1) 7 none, .poll (s 22) 7 (some 22)]),
    ("active output suppresses reminders, then quiet resumes them",
      [.poll (s 2) 8 none, .poll (s 6) 9 none, .poll (s 10) 10 none, .poll (s 14) 11 none,
        .poll (s 19 - 1) 11 none, .poll (s 19) 11 (some 19)]),
    ("new output after a quiet interval is activity, not a reminder",
      [.poll (s 9) 8 none, .poll (s 14 - 1) 8 none, .poll (s 14) 8 (some 14)]),
    ("shown progress resets the interval",
      [.touch (s 4), .poll (s 9 - 1) 7 none, .poll (s 9) 7 (some 9), .touch (s 12),
        .poll (s 17 - 1) 7 none, .poll (s 17) 7 (some 17)]),
    ("a late progress timestamp cannot move activity back",
      [.poll (s 3) 8 none, .touch (s 1), .poll (s 8 - 1) 8 none, .poll (s 8) 8 (some 8)]),
    ("a late poll with new output cannot move activity back",
      [.touch (s 6), .poll (s 4) 8 none, .poll (s 11 - 1) 8 none, .poll (s 11) 8 (some 11)]),
    ("Beam's own reminder line is not workspace output",
      [.poll (s 5) 7 (some 5), .observe 8, .poll (s 10 - 1) 8 none, .poll (s 10) 8 (some 10)])
  ]
  for (label, events) in scripts do
    let mut state := Beam.Cli.WaitReminder.start base 7
    for event in events do
      match event with
      | .touch offset => state := state.touch (base + offset)
      | .observe output => state := state.observe output
      | .poll offset output expected =>
          let (next, reminder) := state.poll (base + offset) output
          state := next
          BeamTest.Assert.Pure.require s!"{label}: poll at +{offset} ns expected {expected}, got {reminder}"
            (reminder == expected)

private def streamDiagnostic (severity? : Option Lsp.DiagnosticSeverity) (message : String)
    (completionBlocking : Bool := false) (line character : Nat := 0) :
    Beam.Broker.StreamDiagnostic := {
  path := "Sub/A.lean", uri := "file:///w/Sub/A.lean", severity?, message, completionBlocking
  range := { start := { line, character }, «end» := { line, character := character + 1 } }
}

/-- Each streamed stderr diagnostic is one line: severity, marker only when completion-blocking,
`path:line:character` with a 1-based line and 0-based character, and a condensed message. -/
@[beam_case pure "cli.presentation.stream-diagnostics"]
private def checkStreamDiagnosticLines : Except String Unit := do
  let rows : List (String × Beam.Broker.StreamDiagnostic × String) := [
    ("blocking error",
      streamDiagnostic (some .error) "boom" (completionBlocking := true) (line := 2) (character := 4),
      "beam: diagnostic error completionBlocking=true Sub/A.lean:3:4: boom"),
    ("non-blocking error",
      streamDiagnostic (some .error) "boom" (line := 2) (character := 4),
      "beam: diagnostic error Sub/A.lean:3:4: boom"),
    ("warning at the first position",
      streamDiagnostic (some .warning) "unused variable `x`",
      "beam: diagnostic warning Sub/A.lean:1:0: unused variable `x`"),
    ("information", streamDiagnostic (some .information) "note" (line := 9) (character := 17),
      "beam: diagnostic info Sub/A.lean:10:17: note"),
    ("hint", streamDiagnostic (some .hint) "try this",
      "beam: diagnostic hint Sub/A.lean:1:0: try this"),
    ("missing severity", streamDiagnostic none "unclassified",
      "beam: diagnostic diagnostic Sub/A.lean:1:0: unclassified"),
    ("multi-line message",
      streamDiagnostic (some .error) "first\n  second \n\n\tthird\n",
      "beam: diagnostic error Sub/A.lean:1:0: first / second / third")]
  for (label, diagnostic, expected) in rows do
    let actual := Beam.Cli.formatStreamDiagnostic diagnostic
    BeamTest.Assert.Pure.require s!"{label}: expected {expected.quote}, got {actual.quote}" (actual == expected)

private def probeRequest (payload : Beam.Broker.RequestPayload) : Beam.Broker.Request := { payload }

private def runAtRequest (text : String) : Beam.Broker.Request :=
  probeRequest <| .runAt {
    toRequestPosition := { path := "Demo.lean", version? := some 1, line := 0, character := 0 }
    text }

private def runAtResponse (success : Bool) : Beam.Broker.Response :=
  .success <| toJson ({ success } : Beam.LSP.RunAt.Result)

private def literalBackslashNewlineHint (clientRequestId? : Option String := none) : String :=
  let prefixText := match clientRequestId? with
    | some id => s!"beam[{id}]:"
    | none => "beam:"
  prefixText ++ " hint: the probe text contains the literal characters '\\n'; " ++
    "if you meant a real newline, use --stdin or --text-file.\n"

/-- The failed-probe notes: the "failed inside Lean" summary needs a completed `success: false`
result, and the literal `\n` hint also needs text with no real newline. -/
@[beam_case inprocess "cli.presentation.probe-failure-notes"]
private def checkProbeFailureNotes : IO Unit := do
  let summary := some "beam: run_at probe failed inside Lean; the request completed and returned result.success=false"
  require "a completed unsuccessful probe is reported as failed inside Lean"
    (Beam.Cli.runAtPayloadSummary? "run_at" "probe" (runAtResponse false) == summary)
  require "a successful probe has no failure note"
    ((Beam.Cli.runAtPayloadSummary? "run_at" "probe" (runAtResponse true)).isNone)
  require "a broker error has no completed-probe note"
    ((Beam.Cli.runAtPayloadSummary? "run_at" "probe"
      (Beam.Broker.errorResponseFor .invalidParams "bad request")).isNone)
  let hintOutput (req : Beam.Broker.Request) (resp : Beam.Broker.Response)
      (clientRequestId? : Option String := none) : IO String :=
    Prod.fst <$> IO.FS.withIsolatedStreams
      (Beam.Cli.maybeEmitLiteralBackslashNewlineHint clientRequestId? req resp)
  let literal := "exact h\\n  rfl"
  let hint := literalBackslashNewlineHint
  let actual ← hintOutput (runAtRequest literal) (runAtResponse false)
  require s!"literal backslash-n hint: expected {hint.quote}, got {actual.quote}" (actual == hint)
  let correlated ← hintOutput (runAtRequest literal) (runAtResponse false) (some "req-7")
  require s!"correlated hint: got {correlated.quote}"
    (correlated == literalBackslashNewlineHint (some "req-7"))
  let continuation := probeRequest <| .runWith {
    path := "Demo.lean", text := literal
    handle := { workspaceId := "w", epoch := 1, session := "s", raw := toJson "raw" } }
  let continued ← hintOutput continuation (runAtResponse false)
  require s!"run_with literal hint: got {continued.quote}" (continued == hint)
  for (label, req, resp) in [
      ("a successful probe", runAtRequest literal, runAtResponse true),
      ("ordinary text", runAtRequest "exact h", runAtResponse false),
      ("text with a real newline as well", runAtRequest "a\\nb\nc", runAtResponse false),
      ("a broker error",
        runAtRequest literal, Beam.Broker.errorResponseFor .invalidParams "bad request"),
      ("a non-probe request", probeRequest .listWorkspaces, runAtResponse false)] do
    let actual ← hintOutput req resp
    require s!"{label} must print no hint, got {actual.quote}" actual.isEmpty

/-- The CLI hint as `callBrokerWithProgress` derives it: from the reply's projected error. -/
private def recoveryHintFor? (code : Beam.Broker.BrokerFailureCode) (data : Json) : Option String :=
  match Beam.Broker.errorResponseFor code "failed" (some data) with
  | .errorResult failure =>
      Beam.Cli.responseRecoveryHint? (Beam.Output.OutputError.fromOperationFailure (.broker .syncFile) failure)
  | .successResult .. => none

@[beam_case pure "cli.presentation.recovery-hints"]
private def checkCliRecoveryHints : Except String Unit := do
  let staleData (plan : Json) := Json.mkObj [
    ("targetPath", toJson "SaveSmoke/A.lean"),
    ("staleDirectDeps", Json.arr #[]),
    ("saveDeps", toJson #["SaveSmoke/B.lean"]),
    ("completionBlockingDiagnostics", Json.arr #[]),
    ("recoveryPlan", plan)
  ]
  let plan := toJson (#[
    Beam.Broker.RecoveryStep.save "SaveSmoke/B.lean",
    .refresh "SaveSmoke/A.lean"
  ] : Array Beam.Broker.RecoveryStep)
  let some hint := recoveryHintFor? .syncBarrierIncomplete (staleData plan)
    | throw "syncBarrierIncomplete should produce a CLI recovery hint"
  requireSubstringPure "syncBarrier recovery hint" "lean-beam save \"SaveSmoke/B.lean\"" hint
  requireSubstringPure "syncBarrier recovery hint" "lean-beam refresh \"SaveSmoke/A.lean\"" hint
  BeamTest.Assert.Pure.require "syncBarrier recovery must not suggest an external build" (!hint.contains "lake build")
  requireSubstringPure "syncBarrier recovery must stop on failure" "stop if a step fails" hint
  requireSubstringPure "syncBarrier recovery must inspect readiness" "save readiness" hint

  -- Data the JSON reply cannot project gives no hint either: no guessed commands.
  BeamTest.Assert.Pure.require "syncBarrier missing plan must not invent fallback commands"
    (recoveryHintFor? .syncBarrierIncomplete (Json.mkObj [("targetPath", toJson "SaveSmoke/A.lean")])).isNone
  for malformed in [toJson (#[] : Array String), toJson #[toJson (1 : Nat)]] do
    BeamTest.Assert.Pure.require "empty or malformed plans must not produce guessed recovery commands"
      (recoveryHintFor? .syncBarrierIncomplete (staleData malformed)).isNone

  let workerData (recovery : Json) := Json.mkObj [("recovery", recovery)]
  let some workerHint := recoveryHintFor? .workerExited (workerData (json% {kind: "newBackend"}))
    | throw "a new-backend recovery should produce a CLI recovery hint"
  requireSubstringPure "new-backend hint" "starts a fresh backend" workerHint
  let some syncHint := recoveryHintFor? .workerExited (workerData (json% {kind: "sync", uri: "file:///A.lean"}))
    | throw "a sync recovery should produce a CLI recovery hint"
  requireSubstringPure "sync hint" "synchronize file:///A.lean" syncHint
  -- V1: a field another kind owns makes the reply a projection error, so there is no hint.
  for recovery in [json% {kind: "newBackend", uri: "file:///A.lean"}, json% {kind: "sync"}] do
    BeamTest.Assert.Pure.require s!"recovery {recovery.compress} is rejected by the decoder"
      (fromJson? (α := Beam.Broker.WorkerRecovery) recovery).toOption.isNone
    BeamTest.Assert.Pure.require s!"recovery {recovery.compress} gives no CLI hint"
      (recoveryHintFor? .workerExited (workerData recovery)).isNone

@[beam_case inprocess "cli.presentation.client-doctor-isolation"]
private def checkClientDoctorFailureIsolation : IO Unit := do
  let failed ← Beam.Cli.ClientDoctor.inspectSafely .codex false do
    throw <| IO.userError "DOCTOR_SECRET_SENTINEL"
  require "client inspection faults must not expose exception contents"
    (failed.findings.size == 1 && failed.findings[0]?.any (·.code == "inspection.failed") &&
      !Beam.Cli.hasSubstring ((toJson failed).compress) "DOCTOR_SECRET_SENTINEL")
  require "client inspection faults are incomplete, not absent"
    (failed.mcp == .unverified && failed.skill == .unverified && failed.discovered)
  let explicit ← Beam.Cli.ClientDoctor.inspectSafely .pi true do
    throw <| IO.userError "DOCTOR_SECRET_SENTINEL"
  require "inspection faults retain explicit scope and Pi's lack of MCP"
    (explicit.mcp == .notApplicable && explicit.skill == .outOfScope)

private def clientReport (severity : String) : Beam.Cli.ClientDoctor.Report := {
  workspace := "fixture"
  clients := #[{
    client := .codex
    findings := match severity with
      | "0" => #[]
      | "1" => #[{ code := "fixture.error", status := .error, message := "fixture" }]
      | _ => #[{ code := "fixture.incomplete", status := .unknown, message := "fixture" }]
  }]
}

@[beam_case inprocess "cli.presentation.client-report-output"]
private def checkClientReportOutput : IO Unit := do
  for severity in ["0", "1", "2"] do
    let report := clientReport severity
    for format in [Beam.Cli.JsonOutputFormat.compact, .pretty] do
      for stream in ["write", "flush"] do
        let attempts ← IO.mkRef 0
        let fail := do
          attempts.modify (· + 1)
          throw <| IO.userError "fixture report output failed"
        let stdout ← IO.getStdout
        let failing := if stream == "write" then { stdout with putStr := fun _ => fail }
          else { stdout with putStr := fun _ => pure (), flush := fail }
        let .error failure ← IO.withStdout failing <|
            (Beam.Cli.ClientDoctor.emitReport report { json := true } format).run
          | throw <| IO.userError "report output failure was ignored"
        require "report output attempted once" ((← attempts.get) == 1)
        require "report output suppresses fallback JSON" failure.responseStarted
        require "report output retains selected JSON format" (failure.jsonOutputFormat == format)
        require "report output retains diagnostic exit status"
          (failure.exitCode == max 1 report.exitCode)
        let some data := failure.failure.error.data?
          | throw <| IO.userError "report output lost its completed inspection"
        require "report output retains the typed report at the output boundary"
          ((data.getObjVal? "inspection").toOption == some (toJson report))

end BeamTest.Cli.PresentationTest
