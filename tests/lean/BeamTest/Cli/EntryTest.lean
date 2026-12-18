/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import Beam.Cli
import Beam.JsonPretty
import BeamTest.Assert
import BeamTest.Case
import BeamTest.Cli.Support
import BeamTest.Fixture

/-!
The CLI entry point (C1): exit status, stream bytes, input admission and dispatch order, observed by
running `Beam.Cli.main` with captured standard streams. Stream redirection is thread-local, so
concurrent cases do not share streams. What needs the real process (environment variables, the
working directory, an installation record, a blocking FIFO) stays in `test_cli_process.py`.
-/

open Lean
open BeamTest.Assert (require requireEq requireJsonEq requireFieldAbsent requireJsonBool requireJsonString requireObjVal)
open BeamTest.Fixture (SymlinkKind symlink withScratchDir)
open BeamTest.Cli.Support (Exit capture)

namespace BeamTest.Cli.EntryTest

def runCli (args : List String) (stdin : String := "") : IO Exit :=
  capture (Beam.Cli.main args) stdin

/-- Run with `--root workspace`, so no request can select the checkout from the working directory. -/
def runIn (workspace : System.FilePath) (args : List String) (stdin : String := "") : IO Exit :=
  runCli ("--root" :: workspace.toString :: args) stdin

/-- An empty workspace that must never gain session state. -/
def withWorkspace (check : System.FilePath → IO Unit) : IO Unit := withScratchDir fun base => do
  let workspace := base / "workspace"
  IO.FS.createDirAll workspace
  check workspace
  require "a CLI failure created session state" (!(← (workspace / ".beam").pathExists))

/-- One JSON failure on stdout and exactly one `beam:` summary line on stderr. -/
def requireCliFailure (label : String) (exit : Exit) (code : String) (status : UInt32) : IO Json := do
  require s!"{label}: exit {exit.code}, expected {status}\nstdout: {exit.stdout}\nstderr: {exit.stderr}"
    (exit.code == status)
  let response ← IO.ofExcept <| (Json.parse exit.stdout).mapError
    (IO.userError s!"{label}: stdout is not one JSON value: {·}\n{exit.stdout}")
  requireJsonBool label "ok" false response
  let error ← requireObjVal label "error" response
  requireJsonString label "code" code error
  let summaries := exit.stderr.splitOn "\n" |>.filter fun line =>
    line.startsWith "beam:" || line.startsWith "beam["
  require s!"{label}: expected one summary line on stderr:\n{exit.stderr}" (summaries.length == 1)
  pure error

def stderrLines (exit : Exit) : List String :=
  exit.stderr.splitOn "\n" |>.filter (!·.isEmpty)

def message (label : String) (error : Json) : IO String :=
  IO.ofExcept <| (error.getObjValAs? String "message").mapError (IO.userError s!"{label}: {·}")

def argumentField (label : String) (error : Json) : IO String := do
  let argument ← requireObjVal label "argument" (← requireObjVal label "data" error)
  IO.ofExcept <| (argument.getObjValAs? String "field").mapError (IO.userError s!"{label}: {·}")

/-- A short relative path that must not exist. Messages name a path as given, so a path whose length
the case controls keeps them verbatim; `cli.args.argument-errors` owns eliding long values. Relative paths
resolve against the engine's working directory, the checkout, where the name must be absent. -/
def absent (name : String) : IO System.FilePath := do
  let path : System.FilePath := name
  require s!"'{path}' exists in the engine's working directory" (!(← path.pathExists))
  pure path

def requireHumanError (label : String) (exit : Exit) (status : UInt32 := 2) : IO Unit :=
  require s!"{label}: expected a human error (exit {status}, no stdout)\nexit {exit.code}\nstdout: {exit.stdout}\nstderr: {exit.stderr}"
    (exit.code == status && exit.stdout.isEmpty && exit.stderr.startsWith "beam: ")

@[beam_case inprocess "cli.entry.help"]
def help : IO Unit := withWorkspace fun workspace => do
  for command in ["-h", "--help", "help"] do
    let exit ← runIn workspace [command]
    require s!"{command}: human output\n{exit.stderr}" (exit.code == 0 && exit.stderr.isEmpty)
    require s!"{command}: usage\n{exit.stdout}" (exit.stdout.startsWith "usage:\n  lean-beam --version\n")

