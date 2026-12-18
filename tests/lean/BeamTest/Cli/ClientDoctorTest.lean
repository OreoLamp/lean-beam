/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import Beam.Cli.ClientDoctor
import BeamTest.Fixture
import BeamTest.Assert
import BeamTest.Installation.PruneLockTest
import BeamTest.Case

/-! Client doctor inspection in process, over real files under an isolated client home.
Every inspection must leave the tree unchanged, never run a configured command, and never
disclose configured values. -/

namespace BeamTest.Cli.ClientDoctorTest

open Lean System
open Beam.Cli.ClientDoctor
open BeamTest.Assert BeamTest.Fixture

private def secret : String := "DOCTOR_SECRET_SENTINEL"

private structure Fixture where
  root : FilePath

private def Fixture.home (f : Fixture) : FilePath := f.root / "home"
private def Fixture.workspace (f : Fixture) : FilePath := f.root / "workspace"
private def Fixture.executable (f : Fixture) : FilePath := f.root / "bin with spaces" / "lean-beam-mcp"
/-- Running any configured command, even with `--version`, would leave this file. -/
private def Fixture.marker (f : Fixture) : FilePath := f.root / "unexpected-execution"

private def put (path : FilePath) (text : String) : IO Unit :=
  writeFixtureFile (path.parent.getD ".") (path.fileName.getD "") text

private def putJson (path : FilePath) (value : Json) : IO Unit := put path value.compress

private def putBytes (path : FilePath) (bytes : ByteArray) : IO Unit := do
  if let some parent := path.parent then IO.FS.createDirAll parent
  IO.FS.writeBinFile path bytes

private def setExecutable (path : FilePath) (execute : Bool) : IO Unit :=
  let owner : IO.AccessRight := { read := true, write := true, execution := execute }
  let others : IO.AccessRight := { read := true, execution := execute }
  IO.setAccessRights path { user := owner, group := others, other := others }

private def putLauncher (f : Fixture) (path : FilePath) : IO Unit := do
  put path s!"#!/bin/sh\ntouch '{f.marker}'\nexit 99\n"
  setExecutable path true

private def withFixture (check : Fixture → IO Unit) : IO Unit := withScratchDir fun root => do
  let f : Fixture := { root }
  IO.FS.createDirAll (f.workspace / ".git")
  putLauncher f f.executable
  check f

/-- A TOML or JSON string literal. -/
private def q (path : FilePath) : String := (toJson path.toString).compress

private structure Run where
  config? : Option FilePath := none
  workspace? : Option FilePath := none
  env : Array (String × String) := #[]

private def Fixture.inspectWith (f : Fixture) (client? : Option Client) (expected : UInt32)
    (run : Run) : IO Report := do
  let before ← snapshot f.root
  let context : Context := {
    workspace := run.workspace?.getD f.workspace, userHome := f.home, variables := run.env }
  let report ← Beam.Cli.ClientDoctor.inspect context { client?, config? := run.config? }
  let json := (toJson report).compress
  require s!"inspection exits {expected}: {json}" (report.exitCode == expected)
  require "inspection leaves the inspected tree unchanged" ((← snapshot f.root) == before)
  require "inspection never runs a configured command" !(← f.marker.pathExists)
  for text in [json, renderText report, renderVerbose report] do
    require s!"inspection never discloses configured values: {text}" !(text.contains secret)
  return report

private def Fixture.doctor (f : Fixture) (client : Client) (expected : UInt32 := 0)
    (run : Run := {}) : IO Report :=
  f.inspectWith (some client) expected run

private def Fixture.discover (f : Fixture) (expected : UInt32 := 0) (run : Run := {}) : IO Report :=
  f.inspectWith none expected run

private def findings (report : Report) : Array Finding := report.clients.flatMap (·.findings)

private def codes (report : Report) : Array String := (findings report).map (·.code)

private def hasCode (report : Report) (code : String) (status : Status) : IO Unit :=
  require s!"{code} [{status.name}] in {(toJson report).compress}"
    ((findings report).any fun finding => finding.code == code && finding.status == status)

private def lacksCode (report : Report) (code : String) : IO Unit :=
  require s!"no {code} in {(toJson report).compress}" !((codes report).contains code)

private def finding (report : Report) (code : String) : IO Finding := do
  let some found := (findings report).find? (·.code == code)
    | throw <| IO.userError s!"{code} missing from {(toJson report).compress}"
  pure found

private def single (report : Report) : IO ClientReport := do
  let #[client] := report.clients
    | throw <| IO.userError s!"expected one client: {(toJson report).compress}"
  pure client

private def mcpIs (report : Report) (state : IntegrationState) : IO Unit := do
  require s!"MCP {state.name}: {(toJson report).compress}" ((← single report).mcp == state)

private def skillIs (report : Report) (state : IntegrationState) : IO Unit := do
  require s!"skill {state.name}: {(toJson report).compress}" ((← single report).skill == state)

private def sourcePaths (report : Report) : IO (Array String) :=
  return (← single report).sources.map (·.path)

private def clientNames (report : Report) : Array String := report.clients.map (·.client.name)

private def includes (text needle : String) : IO Unit :=
  require s!"{needle.quote} in {text}" (text.contains needle)

private def omits (text needle : String) : IO Unit :=
  require s!"{needle.quote} not in {text}" !(text.contains needle)

/-- Compact output omits paths that `--verbose` lists. -/
private def pathsOnlyVerbose (report : Report) : IO Unit := do
  for source in (← single report).sources do
    -- Reports quote paths as JSON strings, which doubles a Windows separator.
    let quoted := (toJson source.path).compress
    includes (renderVerbose report) quoted
    omits (renderText report) quoted

private def codexText (command : FilePath) (extra := "") : String :=
  s!"[mcp_servers.'lean-beam']\ncommand = {q command}\nsupports_parallel_tool_calls = true\n{extra}"

private def Fixture.codexConfig (f : Fixture) (command? : Option FilePath := none) (extra := "") :
    IO Unit :=
  put (f.home / ".codex/config.toml") (codexText (command?.getD f.executable) extra)

private def Fixture.vibeEntry (f : Fixture) (name := "lean-beam") : String :=
  s!"[[mcp_servers]]\nname = {(toJson name).compress}\ntransport = 'stdio'\ncommand = [{q f.executable}]\n"

private def Fixture.localServer (f : Fixture) (command? : Option FilePath := none) : Json :=
  json% {"type": "local", "command": [$((command?.getD f.executable).toString)]}

private def mcp (entries : List (String × Json)) : Json :=
  Json.mkObj [("mcp", Json.mkObj entries)]

private def mcpServers (entries : List (String × Json)) : Json :=
  Json.mkObj [("mcpServers", Json.mkObj entries)]

private def server (path : FilePath) : Json := json% {"command": $(path.toString)}

private def missingLauncher : FilePath := "/missing/lean-beam-mcp"

private def skill : FilePath := "skills/lean-beam/SKILL.md"

private def tooLarge : String := "".pushn ' ' (1024 * 1024)

private def invalidUtf8 : ByteArray := ⟨#[0xff]⟩ ++ secret.toUTF8

/-! Empty discovery, setup reminders and selected scopes -/

