/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import BeamTest.Case
import Beam.Mcp.Options
import BeamTest.Assert

open Beam.Mcp
open BeamTest.Assert.Pure

namespace BeamTest.Mcp.OptionsTest

private def expectLimit (label : String) (args : List String) (expected : Nat) :
    Except String Unit := do
  let opts ← expectOk label (parseOptions {} args)
  require s!"{label}: maxUnfinishedRequests={expected}" (opts.maxUnfinishedRequests == expected)

private def rejectOptions (label : String) (args : List String) : Except String Unit :=
  require s!"{label}: malformed startup arguments are rejected" (!(parseOptions {} args).isOk)

/-- The bounded ordinary-pool input has a stricter grammar than eviction's natural numbers. -/
def maxUnfinishedRequests : Except String Unit := do
  expectLimit "omitted ordinary limit default" [] 32
  for (label, text, expected) in [
      ("minimum ordinary limit", "1", 1),
      ("interior ordinary limit", "37", 37),
      ("maximum ordinary limit", "1024", 1024),
      ("ordinary limit with leading zeros", "0007", 7)
    ] do
    expectLimit label ["--max-unfinished-requests", text] expected
  for (label, text) in [
      ("zero ordinary limit", "0"),
      ("negative ordinary limit", "-1"),
      ("signed ordinary limit", "+3"),
      ("ordinary limit over maximum", "1025"),
      ("huge ordinary limit", "18446744073709551617"),
      ("fractional ordinary limit", "3.5"),
      ("blank ordinary limit", ""),
      ("whitespace ordinary limit", " 4"),
      ("nondigit ordinary limit", "four")
    ] do
    rejectOptions label ["--max-unfinished-requests", text]
  rejectOptions "ordinary limit flag without operand" ["--max-unfinished-requests"]
  rejectOptions "ordinary limit equals spelling" ["--max-unfinished-requests=4"]
  rejectOptions "ordinary limit followed by another flag"
    ["--max-unfinished-requests", "--version"]
  expectLimit "repeated ordinary limit uses last value"
    ["--max-unfinished-requests", "12", "--max-unfinished-requests", "9"] 9
  expectLimit "mixed repeated flags retain each last value"
    ["--max-workspaces", "2", "--max-unfinished-requests", "12",
      "--max-open-docs", "5", "--max-unfinished-requests", "9"] 9
  match parseOptions {} ["--max-unfinished-requests", "0"] with
  | .error message =>
      require "bounded ordinary limit error names its range"
        (message.contains "--max-unfinished-requests expects an integer from 1 to 1024")
  | .ok _ => throw "zero ordinary limit was accepted"

/-- Runtime components are selected from the installation, never from MCP argv. -/
def runtimeSelectionRejected : Except String Unit := do
  for flag in ["--beam-cli", "--lean-cmd", "--lean-plugin"] do
    require s!"{flag}: runtime selector is rejected"
      (!(parseOptions {} [flag, "/foreign/component"]).isOk)

private def expectEviction (label : String) (args : List String)
    (workspaceIdleTimeoutSec maxWorkspaces maxOpenDocs : Nat) : Except String Unit := do
  let opts ← expectOk label (parseOptions {} args)
  require s!"{label}: workspace idle timeout receipt"
    (opts.eviction.workspaceIdleTimeoutSec == workspaceIdleTimeoutSec)
  require s!"{label}: workspace cap receipt" (opts.eviction.maxWorkspaces == maxWorkspaces)
  require s!"{label}: open document cap receipt" (opts.eviction.maxOpenDocs == maxOpenDocs)

/-- Eviction options accept arbitrary nonnegative natural numbers; zero disables each limit. -/
def evictionFlags : Except String Unit := do
  expectEviction "omitted eviction defaults" [] 300 3 8
  expectEviction "custom eviction values" [
    "--workspace-idle-timeout", "15",
    "--max-workspaces", "2",
    "--max-open-docs", "4"
  ] 15 2 4
  expectEviction "explicit zero disables all eviction controls" [
    "--workspace-idle-timeout", "0",
    "--max-workspaces", "0",
    "--max-open-docs", "0"
  ] 0 0 0
  expectEviction "leading zero natural values" [
    "--workspace-idle-timeout", "0015",
    "--max-workspaces", "02",
    "--max-open-docs", "004"
  ] 15 2 4
  expectEviction "large natural value has no artificial machine-word ceiling" [
    "--max-workspaces", "18446744073709551617"
  ] 300 18446744073709551617 8
  expectEviction "repeated eviction flag uses last value" [
    "--max-workspaces", "4", "--max-workspaces", "6"
  ] 300 6 8
  for (label, args) in [
      ("workspace idle timeout without operand", ["--workspace-idle-timeout"]),
      ("workspace idle timeout followed by a flag", ["--workspace-idle-timeout", "--version"]),
      ("workspace idle timeout negative", ["--workspace-idle-timeout", "-1"]),
      ("workspace idle timeout signed", ["--workspace-idle-timeout", "+1"]),
      ("workspace idle timeout fractional", ["--workspace-idle-timeout", "1.5"]),
      ("workspace idle timeout blank", ["--workspace-idle-timeout", ""]),
      ("workspace idle timeout whitespace", ["--workspace-idle-timeout", " 1"]),
      ("workspace cap without operand", ["--max-workspaces"]),
      ("workspace cap malformed", ["--max-workspaces", "many"]),
      ("workspace cap negative", ["--max-workspaces", "-5"]),
      ("open document cap without operand", ["--max-open-docs"]),
      ("open document cap malformed", ["--max-open-docs", "many"]),
      ("open document cap negative", ["--max-open-docs", "-5"])
    ] do
    rejectOptions label args

def pureCases : Array (Case (Unit → Except String Unit)) := #[
  ⟨"mcp.admission-limit-flag", fun () => maxUnfinishedRequests⟩,
  ⟨"mcp.runtime-selection-flags", fun () => runtimeSelectionRejected⟩,
  ⟨"mcp.eviction-flags", fun () => evictionFlags⟩
]

end BeamTest.Mcp.OptionsTest