@[beam_case inprocess "cli.entry.human-command-errors"]
def humanCommandErrors : IO Unit := withWorkspace fun workspace => do
  for args in [["prune", "--unknown"], ["-h", "--unknown"], ["help", "--unknown"], ["version", "--unknown"]] do
    requireHumanError (" ".intercalate args) (← runIn workspace args)
  let missing ← absent "beam-test-missing-root"
  for command in ["-h", "--help", "--version"] do
    let exit ← runCli ["--root", missing.toString, command]
    requireHumanError command exit
    requireEq s!"{command}: root failure" exit.stderr s!"beam: workspace root does not exist: {missing}\n"

/-- The same response in both formats, in presentation order; `sync` without a file is an error. -/
@[beam_case inprocess "cli.entry.json-format"]
def jsonFormat : IO Unit := withWorkspace fun workspace => do
  for (command, status) in [("status", (0 : UInt32)), ("sync", 2)] do
    let compact ← runCli ["--root", workspace.toString, command]
    let pretty ← runCli ["--pretty", "--root", workspace.toString, command]
    require s!"{command}: exit status\n{compact.stderr}\n{pretty.stderr}"
      (compact.code == status && pretty.code == status)
    let value ← IO.ofExcept <| (Json.parse compact.stdout).mapError IO.userError
    requireEq s!"{command}: compact is one line" compact.stdout (Beam.orderedJsonCompact value ++ "\n")
    requireEq s!"{command}: pretty is the same value" pretty.stdout (Beam.orderedJsonPretty value ++ "\n")
    require s!"{command}: pretty spans lines" ((pretty.stdout.splitOn "\n").length > 2)
    if command == "sync" then
      discard <| requireCliFailure command compact "invalidParams" 2

@[beam_case inprocess "cli.entry.usage"]
def usage : IO Unit := withWorkspace fun workspace => do
  for (args, detail) in [
    ([], "a command is required"),
    (["synk"], "synk"),
    (["sync"], "sync"),
    (["hover", "Main.lean"], "hover"),
    (["--session-dir"], "--session-dir"),
    (["recover", "--wrong"], "--wrong"),
    (["feedback-report", "--input"], "--input"),
    (["feedback-report", "--unknown"], "--unknown"),
    -- The language selector was removed; `serve` takes no argument, so it is refused, not ignored.
    (["serve", "lean"], "invalid arguments for 'serve': lean")
  ] do
    let label := " ".intercalate args
    let exit ← runIn workspace args
    let error ← requireCliFailure label exit "invalidParams" 2
    require s!"{label}: names '{detail}'" ((← message label error).contains detail)
    require s!"{label}: short usage\n{exit.stderr}" (exit.stderr.length < 600)
  let exit ← runCli ["--root"]
  let error ← requireCliFailure "--root" exit "invalidParams" 2
  require "--root: names the option" ((← message "--root" error).contains "--root")

/-- Dispatch parses before it selects a project: the workspace has no Lean project or session. -/
@[beam_case inprocess "cli.entry.arguments-precede-project"]
def argumentsPrecedeProject : IO Unit := withWorkspace fun workspace => do
  for (args, detail) in [
    (["hover", "Main.lean", "1", "-1", "0"], "-1"),
    (["hover", "Main.lean", "1", "0", "0"], "1-based positive integer"),
    (["run-at", "Main.lean", "one", "1", "0", "#check 1"], "one"),
    (["run-at", "Main.lean", "1", "0", "0", "#check 1"], "1-based positive integer"),
    (["todo", "Main.lean", "1", "0", "0", "1", "0"], "1-based positive integer"),
    (["todo", "Main.lean", "1", "1", "0", "2", "0", "--kind", "alien"], "alien"),
    (["goals", "unknown", "Main.lean", "1", "1", "0"], "unknown"),
    (["run-at", "Main.lean", "invalid-version", "0", "0", "--", "doctor", "--json"], "invalid-version")
  ] do
    let label := " ".intercalate args
    let exit ← runIn workspace args
    let error ← requireCliFailure label exit "invalidParams" 2
    require s!"{label}: names '{detail}'" ((← message label error).contains detail)
    require s!"{label}: usage on stderr" (exit.stderr.contains "usage:")