@[beam_case inprocess "cli.client-doctor.discovery"]
def caseDiscovery : IO Unit := do
  withFixture fun f => do
    let report ← f.discover
    require "empty discovery selects no client" report.clients.isEmpty
    let some action := report.remediation?
      | throw <| IO.userError "empty discovery has no next step"
    includes action "lean-beam doctor clients codex --verbose"
    for text in [renderText report, renderVerbose report] do
      includes text action
      -- Reports quote paths as JSON strings, which doubles a Windows separator.
      includes text (toJson f.workspace.toString).compress
      omits text "codex: not configured"
      omits text "claude: not configured"
    let pi ← f.doctor .pi
    hasCode pi "mcp.notApplicable" .notConfigured
    hasCode pi "skill.notConfigured" .notConfigured
    require "Pi has no MCP setup step" (← finding pi "mcp.notApplicable").remediation?.isNone
  withFixture fun f => do
    put (f.home / ".codex" / skill) "Lean skill\n"
    for (client, setup) in [(Client.codex, "codex mcp add lean-beam"),
        (.claude, "claude mcp add --scope user lean-beam"), (.opencode, "opencode mcp add"),
        (.vibe, "[[mcp_servers]]"), (.agy, "agy mcp add lean-beam")] do
      let report ← f.doctor client
      let reminder ← finding report "mcp.notConfigured"
      require s!"{client.name} MCP absence is a reminder" (reminder.status == .notConfigured)
      let some action := reminder.remediation?
        | throw <| IO.userError s!"{client.name} reminder has no setup step"
      includes action setup
      includes action "docs/SETUP.md#mcp-setup"
      includes (renderText report) action
      includes (renderVerbose report) action
      pathsOnlyVerbose report
    let discovered ← f.discover
    require "discovery lists the configured client" (clientNames discovered == #["codex"])
    require "discovery with a client asks for no selection" discovered.remediation?.isNone
    includes (renderText discovered) "codex mcp add lean-beam"

@[beam_case inprocess "cli.client-doctor.reminders"
    bug "T1-5 N5" "inspection exits 0" in windows]
def caseReminders : IO Unit := do
  withFixture fun f => do
    f.codexConfig
    let report ← f.doctor .codex
    let reminder ← finding report "skill.notConfigured"
    require "missing skill is a reminder" (reminder.status == .notConfigured)
    let some action := reminder.remediation? | throw <| IO.userError "skill reminder has no step"
    includes action "complete skills/lean-beam directory"
    includes action "docs/SETUP.md#install-the-lean-skill-manually"
    for text in [renderText report, renderVerbose report] do
      includes text action
      omits text "codex mcp add"
    pathsOnlyVerbose report
    includes (renderText report) "Setup reminder:"
    includes (renderText report) "0 errors, 0 unverified checks, 0 recommendations, 1 setup reminder."
  withFixture fun f => do
    f.codexConfig
    let selected := f.root / "selected.toml"
    put selected ""
    let report ← f.doctor .codex (run := { config? := selected })
    let some action := (← finding report "mcp.notConfigured").remediation?
      | throw <| IO.userError "explicit file reminder has no step"
    includes action "this file"
    omits action "codex mcp add"
    skillIs report .outOfScope
    require "explicit file is the only source" ((← sourcePaths report) == #[selected.toString])
    let text := renderText report
    includes text action
    omits text selected.toString
    includes text "Use --verbose for inspected paths"
    omits text (f.home / ".codex/config.toml").toString
    omits text "#install-the-lean-skill-manually"
  withFixture fun f => do
    let report ← f.doctor .pi
    mcpIs report .notApplicable
    skillIs report .notConfigured
    let text := renderText report
    includes text "pi: not configured"
    omits text "CLI skill integration"
    includes text "Pi's CLI workflow"
    omits text.toLower "optional for mcp"
    omits text "MCP-only"
    includes text "1 setup reminder."
    let settings := f.root / "settings.json"
    put settings "{}"
    let explicit ← f.doctor .pi (run := { config? := settings })
    skillIs explicit .outOfScope
    includes (renderText explicit) "pi: checked"
    includes (renderText explicit) "skills outside selected scope"
    omits (renderText explicit) "pi: not configured"

@[beam_case inprocess "cli.client-doctor.rendering"
    bug "T1-5 N5" "inspection exits 0" in windows]
def caseRendering : IO Unit := withFixture fun f => do
  f.codexConfig
  put (f.home / ".codex" / skill) "Lean skill\n"
  let report ← f.doctor .codex
  let compact := renderText report
  includes compact "codex: checked — MCP config checked; Lean skill found"
  includes compact "0 errors, 0 unverified checks, 0 recommendations, 0 setup reminders."
  omits compact f.home.toString
  omits compact "[launch.file]"
  includes (renderVerbose report) "[launch.file]"
  includes (renderVerbose report) (f.home / ".codex/config.toml").toString
  f.codexConfig (f.root / "missing/lean-beam-mcp")
  let compact := renderText (← f.doctor .codex 1)
  includes compact "codex: needs attention"
  includes compact "Update the registration"
  includes compact (f.home / ".codex/config.toml").toString

/-! Failed inspection is never absence -/

@[beam_case inprocess "cli.client-doctor.failure-is-not-absence" on posix]
def caseFailureIsNotAbsence : IO Unit := do
  withFixture fun f => do
    let config := f.home / ".codex/config.toml"
    put config "[broken\n"
    let report ← f.doctor .codex 1
    mcpIs report .error
    lacksCode report "mcp.notConfigured"
    includes (renderText report) "MCP config needs attention"
    omits (renderText report) "MCP not configured"
    IO.FS.removeFile config
    symlink (f.root / "missing.toml") config .file
    let report ← f.doctor .codex 2
    mcpIs report .unverified
    hasCode report "file.unreadable" .unknown
    lacksCode report "mcp.notConfigured"
  withFixture fun f => do
    let path := f.home / ".pi/agent" / skill
    put path ""
    let report ← f.doctor .pi 1
    skillIs report .error
    includes (renderText report) "Lean skill needs attention"
    omits (renderText report) "Lean skill not found"
    IO.FS.removeFile path
    symlink (f.root / "missing-skill") path .dir
    skillIs (← f.doctor .pi 2) .unverified
  withFixture fun f => do
    f.codexConfig
    putBytes (f.home / ".claude.json") invalidUtf8
    let report ← f.discover 2
    hasCode report "file.unreadable" .unknown
    require "an unreadable client hides no other client" (clientNames report == #["codex", "claude"])
  withFixture fun f => do
    let config := f.home / ".codex/config.toml"
    let target := f.root / "dotfiles/codex.toml"
    put target s!"[mcp_servers.lean-beam]\ncommand={q f.executable}\n"
    IO.FS.createDirAll (f.home / ".codex")
    symlink target config .file
    hasCode (← f.doctor .codex) "launch.file" .ok
    IO.FS.removeFile target
    hasCode (← f.doctor .codex 2) "file.unreadable" .unknown
  withFixture fun f => do
    let config := f.home / ".codex/config.toml"
    IO.FS.createDirAll config
    hasCode (← f.doctor .codex 1) "file.notRegular" .error
    IO.FS.removeDir config
    BeamTest.Fixture.fifo config
    hasCode (← f.doctor .codex 1) "file.notRegular" .error
    IO.FS.removeFile config
    put config ("#" ++ tooLarge)
    hasCode (← f.doctor .codex 2) "file.tooLarge" .unknown
  withFixture fun f => do
    f.codexConfig (f.root / "missing/lean-beam-mcp")
    let explicit := f.root / "explicit.toml"
    put explicit s!"[mcp_servers.lean-beam]\ncommand={q f.executable}\n"
    let report ← f.doctor .codex (run := { config? := explicit })
    hasCode report "launch.file" .ok
    require "explicit scope" (report.scope == "explicitConfigFile")
    require "explicit file is the only source" ((← sourcePaths report) == #[explicit.toString])
    hasCode (← f.doctor .codex 1 { config? := f.root / "absent" }) "config.missing" .error
  withFixture fun f => do
    for (client, file, text) in [(Client.codex, "config.toml", s!"mcp_servers = {q secret}"),
        (.claude, "config.json", "{\"projects\": []}"), (.pi, "config.json", "[]"),
        (.opencode, "config.json", "{\"mcp\": []}"), (.vibe, "config.toml", s!"mcp_servers = {q secret}")] do
      put (f.root / file) text
      let report ← f.doctor client 2 { config? := f.root / file }
      hasCode report "config.shape" .unknown
      lacksCode report "mcp.notConfigured"
  withFixture fun f => do
    f.codexConfig
    let config := f.home / ".claude.json"
    let healthy := (mcpServers [("lean-beam", server f.executable)]).compress
    for (text, expected, code) in [(healthy, (0 : UInt32), "launch.file"),
        ((Json.mkObj [("mcpServers", json% [$(secret)])]).compress, 2, "config.shape"),
        ("{broken " ++ secret, 1, "config.syntax"), (healthy, 0, "launch.file")] do
      put config text
      let report ← f.discover expected
      require "a changed config hides no other client" (clientNames report == #["codex", "claude"])
      require "codex stays checked" (report.clients[0]?.map (·.mcp) == some .checked)
      require s!"claude reports {code}"
        ((report.clients[1]?.map (·.findings.any (·.code == code))) == some true)

/-! OpenCode layer precedence and merging -/

@[beam_case inprocess "cli.client-doctor.opencode-precedence"
    bug "T1-5 N5" "inspection exits 0" in windows]
def caseOpenCodePrecedence : IO Unit := do
  withFixture fun f => do
    putJson (f.workspace / "opencode.json") (mcp [("lean-beam", json% {"enabled": false})])
    let report ← f.doctor .opencode 1
    hasCode report "mcp.disabled" .error
    lacksCode report "config.partial"
  withFixture fun f => do
    let report ← f.doctor .opencode 2 { env := #[("OPENCODE_CONFIG_CONTENT", "{}")] }
    mcpIs report .unverified
    lacksCode report "mcp.notConfigured"
  withFixture fun f => do
    let selected := f.root / "selected.json"
    let env := #[("OPENCODE_CONFIG_CONTENT", s!"\{\"secret\":{q secret}}")]
    for (launcher, expected, code, status) in [(f.executable, (0 : UInt32), "launch.file", Status.ok),
        (f.root / "missing/lean-beam-mcp", 1, "launch.missing", .error)] do
      putJson selected (mcp [("lean-beam", f.localServer launcher)])
      let report ← f.doctor .opencode expected { config? := selected, env }
      hasCode report code status
      lacksCode report "config.inlineOverride"
      require "explicit file is the only source" ((← sourcePaths report) == #[selected.toString])
      skillIs report .outOfScope
  withFixture fun f => do
    putJson (f.home / ".config/opencode/opencode.json") (mcp [("lean-beam", f.localServer)])
    let override := f.home / ".opencode/opencode.json"
    putJson override (mcp [("lean-beam", json% {"enabled": false})])
    let report ← f.doctor .opencode 1
    hasCode report "mcp.disabled" .error
    require "home .opencode is a source" ((← sourcePaths report).contains override.toString)
    mcpIs report .error
  withFixture fun f => do
    let global := f.home / ".config/opencode"
    putJson (global / "config.json") (mcp [("lean-beam", f.localServer)])
    hasCode (← f.doctor .opencode) "launch.file" .ok
    putJson (global / "opencode.json") (mcp [("lean-beam", json% {"enabled": false})])
    hasCode (← f.doctor .opencode 1) "mcp.disabled" .error
  withFixture fun f => do
    putJson (f.home / ".config/opencode/opencode.json") (mcp [("lean-beam", f.localServer)])
    putJson (f.workspace / "opencode.json") (mcp [("lean-beam", json% {"enabled": false})])
    hasCode (← f.doctor .opencode 1) "mcp.disabled" .error
    let env := #[("OPENCODE_CONFIG_CONTENT", s!"\{\"apiKey\":{q secret}}")]
    hasCode (← f.doctor .opencode 2 { env }) "config.inlineOverride" .unknown
  withFixture fun f => do
    let xdg := f.root / "xdg"
    putJson (xdg / "opencode/opencode.json") (mcp [("lean-beam", f.localServer)])
    let env := #[("XDG_CONFIG_HOME", xdg.toString)]
    hasCode (← f.doctor .opencode 0 { env }) "launch.file" .ok
    let custom := f.root / "custom-opencode.json"
    putJson custom (mcp [("lean-beam", json% {"enabled": false})])
    let env := env.push ("OPENCODE_CONFIG", custom.toString)
    hasCode (← f.doctor .opencode 1 { env }) "mcp.disabled" .error
  withFixture fun f => do
    putJson (f.workspace / "opencode.json") (mcp [("lean-beam", f.localServer)])
    let nested := f.workspace / "nested"
    putJson (nested / "opencode.json") (mcp [("lean-beam", json% {"enabled": true})])
    let report ← f.doctor .opencode 2 { workspace? := nested }
    hasCode report "config.layers" .unknown
    lacksCode report "launch.file"

@[beam_case inprocess "cli.client-doctor.opencode-merge"
    bug "T1-5 N5" "inspection exits 0" in windows]
def caseOpenCodeMerge : IO Unit := do
  withFixture fun f => do
    let user := f.home / ".config/opencode/opencode.json"
    let project := f.workspace / "opencode.json"
    putJson user (mcp [("beam-alias", f.localServer)])
    putJson project (mcp [("beam-alias", json% {"enabled": true})])
    require "the merged launch keeps its command source"
      ((← finding (← f.doctor .opencode) "launch.file").source? == some user.toString)
    putJson user (mcp [("lean-beam", f.localServer missingLauncher)])
    putJson project (mcp [("lean-beam", json% {"command": [$(f.executable.toString)]})])
    hasCode (← f.doctor .opencode 1) "mcp.invalidEntry" .error
    putJson project (mcp [("lean-beam", json% {"type": "local", "command": [$(f.executable.toString), "arg"]})])
    hasCode (← f.doctor .opencode 2) "launch.arguments" .unknown
  withFixture fun f => do
    putJson (f.workspace / "opencode.json") (mcp [("lean-beam", json% {"enabled": true})])
    hasCode (← f.doctor .opencode 2) "config.partial" .unknown
  withFixture fun f => do
    putJson (f.home / ".config/opencode/opencode.json") (mcp [("beam-alias", f.localServer)])
    for (override, expected, code) in [(Json.null, (2 : UInt32), "config.entryShape"),
        (.bool false, 2, "config.entryShape"), (.arr #[], 2, "config.entryShape"),
        (.str secret, 2, "config.entryShape"), (json% {"command": null}, 1, "mcp.invalidEntry"),
        (json% {"command": [$(secret), 7]}, 1, "mcp.invalidEntry"),
        (json% {"command": ["other-mcp"]}, 1, "mcp.invalidEntry")] do
      putJson (f.workspace / "opencode.json") (mcp [("beam-alias", override)])
      let report ← f.doctor .opencode expected
      require s!"{code} in {(toJson report).compress}" ((codes report).contains code)
      lacksCode report "mcp.notConfigured"
      lacksCode report "launch.file"
  withFixture fun f => do
    putJson (f.workspace / "opencode.json") (mcp [("lean-beam", f.localServer), ("beam-alias", f.localServer)])
    require "distinct server names are checked independently"
      (((codes (← f.doctor .opencode)).filter (· == "launch.file")).size == 2)
  withFixture fun f => do
    let user := f.home / ".config/opencode/opencode.json"
    let project := f.workspace / "opencode.json"
    putJson user (mcp [("proofs", f.localServer)])
    for entry in [json% {"command": [$(f.executable.toString)]},
        json% {"type": "local", "command": [$(f.executable.toString)], "cwd": 7},
        json% {"type": "local", "command": [$(f.executable.toString)], "environment": {"DOCTOR_SECRET_SENTINEL": 7}}] do
      putJson project (mcp [("proofs", entry)])
      let report ← f.doctor .opencode 1
      hasCode report "mcp.invalidEntry" .error
      mcpIs report .error
      lacksCode report "launch.file"
    -- A valid empty array is a complete source, but cannot inherit a usable command.
    putJson project (mcp [("proofs", json% {"type": "local", "command": [], "enabled": true})])
    let report ← f.doctor .opencode 1
    hasCode report "mcp.invalidEntry" .error
    lacksCode report "launch.file"
    -- The client accepts this through its enabled-override branch and discards command.
    putJson project (mcp [("proofs", json% {"enabled": true, "command": ["/missing/lean-beam-mcp"]})])
    require "an enabled override keeps the base command"
      ((← finding (← f.doctor .opencode) "launch.file").source? == some user.toString)
  withFixture fun f => do
    let user := f.home / ".config/opencode/opencode.json"
    let base := f.localServer
    -- Native conversion is whole-entry validation, not a disabled/enabled field rewrite.
    for fields in [json% {"disabled": true}, json% {"disabled": false},
        json% {"disabled": true, "enabled": true}, json% {"disabled": false, "timeout": 5000},
        json% {"disabled": false, "cwd": 7}, json% {"codemode": false},
        json% {"timeout": {"catalog": 5000, "execution": 5000}}] do
      putJson user (mcp [("lean-beam", base.mergeObj fields)])
      let report ← f.doctor .opencode 2
      hasCode report "config.sourceUnsupported" .unknown
      mcpIs report .unverified
      lacksCode report "launch.file"
    -- An unsupported project layer must never manufacture enabled=true over this base.
    putJson user (mcp [("lean-beam", base.mergeObj (json% {"enabled": false}))])
    putJson (f.workspace / "opencode.json")
      (mcp [("lean-beam", base.mergeObj (json% {"disabled": false, "timeout": 5000}))])
    let report ← f.doctor .opencode 2
    mcpIs report .unverified
    lacksCode report "launch.file"
  withFixture fun f => do
    let config := f.home / ".config/opencode/opencode.json"
    let entry (timeout : String) :=
      s!"\{\"mcp\": \{\"lean-beam\": \{\"type\": \"local\", \"command\": [{q f.executable}], \"timeout\": {timeout}}}}"
    for timeout in ["5000", "5000.0", "50000e-1", "5e3", "5.000e3"] do
      put config (entry timeout)
      mcpIs (← f.doctor .opencode) .checked
    for timeout in ["0", "-0.0", "-5000", "5000.1", "5e-3", "1e309", "\"5000\""] do
      put config (entry timeout)
      hasCode (← f.doctor .opencode 1) "mcp.invalidEntry" .error
  withFixture fun f => do
    let config := f.home / ".config/opencode/opencode.jsonc"
    put config "{\"description\":\"https://example.org/*not a comment*/\", \"mcp\":{},}"
    discard <| f.doctor .opencode
    put config ("{" ++ "".pushn ' ' (512 * 1024) ++ "\"mcp\": {}}")
    discard <| f.doctor .opencode
    for text in ["{\"mcp\": [,]}", "{\"mcp\":,}", "{\"mcp\": {}} /* unterminated"] do
      put config text
      hasCode (← f.doctor .opencode 1) "config.syntax" .error

/-! Tool and skill policies that cannot be verified stay unverified -/

@[beam_case inprocess "cli.client-doctor.unverified-policies"
    bug "T1-5 N5" "inspection exits 0" in windows]
def caseUnverifiedPolicies : IO Unit := do
  withFixture fun f => do
    let global := f.home / ".config/opencode/opencode.json"
    let project := f.workspace / "opencode.json"
    putJson project (mcp [("proofs", f.localServer)])
    for policy in [json% {"permission": "deny"}, json% {"permission": {"*": "deny"}},
        json% {"permission": {"proofs_*": "deny"}}, json% {"tools": {"proofs_*": false}},
        json% {"disabled_tools": ["proofs_run"]}] do
      putJson global policy
      let report ← f.doctor .opencode 2
      hasCode report "policy.notEvaluated" .unknown
      mcpIs report .unverified
    putJson global (json% {"permission": {"bash": "deny"}})
    mcpIs (← f.doctor .opencode) .checked
    putJson global (json% {"permission": {"bash": {"*": "deny"}}})
    mcpIs (← f.doctor .opencode) .checked
    for (alias, toolPrefix) in [("proofs.v1", "proofs_v1"), ("proofs.β", "proofs__"), ("proofs😀", "proofs__")] do
      putJson project (mcp [(alias, f.localServer)])
      putJson global (Json.mkObj [("permission", Json.mkObj [(toolPrefix ++ "_beam_run_at", .str "deny")])])
      let report ← f.doctor .opencode 2
      hasCode report "policy.notEvaluated" .unknown
      mcpIs report .unverified
  withFixture fun f => do
    let path := f.home / ".agents" / skill
    put path "Lean skill\n"
    f.codexConfig (extra := s!"\n[[skills.config]]\npath={q path}\nenabled=false\n")
    let report ← f.doctor .codex 2
    hasCode report "policy.notEvaluated" .unknown
    hasCode report "skill.readable" .ok
    skillIs report .unverified
    mcpIs report .checked
    put (f.home / ".config/opencode" / skill) "Lean skill\n"
    let config := f.home / ".config/opencode/opencode.json"
    putJson config ((mcp [("lean-beam", f.localServer)]).mergeObj
      (json% {"permission": {"skill": {"lean-beam": "deny"}}}))
    let report ← f.doctor .opencode 2
    hasCode report "policy.notEvaluated" .unknown
    hasCode report "skill.readable" .ok
    skillIs report .unverified
    mcpIs report .checked
    for permission in [Json.str "deny", json% {"*": "deny"}] do
      putJson config (Json.mkObj [("permission", permission)])
      let report ← f.doctor .opencode 2
      hasCode report "policy.notEvaluated" .unknown
      skillIs report .unverified
      mcpIs report .notConfigured
  withFixture fun f => do
    put (f.home / ".claude" / skill) "Lean skill\n"
    putJson (f.home / ".claude.json") (mcpServers [("proofs", server f.executable)])
    let settings := f.home / ".claude/settings.json"
    for policy in [json% {"permissions": {"deny": ["Skill(lean-beam)"]}},
        json% {"permissions": {"deny": ["Skill"]}}, json% {"permissions": {"deny": ["Skill(*)"]}},
        json% {"permissions": {"deny": ["Skill(other *)"]}},
        json% {"permissions": {"deny": ["Skill(other:alias)"]}},
        json% {"permissions": {"deny": ["Skill(unfinished"]}},
        json% {"skillOverrides": {"lean-beam": "off"}}] do
      putJson settings policy
      let report ← f.doctor .claude 2
      hasCode report "policy.notEvaluated" .unknown
      skillIs report .unverified
      mcpIs report .checked
    putJson settings (json% {"permissions": {"deny": ["Skill", "mcp__proofs__beam_run_at"]}})
    let report ← f.doctor .claude 2
    skillIs report .unverified
    mcpIs report .unverified
    for key in ["allow", "deny", "ask"] do
      putJson settings <| Json.mkObj [
        ("permissions", Json.mkObj [(key, json% ["Read", "Skill(other-skill)"])]),
        ("skillOverrides", json% {"other-skill": "off"})]
      let report ← f.doctor .claude
      skillIs report .checked
      mcpIs report .checked
      lacksCode report "policy.notEvaluated"
  withFixture fun f => do
    for (name, normalized) in [("proofs.v1", "proofs_v1"), ("__proofs.v1--", "proofs_v1"),
        ("proofs😀", "proofs"), ("".pushn 'p' 257, "".pushn 'p' 256)] do
      put (f.home / ".vibe/config.toml") <|
        s!"disabled_tools=[{(toJson (normalized ++ "_lean_run_at")).compress}]\n" ++ f.vibeEntry name
      let report ← f.doctor .vibe 2
      hasCode report "policy.notEvaluated" .unknown
      mcpIs report .unverified
  withFixture fun f => do
    let config := f.home / ".vibe/config.toml"
    put config ("enabled_tools=[\"read_file\", \"skill\"]\n" ++ f.vibeEntry)
    let report ← f.doctor .vibe 2
    hasCode report "policy.notEvaluated" .unknown
    mcpIs report .unverified
    put config ("enabled_tools=[]\n" ++ f.vibeEntry)
    mcpIs (← f.doctor .vibe) .checked
  withFixture fun f => do
    let config := f.home / ".vibe/config.toml"
    put config ("enable_mcp=false\n" ++ f.vibeEntry)
    let report ← f.doctor .vibe 1
    hasCode report "mcp.disabled" .error
    mcpIs report .error
    put config ("enable_mcp=true\n" ++ f.vibeEntry)
    mcpIs (← f.doctor .vibe) .checked
    put config ("enable_mcp=false\n" ++ f.vibeEntry)
    put (f.workspace / ".vibe/config.toml") "enable_mcp=true\n"
    let report ← f.doctor .vibe 2
    hasCode report "policy.notEvaluated" .unknown
    mcpIs report .unverified

/-- An unreadable layer leaves effective settings, including a disable, unverified. -/
@[beam_case inprocess "cli.client-doctor.incomplete-sources"]
def caseIncompleteSources : IO Unit := do
  withFixture fun f => do
    let project := f.workspace / ".vibe/config.toml"
    put (f.home / ".vibe/config.toml") ("enable_mcp=false\n" ++ f.vibeEntry)
    put project ("enable_mcp=true\n#" ++ tooLarge)
    let report ← f.doctor .vibe 2
    hasCode report "file.tooLarge" .unknown
    hasCode report "policy.notEvaluated" .unknown
    mcpIs report .unverified
    lacksCode report "mcp.disabled"
    lacksCode report "launch.file"
    IO.FS.removeFile project
    hasCode (← f.doctor .vibe 1) "mcp.disabled" .error
  withFixture fun f => do
    for (client, user, text, override, overridePrefix) in [
        (Client.codex, f.home / ".codex/config.toml",
          s!"[mcp_servers.lean-beam]\ncommand={q f.executable}\nenabled=false\n",
          f.workspace / ".codex/config.toml", "#"),
        (.opencode, f.home / ".config/opencode/opencode.json",
          (mcp [("lean-beam", f.localServer.mergeObj (json% {"enabled": false}))]).compress,
          f.workspace / "opencode.json", "{}"),
        (.claude, f.home / ".claude.json",
          ((mcpServers [("lean-beam", server f.executable)]).mergeObj
            (json% {"disabledMcpServers": ["lean-beam"]})).compress,
          f.workspace / ".claude/settings.json", "{}")] do
      put user text
      put override (overridePrefix ++ tooLarge)
      let report ← f.doctor client 2
      hasCode report "file.tooLarge" .unknown
      mcpIs report .unverified
      lacksCode report "mcp.disabled"
      lacksCode report "launch.file"
      IO.FS.removeFile override
      hasCode (← f.doctor client 1) "mcp.disabled" .error

/-! Vibe registrations and project discovery -/

@[beam_case inprocess "cli.client-doctor.vibe"
    bug "T1-5 N5" "inspection exits 0" in windows]
def caseVibe : IO Unit := do
  withFixture fun f => do
    let config := f.home / ".vibe/config.toml"
    let write (commandValue : Json) (args : Array String) :=
      put config <| "[[mcp_servers]]\nname='proofs'\ntransport='stdio'\n" ++
        s!"command={commandValue.compress}\nargs={(toJson args).compress}\n"
    write (toJson #[f.executable.toString]) #[]
    mcpIs (← f.doctor .vibe) .checked
    for (commandValue, args) in [(#[f.executable.toString, secret], (#[] : Array String)),
        (#[f.executable.toString], #[secret])] do
      write (toJson commandValue) args
      let report ← f.doctor .vibe 2
      hasCode report "launch.arguments" .unknown
      hasCode report "launch.file" .ok
    for commandValue in [f.executable.toString, "\"" ++ f.executable.toString ++ "\"",
        f.executable.toString ++ " --extra"] do
      write (toJson commandValue) #[]
      let report ← f.doctor .vibe 2
      hasCode report "launch.commandSyntax" .unknown
      lacksCode report "launch.file"
    let plain := f.root / "lean-beam-mcp"
    put plain "must not execute\n"
    setExecutable plain true
    write (toJson plain.toString) #[]
    hasCode (← f.doctor .vibe) "launch.file" .ok
  withFixture fun f => do
    put (f.home / ".vibe/config.toml") f.vibeEntry
    let parent := f.workspace / ".vibe/config.toml"
    put parent (f.vibeEntry ++ "disabled=true\n")
    let child := f.workspace / "src"
    IO.FS.createDirAll (child / ".git")
    let report ← f.doctor .vibe 2 { workspace? := child }
    hasCode report "config.layers" .unknown
    mcpIs report .unverified
    require "the nearest parent config crosses the Git boundary"
      ((← sourcePaths report).contains parent.toString)
    let nearest := child / ".vibe/config.toml"
    put nearest "mcp_servers=[]\n"
    let paths ← sourcePaths (← f.doctor .vibe 2 { workspace? := child })
    require "only the nearest project config is a source"
      (paths.contains nearest.toString && !paths.contains parent.toString)
  withFixture fun f => do
    put (f.home / ".vibe/config.toml") f.vibeEntry
    let outside := f.root / ".vibe/config.toml"
    put outside "[[mcp_servers]]\nname='lean-beam'\ndisabled=true\n"
    let project := f.home / "project/src"
    IO.FS.createDirAll project
    let report ← f.doctor .vibe 0 { workspace? := project }
    mcpIs report .checked
    require "discovery stops before the user's home" !((← sourcePaths report).contains outside.toString)
  withFixture fun f => do
    let actual := f.home / "custom-vibe"
    put (actual / "config.toml") f.vibeEntry
    let old := f.home / ".vibe/config.toml"
    put old "not valid TOML!\n"
    let alias := f.root / "vibe-link"
    symlink actual alias .dir
    let unused := f.home / "unused"
    IO.FS.createDirAll unused
    let project := f.home / "project/src"
    IO.FS.createDirAll project
    for home in [alias, unused / ".." / "custom-vibe"] do
      let report ← f.doctor .vibe 0 { workspace? := project, env := #[("VIBE_HOME", home.toString)] }
      mcpIs report .checked
      require "the canonical home bounds discovery" !((← sourcePaths report).contains old.toString)
  withFixture fun f => do
    let config := f.home / ".vibe/config.toml"
    put config (f.vibeEntry ++ f.vibeEntry)
    hasCode (← f.doctor .vibe 1) "mcp.duplicate" .error
    put config s!"[[mcp_servers]]\ntransport = 'stdio'\ncommand = [{q f.executable}]\n"
    hasCode (← f.doctor .vibe 1) "mcp.invalidEntry" .error
    put config (f.vibeEntry ++ "disabled = true\n")
    let report ← f.doctor .vibe 1
    hasCode report "mcp.disabled" .error
    lacksCode report "launch.file"
    put config (f.vibeEntry ++ "disabled = false\n")
    hasCode (← f.doctor .vibe) "launch.file" .ok
    put config (f.vibeEntry ++ "disabled = 'not a boolean'\n")
    hasCode (← f.doctor .vibe 1) "mcp.invalidEntry" .error
    put config (f.vibeEntry ++ "\n" ++ f.vibeEntry "another-beam")
    let report ← f.doctor .vibe 2
    hasCode report "config.layers" .unknown
    lacksCode report "mcp.duplicate"
    let keys := ((findings report).filter (·.code == "mcp.definition")).filterMap (·.key?)
    require s!"distinct aliases are separate definitions: {keys}"
      (keys.qsort (· < ·) == #["mcp_servers[another-beam]", "mcp_servers[lean-beam]"])
    put config ("mcp_servers = [{name='lean-beam', transport='stdio', command=[" ++ q f.executable ++ "]}]\n")
    hasCode (← f.doctor .vibe) "launch.file" .ok
    put config f.vibeEntry
    -- A trust-dependent empty project collection may replace the only registration.
    put (f.workspace / ".vibe/config.toml") "mcp_servers = []\n"
    let report ← f.doctor .vibe 2
    hasCode report "config.layers" .unknown
    lacksCode report "launch.file"

/-! Codex launch checks and layers -/

@[beam_case inprocess "cli.client-doctor.codex"
    bug "T1-5 N5" "inspection exits 0" in windows]
def caseCodex : IO Unit := do
  withFixture fun f => do
    put (f.home / ".codex/config.toml") ("profile = \"alternate\"\n" ++ codexText f.executable)
    let report ← f.doctor .codex 2
    hasCode report "launch.file" .ok
    mcpIs report .unverified
    put (f.home / ".agents" / skill) "Lean skill\n"
    let broken := f.home / ".codex" / skill
    IO.FS.createDirAll (broken.parent.getD f.home)
    symlink (f.root / "missing-skill") broken .dir
    let report ← f.doctor .codex 2
    hasCode report "skill.readable" .ok
    skillIs report .unverified
  withFixture fun f => do
    put (f.home / ".codex/config.toml")
      s!"[mcp_servers.proofs]\ncommand={q f.executable}\nsupports_parallel_tool_calls=true\n"
    let project := f.workspace / ".codex/config.toml"
    put project "[mcp_servers.proofs]\nenabled=false\n"
    let report ← f.doctor .codex 2
    hasCode report "config.layers" .unknown
    mcpIs report .unverified
    lacksCode report "launch.file"
    put project "[mcp_servers.other]\nenabled=false\n"
    mcpIs (← f.doctor .codex) .checked
  withFixture fun f => do
    f.codexConfig (f.root / "missing/lean-beam-mcp")
    hasCode (← f.doctor .codex 1) "launch.missing" .error
    f.codexConfig
    setExecutable f.executable false
    hasCode (← f.doctor .codex 1) "launch.notExecutable" .error
  withFixture fun f => do
    f.codexConfig (extra := "enabled = false\n")
    hasCode (← f.doctor .codex 1) "mcp.disabled" .error
    f.codexConfig (extra := "args = [42]\n")
    hasCode (← f.doctor .codex 1) "mcp.invalidEntry" .error
    for launcher in ["lean-beam-mcp", "./lean-beam-mcp", "${BEAM_PATH}"] do
      f.codexConfig (FilePath.mk launcher)
      require s!"{launcher} is unverified"
        ((findings (← f.doctor .codex 2)).any (·.status == .unknown))
    put (f.home / ".codex/config.toml") s!"[mcp_servers.lean-beam]\ncommand = {q f.executable}\n"
    hasCode (← f.doctor .codex) "codex.parallelCalls" .warning
    f.codexConfig (extra := "args = [\"" ++ secret ++ "\"]\nenv = {TOKEN=\"ANOTHER_SECRET_SENTINEL\"}\n")
    let report ← f.doctor .codex 2
    hasCode report "launch.arguments" .unknown
    hasCode report "launch.overrides" .unknown
    omits (toJson report).compress "ANOTHER_SECRET_SENTINEL"
    f.codexConfig (extra := s!"command = {q secret}\n")
    hasCode (← f.doctor .codex 1) "config.syntax" .error
    put (f.home / ".codex/config.toml") s!"secret={q secret}\n[bad\n"
    hasCode (← f.doctor .codex 1) "config.syntax" .error
    f.codexConfig (f.root / secret / "lean-beam-mcp")
    hasCode (← f.doctor .codex 1) "launch.missing" .error
  withFixture fun f => do
    f.codexConfig (f.root / "missing/lean-beam-mcp")
    put (f.workspace / ".codex/config.toml") "[mcp_servers.lean-beam]\nenabled = true\n"
    let report ← f.doctor .codex 2
    hasCode report "config.layers" .unknown
    lacksCode report "launch.file"
    lacksCode report "launch.missing"

/-! Claude scopes and policies -/

private def Fixture.claude (f : Fixture) (user : List (String × Json))
    (projectEntry? : Option Json := none) : IO Unit :=
  putJson (f.home / ".claude.json") <| Json.mkObj <|
    (if user.isEmpty then [] else [("mcpServers", Json.mkObj user)]) ++
    (projectEntry?.map fun entry => [("projects", Json.mkObj [(f.workspace.toString, entry)])]).getD []

@[beam_case inprocess "cli.client-doctor.claude-scopes"
    bug "T1-5 N5" "inspection exits 0" in windows]
def caseClaudeScopes : IO Unit := do
  withFixture fun f => do
    f.claude [("lean-beam", server missingLauncher)]
      (mcpServers [("lean-beam", server f.executable)])
    hasCode (← f.doctor .claude) "launch.file" .ok
    f.claude [("lean-beam", server f.executable)] (json% {"disabledMcpServers": ["lean-beam"]})
    hasCode (← f.doctor .claude 1) "mcp.disabled" .error
    f.claude [("lean-beam", server missingLauncher)]
      (mcpServers [("beam-local", server f.executable)])
    let report ← f.doctor .claude 1
    hasCode report "launch.missing" .error
    hasCode report "launch.file" .ok
    f.claude [("beam-alias", server f.executable)] (json% {"disabledMcpServers": ["beam-alias"]})
    let report ← f.doctor .claude 1
    hasCode report "mcp.disabled" .error
    lacksCode report "launch.file"
    f.claude [("beam-alias", server f.executable)] (mcpServers [("beam-alias", .null)])
    let report ← f.doctor .claude 2
    hasCode report "config.entryShape" .unknown
    lacksCode report "launch.file"
  withFixture fun f => do
    f.claude [("lean-beam", server f.executable)]
    putJson (f.workspace / ".mcp.json") (mcpServers [("beam-project", server missingLauncher)])
    let report ← f.doctor .claude 2
    hasCode report "config.layers" .unknown
    hasCode report "launch.file" .ok
    lacksCode report "launch.missing"
  withFixture fun f => do
    let broken := (server missingLauncher).mergeObj (json% {"args": [42]})
    f.claude [("lean-beam", broken)]
    putJson (f.workspace / ".mcp.json") (mcpServers [("lean-beam", server f.executable)])
    let report ← f.doctor .claude 2
    hasCode report "mcp.definition" .ok
    lacksCode report "mcp.invalidEntry"
    f.claude [("lean-beam", broken)] (mcpServers [("lean-beam", server f.executable)])
    hasCode (← f.doctor .claude) "launch.file" .ok
  withFixture fun f => do
    putJson (f.home / ".claude/settings.json") (json% {"disabledMcpjsonServers": ["lean-beam"]})
    f.claude [("lean-beam", server f.executable)]
    hasCode (← f.doctor .claude) "launch.file" .ok
    putJson (f.workspace / ".mcp.json") (mcpServers [("lean-beam", server missingLauncher)])
    f.claude [] (mcpServers [("lean-beam", server f.executable)])
    hasCode (← f.doctor .claude) "launch.file" .ok
    f.claude []
    hasCode (← f.doctor .claude 1) "mcp.disabled" .error
  withFixture fun f => do
    for setting in [Json.null, .str secret, json% {}, json% ["lean-beam", 7]] do
      for projectOnly in [false, true] do
        f.claude [("lean-beam", server f.executable)]
          (if projectOnly then json% {} else Json.mkObj [("disabledMcpServers", setting)])
        putJson (f.home / ".claude/settings.json")
          (if projectOnly then Json.mkObj [("disabledMcpjsonServers", setting)] else json% {})
        let report ← f.doctor .claude 2
        hasCode report "config.policyShape" .unknown
        mcpIs report .unverified
  withFixture fun f => do
    for value in [Json.null, .bool false, toJson (7 : Nat), .arr #[], .str secret] do
      f.claude [("lean-beam", value)]
      hasCode (← f.doctor .claude 2) "config.entryShape" .unknown
    for (field, value) in [("command", json% [$(secret)]), ("args", json% [$(secret), 7]),
        ("env", json% {"SECRET": {"token": $(secret)}}), ("enabled", .str secret)] do
      f.claude [("lean-beam", (server f.executable).setObjVal! field value)]
      hasCode (← f.doctor .claude 1) "mcp.invalidEntry" .error
  withFixture fun f => do
    let env := #[("CLAUDE_CONFIG_DIR", (f.root / "native-claude").toString)]
    hasCode (← f.doctor .claude 2 { env }) "config.clientHome" .unknown

/-! Installer conventions, home overrides and Pi sources -/

@[beam_case inprocess "cli.client-doctor.installer-locations"
    bug "T1-5 N5" "inspection exits 0" in windows]
def caseInstallerLocations : IO Unit := do
  withFixture fun f => do
    f.codexConfig
    putJson (f.home / ".claude.json")
      (mcpServers [("lean-beam", (server f.executable).mergeObj (json% {"args": []}))])
    put (f.home / ".vibe/config.toml") (f.vibeEntry ++ "args = []\ntool_timeout_sec = 600\n")
    put (f.home / ".config/opencode/opencode.jsonc") <|
      "// OpenCode accepts comments and trailing commas.\n" ++
      "{\"mcp\": {\"lean-beam\": {\"type\": \"local\", \"command\": [" ++ q f.executable ++
      ",], \"enabled\": true,},},}\n"
    for target in [".codex", ".claude", ".pi/agent", ".config/opencode", ".vibe"] do
      put (f.home / target / skill) "A Lean skill.\n"
    let report ← f.discover
    require "installer shapes discover each client"
      (clientNames report == #["codex", "claude", "pi", "opencode", "vibe"])
    for client in report.clients do
      if client.client != .pi then
        require s!"{client.client.name} launch is checked" (client.findings.any (·.code == "launch.file"))
    require "installer shapes are healthy"
      !((findings report).any fun finding => finding.status == .error || finding.status == .unknown)
  withFixture fun f => do
    let mut env : Array (String × String) := #[]
    for (client, name, directory, file) in [(Client.codex, "CODEX_HOME", "codex", "config.toml"),
        (.claude, "CLAUDE_HOME", "claude", "settings.json"),
        (.pi, "PI_CODING_AGENT_DIR", "pi", "settings.json"),
        (.opencode, "OPENCODE_CONFIG_DIR", "opencode", "opencode.json"),
        (.vibe, "VIBE_HOME", "vibe", "config.toml")] do
      let home := f.root / "custom homes" / directory
      env := env.push (name, home.toString)
      put (home / skill) "Lean skill\n"
      put (home / file) (if file.endsWith "toml" then "" else "{}")
      let report ← f.doctor client 0 { env }
      hasCode report "skill.readable" .ok
      require s!"{name} selects the config" ((← sourcePaths report).contains (home / file).toString)
    let config := f.root / "claude override/.claude.json"
    putJson config (mcpServers [("lean-beam", server f.executable)])
    hasCode (← f.doctor .claude 0 { env := env.push ("BEAM_CLAUDE_MCP_CONFIG", config.toString) })
      "launch.file" .ok
  withFixture fun f => do
    let env := #[("PI_CODING_AGENT_DIR", "relative-agent-home")]
    hasCode (← f.doctor .pi 1 { env }) "location.relative" .error
    put (f.workspace / ".agents" / skill) "Lean skill\n"
    hasCode (← f.doctor .pi) "skill.readable" .ok

@[beam_case inprocess "cli.client-doctor.pi-sources"]
def casePiSources : IO Unit := do
  withFixture fun f => do
    let settings := f.home / ".pi/agent/settings.json"
    putJson settings (json% {"skills": ["!/custom/lean-beam"]})
    hasCode (← f.doctor .pi 2) "skills.customSources" .unknown
    putJson settings (json% {"packages": ["npm:@example/pi-tools@1.2.3"]})
    let manifest := f.home / ".pi/agent/npm/node_modules/@example/pi-tools/package.json"
    putJson manifest (json% {"pi": {"extensions": ["index.ts"]}})
    let report ← f.doctor .pi
    hasCode report "pi.packages" .ok
    lacksCode report "skills.customSources"
    putJson manifest (json% {"pi": {"skills": ["skills"]}})
    hasCode (← f.doctor .pi 2) "skills.customSources" .unknown
    putJson manifest (json% {"pi": {"skills": []}})
    discard <| f.doctor .pi
    IO.FS.removeFile manifest
    hasCode (← f.doctor .pi 2) "skills.customSources" .unknown
    putJson settings (json% {"packages": [{"source": "npm:unavailable", "skills": []}]})
    discard <| f.doctor .pi
    putJson settings (json% {"packages": [{"source": "npm:unavailable", "skills": [], "autoload": false}]})
    hasCode (← f.doctor .pi 2) "skills.customSources" .unknown
  withFixture fun f => do
    let settings := f.home / ".pi/agent/settings.json"
    putJson settings (json% {"packages": ["./my-package"]})
    let manifest := f.home / ".pi/agent/my-package/package.json"
    putJson manifest (json% {"pi": {"themes": ["themes"]}})
    discard <| f.doctor .pi
    let report ← f.doctor .pi 2 { config? := settings }
    require "an explicit settings file reads no package" ((← sourcePaths report) == #[settings.toString])
    putJson manifest (json% {"no_pi_manifest": true})
    hasCode (← f.doctor .pi 2) "skills.customSources" .unknown

/-- A pinned runtime is checked by its own metadata, independently of `current`. -/
@[beam_case inprocess "cli.client-doctor.runtime-metadata"
    bug "T1-5 N5" "inspection exits 0" in windows]
def caseRuntimeMetadata : IO Unit := withFixture fun f => do
  let install := f.root / "install"
  put (install / ".lean-beam-install-root") s!"schema=1\nowner=lean-beam\nroot={install}\n"
  let payloads := #["".pushn '1' 64, "".pushn '2' 64]
  for payload in payloads do
    putLauncher f (install / "versions" / payload / "bin/lean-beam-mcp")
    BeamTest.Installation.PruneTest.writeManifest (install / "versions" / payload / "manifest.json") payload
  let runtime (index : Nat) := install / "versions" / payloads[index]!
  let current := install / "current"
  let select (index : Nat) : IO Unit := do
    if (← Beam.observeEntry current) != .absent then IO.FS.removeFile current
    symlink (runtime index) current .dir
  select 0
  f.codexConfig (current / "bin/lean-beam-mcp")
  hasCode (← f.doctor .codex) "runtime.metadata" .ok
  f.codexConfig (runtime 0 / "bin/lean-beam-mcp")
  select 1
  hasCode (← f.doctor .codex) "runtime.metadata" .ok
  for index in [1, 0] do
    let manifest := runtime index / "manifest.json"
    let valid ← IO.FS.readBinFile manifest
    for bytes in [tooLarge.toUTF8.push 32, invalidUtf8] do
      putBytes manifest bytes
      if index == 1 then
        hasCode (← f.doctor .codex) "runtime.metadata" .ok
      else
        hasCode (← f.doctor .codex 2) "runtime.unreadable" .unknown
    putBytes manifest valid
  IO.FS.removeFile current
  hasCode (← f.doctor .codex) "runtime.metadata" .ok
  put current "invalid current selection"
  hasCode (← f.doctor .codex) "runtime.metadata" .ok
  select 1
  put (runtime 1 / "manifest.json") "{}"
  hasCode (← f.doctor .codex) "runtime.metadata" .ok
  select 0
  putJson (runtime 0 / "manifest.json") (Json.mkObj [("secret", .str secret)])
  hasCode (← f.doctor .codex 1) "runtime.invalid" .error

@[beam_case inprocess "cli.client-doctor.antigravity"
    bug "T1-5 N5" "inspection exits 0" in windows]
def caseAntigravity : IO Unit := withFixture fun f => do
  let config := f.home / ".gemini/config/mcp_config.json"
  let entry (disabled : Bool) := mcpServers [("lean-beam",
    (server f.executable).mergeObj (Json.mkObj [("disabled", .bool disabled)]))]
  putJson config (entry false)
  let globalSkill := f.home / ".gemini/config" / skill
  put globalSkill "Lean skill\n"
  let report ← f.doctor .agy
  mcpIs report .checked
  skillIs report .checked
  hasCode report "launch.file" .ok
  hasCode report "skill.readable" .ok
  IO.FS.removeFile globalSkill
  for rootName in [".agents", ".agent", "_agents", "_agent"] do
    let path := f.workspace / rootName / skill
    put path "Workspace skill\n"
    let report ← f.doctor .agy
    skillIs report .checked
    hasCode report "skill.readable" .ok
    IO.FS.removeFile path
  putJson (f.home / ".gemini/config/plugins/other/mcp_config.json")
    (mcpServers [("other", json% {"command": "/bin/echo"})])
  mcpIs (← f.doctor .agy) .checked
  let plugin := f.home / ".gemini/config/plugins/lean-beam-plugin/mcp_config.json"
  putJson plugin (mcpServers [("lean-beam", server f.executable)])
  hasCode (← f.doctor .agy 2) "agy.pluginLayer" .unknown
  IO.FS.removeFile plugin
  let skillsJson := f.home / ".gemini/config/skills.json"
  putJson skillsJson (json% {"entries": [{"path": "~/extra-skills"}]})
  hasCode (← f.doctor .agy 2) "agy.skillsConfig" .unknown
  IO.FS.removeFile skillsJson
  let pluginsJson := f.workspace / ".agents/plugins.json"
  putJson pluginsJson (json% {"entries": [{"path": "tools/plugins"}]})
  hasCode (← f.doctor .agy 2) "agy.pluginsConfig" .unknown
  IO.FS.removeFile pluginsJson
  putJson config (entry true)
  hasCode (← f.doctor .agy 1) "mcp.disabled" .error
  -- A pre-created empty config is unconfigured, rather than corrupt JSON.
  for text in ["", "  \n\t\n"] do
    put config text
    let report ← f.doctor .agy
    mcpIs report .notConfigured
    require "an empty config still discovers the client" (← single report).discovered
    hasCode report "mcp.notConfigured" .notConfigured
  put config "{not json\n"
  hasCode (← f.doctor .agy 1) "config.syntax" .error
  for urlKey in ["url", "serverUrl"] do
    putJson config (mcpServers [("lean-beam", Json.mkObj [(urlKey, .str "https://example.invalid/mcp")])])
    hasCode (← f.doctor .agy 1) "mcp.invalidEntry" .error
  let customHome := f.root / "custom-agy-home"
  putJson (customHome / ".gemini/config/mcp_config.json") (entry false)
  hasCode (← f.doctor .agy 0 { env := #[("BEAM_AGY_HOME", customHome.toString)] }) "launch.file" .ok
  let explicit := f.root / "explicit-agy.json"
  putJson explicit (entry false)
  let report ← f.doctor .agy 0 { config? := explicit }
  require "explicit scope" (report.scope == "explicitConfigFile")
  hasCode report "launch.file" .ok

/-! Option parsing -/

@[beam_case pure "cli.client-doctor.options"]
def caseOptions : Except String Unit := do
  let path := "--config requires a file path."
  for (args, message) in [(["unknown-client"], s!"Unknown client or option. Choose {Client.proseList}."),
      (["--config", "/tmp/config"], "--config requires an explicit client."),
      (["pi", "codex"], "Select at most one client."), (["codex", "--config"], path),
      (["codex", "--config", "--json"], path), (["codex", "--config", "--verbose"], path),
      (["codex", "--config", ""], path), (["codex", "--json", "--verbose"], "Choose --json or --verbose."),
      (["codex", "--json", "--json"], "--json was specified more than once.")] do
    match parseOptions args with
    | .ok _ => throw s!"{args} parsed"
    | .error actual => Pure.require s!"{args}: {actual}" (actual == message)
  -- An option-like file name is a path once spelled relatively.
  let .ok options := parseOptions ["codex", "--config", "./--json"]
    | throw "a relative option-like config path is refused"
  Pure.require "relative config path" (options.config? == some (FilePath.mk "./--json") && !options.json)

end BeamTest.Cli.ClientDoctorTest