@[beam_case inprocess "cli.entry.missing-root"]
def missingRoot : IO Unit := do
  let missing ← absent "beam-test-missing-root"
  let exit ← runCli ["--root", missing.toString, "status"]
  let text ← message "missing root" (← requireCliFailure "missing root" exit "invalidParams" 2)
  requireEq "missing root message" text s!"workspace root does not exist: {missing}"
  requireEq "missing root stderr" exit.stderr s!"beam: {text}\n"

def namedInputCommands (path : System.FilePath) : List (String × List String) := [
  ("--text-file", ["run-at", "Main.lean", "1", "1", "0", "--text-file", path.toString]),
  ("--handle-file", ["run-with", "Main.lean", "--handle-file", path.toString, "simp"])
]

def requireNamedInputRefused (workspace path : System.FilePath) (detail : String) : IO Unit := do
  for (option, args) in namedInputCommands path do
    let error ← requireCliFailure option (← runIn workspace args) "invalidParams" 2
    let text ← message option error
    require s!"{option}: expected '{detail}' in '{text}'" (text.contains detail)
    requireEq s!"{option}: argument field" (← argumentField option error) option

@[beam_case inprocess "cli.entry.named-input-directory"]
def namedInputDirectory : IO Unit := withWorkspace fun workspace =>
  requireNamedInputRefused workspace workspace "requires a regular file"

@[beam_case inprocess "cli.entry.named-input-missing"]
def namedInputMissing : IO Unit := withWorkspace fun workspace => do
  let missing ← absent "beam-test-missing-named-input"
  for (option, args) in namedInputCommands missing do
    let error ← requireCliFailure option (← runIn workspace args) "invalidParams" 2
    let text ← message option error
    require s!"{option}: names option and path: {text}"
      (text.startsWith s!"cannot read {option} '{missing}': no such file")
    requireEq s!"{option}: argument field" (← argumentField option error) option

@[beam_case inprocess "cli.entry.named-input-unreadable" needs "unprivileged" on posix]
def namedInputUnreadable : IO Unit := withWorkspace fun workspace => do
  let target := workspace / "unreadable-named-input"
  IO.FS.writeFile target "{}"
  IO.setAccessRights target {}
  try
    requireNamedInputRefused workspace target "cannot read"
  finally
    IO.setAccessRights target { user := { read := true, write := true } }

@[beam_case inprocess "cli.entry.named-input-device" on posix]
def namedInputDevice : IO Unit := withWorkspace fun workspace =>
  requireNamedInputRefused workspace "/dev/null" "requires a regular file"

@[beam_case inprocess "cli.entry.named-input-links" on posix]
def namedInputLinks : IO Unit := withWorkspace fun workspace => do
  let loop := workspace / "input-loop"
  symlink loop loop .file
  requireNamedInputRefused workspace loop "cannot resolve"
  let target := workspace / "regular-input"
  IO.FS.writeFile target "{}"
  let link := workspace / "regular-input-link"
  symlink target link .file
  -- Admitted inputs reach the next check: project selection, then handle decoding.
  let [(_, textArgs), (_, handleArgs)] := namedInputCommands link | unreachable!
  let text ← message "linked text" (← requireCliFailure "linked text" (← runIn workspace textArgs) "invalidParams" 2)
  require s!"linked text reaches project selection: {text}"
    (text.startsWith "workspace root is not a Lean/Lake project: ")
  let handle ← message "linked handle" (← requireCliFailure "linked handle" (← runIn workspace handleArgs) "invalidParams" 2)
  require s!"linked handle reaches decoding: {handle}" (handle.startsWith "invalid handle payload: ")

@[beam_case inprocess "cli.entry.stdin-inputs"]
def stdinInputs : IO Unit := withWorkspace fun workspace => do
  let text ← runIn workspace ["run-at", "Main.lean", "1", "1", "0", "--stdin"] "#check Nat"
  let textMessage ← message "stdin text" (← requireCliFailure "stdin text" text "invalidParams" 2)
  require s!"stdin text reaches project selection: {textMessage}"
    (textMessage.startsWith "workspace root is not a Lean/Lake project: ")
  let handle ← runIn workspace ["run-with", "Main.lean", "-", "simp"] "{}"
  let handleMessage ← message "stdin handle" (← requireCliFailure "stdin handle" handle "invalidParams" 2)
  require s!"stdin handle reaches decoding: {handleMessage}" (handleMessage.startsWith "invalid handle payload: ")
  -- Refused before any request or stdin read.
  let both ← runIn workspace ["run-with", "Main.lean", "-", "--stdin"] "{\"unread\": true}"
  let error ← requireCliFailure "both from stdin" both "invalidParams" 2
  requireEq "both from stdin" (← message "both from stdin" error) <|
    "cannot read both handle json and continuation text from stdin; " ++
    "pass the handle inline, use --handle-file, or use --text-file for the text"
  requireFieldAbsent "both from stdin" "data" error

@[beam_case inprocess "cli.entry.invalid-inline-handle"]
def invalidInlineHandle : IO Unit := withWorkspace fun workspace => do
  let exit ← runIn workspace ["run-with", "Main.lean", "{invalid", "simp"]
  let error ← requireCliFailure "inline handle" exit "invalidParams" 2
  let text ← message "inline handle" error
  require s!"inline handle: {text}" (text.startsWith "invalid handle json: ")
  requireEq "inline handle field" (← argumentField "inline handle" error) "handle json"

def requireEscaped (label : String) (exit : Exit) : IO Unit := do
  for control in ["\r", "\t", "\x1b", "\x7f", "\u0085"] do
    require s!"{label}: raw {repr control} on stderr" (!exit.stderr.contains control)
  require s!"{label}: escaped escape" (exit.stderr.contains "\\u001b")

/-- Stderr never carries raw controls: an argument preview is escaped where it is built, and the
summary line escapes any other failure text, while stdout keeps the exact message. -/
@[beam_case inprocess "cli.entry.controls-escaped"]
def controlsEscaped : IO Unit := withWorkspace fun workspace => do
  let raw := "Ω-bad\n\r\t\x1b[31m\x7f\u0085"
  let exit ← runIn workspace ["hover", "Main.lean", raw, "0", "0"]
  discard <| requireCliFailure "argument" exit "invalidParams" 2
  requireEscaped "argument" exit
  requireEq "argument: stderr lines" (stderrLines exit).length 2
  let exit ← capture <| Beam.Cli.run (throw <| Beam.Cli.CliFailure.setup s!"fixture {raw}")
  let error ← requireCliFailure "summary" exit "setupError" 1
  requireEscaped "summary" exit
  requireEq "summary: stdout keeps the exact message" (← message "summary" error) s!"fixture {raw}"

/-- The remedy for a missing owner, and its copyable display: `shell` spells the command line. -/
private def noLiveOwnerRemedy (shell : List String → String) : IO Unit := withWorkspace fun workspace => do
  -- No quote or control character, so each displayed word is its argument in single quotes.
  require s!"scratch path needs no escaping: {workspace}"
    (workspace.toString.toList.all fun c => c != '\'' && c.toNat >= 32)
  let exit ← runIn workspace ["stats"]
  let error ← requireCliFailure "no live owner" exit "noLiveSession" 3
  let arguments := ["--root", workspace.toString, "--session-dir", (workspace / ".beam").toString, "serve"]
  requireJsonEq "remedy command" (← requireObjVal "remedy" "remedy_command" (← requireObjVal "data" "data" error))
    (Json.mkObj [("executable", "lean-beam"), ("arguments", toJson arguments)])
  requireEq "copyable remedy" ((stderrLines exit).getLast!) (shell ("lean-beam" :: arguments))

private def singleQuoted (words : List String) : String :=
  " ".intercalate (words.map fun word => s!"'{word}'")

@[beam_case inprocess "cli.entry.no-live-owner-remedy" on posix]
def posixRemedy : IO Unit := noLiveOwnerRemedy singleQuoted

/-- PowerShell runs a quoted executable only through its call operator. -/
@[beam_case inprocess "cli.entry.no-live-owner-remedy-powershell" on windows]
def powershellRemedy : IO Unit := noLiveOwnerRemedy fun words => "& " ++ singleQuoted words

@[beam_case inprocess "cli.entry.control-bearing-remedy" on posix]
def controlBearingRemedy : IO Unit := withWorkspace fun workspace => do
  let project := workspace / "project Ω 'space\nwith-escape\x1b[31m"
  IO.FS.createDirAll project
  let exit ← runCli ["--root", project.toString, "stats"]
  let error ← requireCliFailure "control remedy" exit "noLiveSession" 3
  let command ← requireObjVal "remedy" "remedy_command" (← requireObjVal "data" "data" error)
  requireJsonEq "exact arguments" (← requireObjVal "remedy" "arguments" command)
    (toJson ["--root", project.toString, "--session-dir", (project / ".beam").toString, "serve"])
  let lines := stderrLines exit
  require s!"two escaped stderr lines:\n{exit.stderr}" (lines.length == 2 && !exit.stderr.contains "\x1b")
  require "remedy display is marked escaped"
    (exit.stderr.contains "remedy (escaped display; exact command in error.data.remedy_command)")
  let display := lines.getLast!
  require s!"escaped remedy: {display}" (display.contains "\\n" && display.contains "\\u001b")
  require "no session state" (!(← (project / ".beam").pathExists))

/-- `Cli.run` keeps unexpected faults internal and classifies input-file faults by kind. -/
@[beam_case inprocess "cli.entry.failure-classes"]
def failureClasses : IO Unit := do
  let internal ← capture <| Beam.Cli.run do
    let action : IO Unit := throw <| IO.userError "fixture unexpected fault"
    action
    pure 0
  requireEq "internal fault" (← message "internal" (← requireCliFailure "internal" internal "internalError" 1))
    "fixture unexpected fault"
  for (kind, error, code, status) in [
    ("missing", IO.Error.noFileOrDirectory "fixture-input" 2 "missing", "invalidParams", (2 : UInt32)),
    ("permission", .permissionDenied (some "fixture-input") 13 "denied", "invalidParams", 2),
    ("eio", .hardwareFault 5 "fixture IO fault", "internalError", 1),
    ("resources", .resourceExhausted none 24 "fixture resource exhaustion", "internalError", 1)
  ] do
    let exit ← capture <| Beam.Cli.run do
      throw <| Beam.Cli.CliFailure.inputFile "--text-file" "fixture-input" error
    let text ← message kind (← requireCliFailure kind exit code status)
    require s!"{kind}: names option and input: {text}"
      (text.contains "--text-file" && text.contains "fixture-input")

@[beam_case inprocess "cli.entry.broker-failure"]
def brokerFailure : IO Unit := do
  let exit ← capture <| Beam.Cli.run do
    Beam.Cli.failOnError (.errorResult {
      error := { code := "fileChanged", message := "fixture stale file", data? := some (json% {version: 7}) }
      fileProgress? := some { updates := 9, done := false }
    }) (some "fixture-request")
    pure 0
  let error ← requireCliFailure "broker" exit "fileChanged" 1
  requireJsonEq "broker data survives" (← requireObjVal "broker" "data" error)
    (json% {original_data: {version: 7}})
  let response ← IO.ofExcept <| (Json.parse exit.stdout).mapError IO.userError
  requireJsonString "broker" "client_request_id" "fixture-request" response
  requireJsonEq "broker progress" (← requireObjVal "broker" "document_progress" error)
    (json% {updates: 9, done: false})

@[beam_case inprocess "cli.entry.semantic-failure"]
def semanticFailure : IO Unit := do
  let exit ← capture <| Beam.Cli.run do
    let response := Beam.Broker.Response.success (json% {success: false})
    Beam.Cli.failOnError response
    Beam.Cli.printResponse response
    pure 0
  require s!"a semantic failure completes\n{exit.stderr}" (exit.code == 0)
  requireEq "semantic failure response" exit.stdout "{\"ok\":true,\"result\":{\"success\":false}}\n"

end BeamTest.Cli.EntryTest
