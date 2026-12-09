/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import BeamTest.Case
import Beam.Mcp.Projection
import BeamTest.Assert

/-! Literal public arguments and their decoded broker requests. Workspace root resolution
requires a filesystem and stays in the runtime protocol suite. -/

open Lean Lean.Json
open BeamTest.Assert.Pure

namespace BeamTest.Mcp.OperationInputTest

private def parse (label source : String) : Except String Json :=
  Json.parse source |>.mapError fun err => s!"{label}: invalid test JSON: {err}"

private def accepted (label : String) (op : Beam.Lean.Operation) (input : Json) : Except String Beam.Broker.Request := do
  let (request, _) ← (Beam.Mcp.leanOperationDecode op "local:/repo" input).mapError fun err =>
    s!"{label}: expected accepted input: {err}"
  require s!"{label}: canonical broker workspace id missing" (request.workspaceId? == some "local:/repo")
  pure request

private def rejected (label : String) (op : Beam.Lean.Operation) (input : Json) : Except String Unit := do
  match Beam.Lean.Operation.decode op input with
  | .error _ => pure ()
  | .ok _ => throw s!"{label}: invalid input was accepted"

private def rejectedField (label : String) (op : Beam.Lean.Operation) (input : Json) (field : String) : Except String Unit := do
  match Beam.Lean.Operation.decode op input with
  | .error message => require s!"{label}: error names {field}, got {message}" (message.contains field)
  | .ok _ => throw s!"{label}: invalid input was accepted"

private def rejectedExactly (label : String) (op : Beam.Lean.Operation) (input : Json) (expected : String) : Except String Unit := do
  match Beam.Lean.Operation.decode op input with
  | .error message => require s!"{label}: expected error {expected}, got {message}" (message == expected)
  | .ok _ => throw s!"{label}: invalid input was accepted"

def operationWrapper : Except String Unit := do
  let cases : Array (String × Beam.Lean.Operation × String × Beam.Broker.Op) := #[
    ("run_at", .runAt, "{\"path\":\"A.lean\",\"line\":2,\"character\":3,\"text\":\"exact h\"}", .runAt),
    ("hover", .hover, "{\"path\":\"A.lean\",\"line\":2,\"character\":3}", .hover),
    ("definition", .definition, "{\"path\":\"A.lean\",\"line\":2,\"character\":3}", .definition),
    ("references", .references, "{\"path\":\"A.lean\",\"line\":2,\"character\":3}", .references),
    ("goals", .goals, "{\"path\":\"A.lean\",\"line\":2,\"character\":3}", .goals),
    ("todo", .todo, "{\"path\":\"A.lean\"}", .todo),
    ("search", .search, "{\"path\":\"A.lean\",\"query\":\"Nat.add\"}", .search),
    ("sync", .sync, "{\"path\":\"A.lean\"}", .syncFile),
    ("save", .save, "{\"path\":\"A.lean\"}", .saveOlean),
    ("close", .close, "{\"path\":\"A.lean\"}", .close)
  ]
  for (label, operation, source, expectedOp) in cases do
    let input ← parse label source
    let request ← accepted s!"dispatch {label}" operation input
    require s!"dispatch {label}: expected {reprStr expectedOp}, got {reprStr request.op}"
      (request.op == expectedOp)
    rejectedExactly s!"closed fields {label}" operation (input.setObjVal! "__undeclared" (.bool true))
      s!"{label} accepts no undeclared input fields: __undeclared"

  let wrapped ← parse "workspace wrapper" "{\"workspace\":{\"root\":\"/repo\"},\"path\":\"A.lean\",\"line\":2,\"character\":3,\"text\":\"exact h\"}"
  let request ← accepted "workspace wrapper preserves operation args and adds canonical id" .runAt wrapped
  match request.payload with
  | .runAt args =>
      require "workspace wrapper preserves path" (args.path == "A.lean")
      require "workspace wrapper preserves text" (args.text == "exact h")
      require "workspace wrapper converts line" (args.line == 1)
      require "workspace wrapper keeps character" (args.character == 3)
  | _ => throw "workspace wrapper: run_at dispatched as a different operation"
  for (tool, key) in #[(Beam.Mcp.ToolName.beamVersion, "beam_version"), (.leanDropWorkspace, "lean_drop_workspace")] do
    match tool.validateInputFields (json% {__undeclared: true}) with
    | .error message =>
        require s!"{key} closed input: expected exact error, got {message}"
          (message == s!"{key} accepts no undeclared input fields: __undeclared")
    | .ok () => throw s!"{key} accepted an undeclared input field"
  for (tool, invalid, field) in #[
      (Beam.Mcp.ToolName.leanDropWorkspace,
        json% {workspace: {root: "/repo"}, workspace_id: "old"}, "workspace_id"),
      (.leanOperation .sync,
        json% {workspace: {root: "/repo"}, path: "A.lean", full_diagnostics: true}, "full_diagnostics"),
      (.leanOperation .sync,
        json% {workspace: {root: "/repo"}, path: "A.lean", include_diagnostics: true}, "include_diagnostics")] do
    match tool.validateInputFields invalid with
    | .error message =>
        require s!"MCP argument validation names obsolete {field}: {message}"
          (message.contains "undeclared input fields" && message.contains field)
    | .ok () => throw s!"MCP argument validation accepted obsolete {field}"

def todoRanges : Except String Unit := do
  let masks : Array (String × Json × Except Unit (Option Beam.Broker.TodoRange)) := #[
    ("0000", json% {path: "A.lean"}, .ok none),
    ("0001", json% {path: "A.lean", end_character: 4}, .error ()),
    ("0010", json% {path: "A.lean", end_line: 4}, .error ()),
    ("0011", json% {path: "A.lean", end_line: 4, end_character: 4}, .error ()),
    ("0100", json% {path: "A.lean", start_character: 2}, .error ()),
    ("0101", json% {path: "A.lean", start_character: 2, end_character: 4}, .error ()),
    ("0110", json% {path: "A.lean", start_character: 2, end_line: 4}, .error ()),
    ("0111", json% {path: "A.lean", start_character: 2, end_line: 4, end_character: 4}, .error ()),
    ("1000", json% {path: "A.lean", start_line: 2}, .error ()),
    ("1001", json% {path: "A.lean", start_line: 2, end_character: 4}, .error ()),
    ("1010", json% {path: "A.lean", start_line: 2, end_line: 4}, .ok (some (.lines 1 3))),
    ("1011", json% {path: "A.lean", start_line: 2, end_line: 4, end_character: 4}, .error ()),
    ("1100", json% {path: "A.lean", start_line: 2, start_character: 2}, .error ()),
    ("1101", json% {path: "A.lean", start_line: 2, start_character: 2, end_character: 4}, .error ()),
    ("1110", json% {path: "A.lean", start_line: 2, start_character: 2, end_line: 4}, .error ()),
    ("1111", json% {path: "A.lean", start_line: 2, start_character: 2, end_line: 4, end_character: 4},
      .ok (some (.chars {start := {line := 1, character := 2}, «end» := {line := 3, character := 4}})))
  ]
  for (mask, input, expected) in masks do
    let label := s!"lean_todo mask {mask}"
    match expected with
    | .error _ => rejected label .todo input
    | .ok range =>
        let (request, _) ← expectOk label (Beam.Lean.Operation.todo.decode input)
        match request.payload with
        | .todo args => require s!"{label}: wrong broker range" (args.range? == range)
        | _ => throw s!"{label}: wrong operation"

  -- The ordered pair is mask 1010. Equality must also succeed, and reversal must fail.
  let (equalRequest, _) ← expectOk "lean_todo equal whole-line range" <|
    Beam.Lean.Operation.todo.decode (json% {path: "A.lean", start_line: 3, end_line: 3})
  match equalRequest.payload with
  | .todo args => require "lean_todo equal whole-line range" (args.range? == some (.lines 2 2))
  | _ => throw "lean_todo equal whole-line range: wrong operation"
  rejectedExactly "lean_todo reversed whole-line range" .todo
    (json% {path: "A.lean", start_line: 4, end_line: 2}) "end_line: must be >= start_line"
  rejectedExactly "lean_todo zero whole-line start" .todo
    (json% {path: "A.lean", start_line: 0, end_line: 1}) "start_line: positive integer (1-based line) expected"
  rejectedExactly "lean_todo zero whole-line end" .todo
    (json% {path: "A.lean", start_line: 1, end_line: 0}) "end_line: positive integer (1-based line) expected"

  let complete := json% {path: "A.lean", start_line: 2, start_character: 0, end_line: 4, end_character: 1}
  for (field, malformed, expected) in #[
      ("start_line", json% "2", "start_line: positive integer (1-based line) expected with the other range fields"),
      ("start_character", json% true, "start_character: non-negative integer expected with the other range fields"),
      ("end_line", json% 3.5, "end_line: positive integer (1-based line) expected with the other range fields"),
      ("end_character", json% "1", "end_character: non-negative integer expected with the other range fields")] do
    for value in #[Json.null, malformed] do
      rejectedExactly s!"lean_todo complete range {field}={value.compress}" .todo
        (complete.setObjVal! field value) expected

  let kindsCases : Array (String × Json × Option (Array Beam.LSP.Todo.TodoKind)) := #[
    ("absent", json% {path: "A.lean", version: 14}, none),
    ("explicit empty", json% {path: "A.lean", version: 14, kinds: []}, some #[]),
    ("singleton", json% {path: "A.lean", version: 14, kinds: ["sorry"]}, some #[.sorry]),
    ("mixed", json% {path: "A.lean", version: 14, kinds: ["sorry", "incomplete_proof"]},
      some #[.sorry, .incompleteProof])
  ]
  for (label, input, expected) in kindsCases do
    let (request, _) ← expectOk s!"lean_todo kinds {label}" (Beam.Lean.Operation.todo.decode input)
    match request.payload with
    | .todo args =>
        require s!"lean_todo kinds {label}: wrong kinds" (args.kinds? == expected)
        require s!"lean_todo kinds {label}: wrong version" (args.version? == some 14)
    | _ => throw s!"lean_todo kinds {label}: wrong operation"
  for (label, invalid) in #[
      ("unknown", json% ["unknown"]), ("non-array", json% "sorry"),
      ("null", Json.null), ("null element", json% [null])] do
    rejectedField s!"lean_todo kinds {label}" .todo
      ((json% {path: "A.lean"}).setObjVal! "kinds" invalid) "kinds"

private def positionBase : Json := json% {path: "A.lean", line: 1, character: 0}
private def runAtBase : Json := positionBase.setObjVal! "text" (json% "#check Nat")

def positions : Except String Unit := do
  let base ← parse "position base" "{\"path\":\"A.lean\",\"line\":1,\"character\":0}"
  for op in #[Beam.Lean.Operation.hover, .definition, .references, .goals] do
    let (request, _) ← (op.decode base).mapError fun err => s!"position conversion {op.key}: {err}"
    match request.payload with
    | .hover args => require "public position line 1 becomes broker line 0" (args.line == 0)
    | .definition args => require "definition line 1 becomes broker line 0" (args.line == 0)
    | .references args => require "references line 1 becomes broker line 0" (args.line == 0)
    | .goals args => require "goals line 1 becomes broker line 0" (args.line == 0)
    | _ => throw s!"position conversion {op.key}: wrong payload"
  let forwardedPosition ← parse "non-first position with version" "{\"path\":\"A.lean\",\"version\":7,\"line\":4,\"character\":9}"
  for op in #[Beam.Lean.Operation.hover, .definition, .references, .goals] do
    let (request, _) ← (Beam.Lean.Operation.decode op forwardedPosition).mapError fun err => s!"position forwarding {op.key}: {err}"
    match request.payload with
    | .hover args => require "hover forwards version, non-first line and character" (args.version? == some 7 && args.line == 3 && args.character == 9)
    | .definition args => require "definition forwards version, non-first line and character" (args.version? == some 7 && args.line == 3 && args.character == 9)
    | .references args => require "references forwards version, non-first line and character" (args.version? == some 7 && args.line == 3 && args.character == 9)
    | .goals args => require "goals forwards version, non-first line and character" (args.version? == some 7 && args.line == 3 && args.character == 9)
    | _ => throw s!"position forwarding {op.key}: wrong payload"
  let lineError := "line: positive integer (1-based line) expected"
  for bad in #[json% 0, json% -1, json% 1.5, json% true, json% "1", Json.null] do
    for operation in #[Beam.Lean.Operation.runAt, .hover, .definition, .references, .goals] do
      let input := if operation == .runAt then runAtBase else positionBase
      rejectedExactly s!"{operation.key} rejects public line {bad.compress}" operation
        (input.setObjVal! "line" bad) lineError
  rejectedExactly "run_at requires path" .runAt
    (json% {line: 1, character: 0, text: "#check Nat"}) "path: required value is missing (string expected)"
  rejectedExactly "run_at rejects a non-string path" .runAt
    (runAtBase.setObjVal! "path" (json% 3)) "path: string expected"
  rejectedExactly "run_at rejects a non-string text" .runAt
    (runAtBase.setObjVal! "text" Json.null) "text: string expected"
  for (label, operation, field, value) in #[
      ("character bool", Beam.Lean.Operation.definition, "character", json% false),
      ("character null", .hover, "character", Json.null),
      ("character negative", .goals, "character", json% -1),
      ("character fraction", .hover, "character", json% 1.5),
      ("character string", .definition, "character", json% "2"),
      ("run_at character string", .runAt, "character", json% "2"),
      ("references character fraction", .references, "character", json% 1.5),
      ("version string", .runAt, "version", json% "7"),
      ("version negative", .runAt, "version", json% -1),
      ("version bool", .goals, "version", json% true),
      ("version fraction", .goals, "version", json% 1.5)] do
    let input := if operation == .runAt then runAtBase else positionBase
    rejectedExactly s!"position rejects {label}" operation (input.setObjVal! field value)
      s!"{field}: non-negative integer expected"
  let goalsBase ← parse "goals position base" "{\"path\":\"A.lean\",\"line\":1,\"character\":0}"
  for (mode, expected) in #[("before", Beam.Broker.GoalMode.before), ("after", .after)] do
    let input ← parse s!"goals mode {mode}"
      ("{\"path\":\"A.lean\",\"line\":1,\"character\":0,\"mode\":\"" ++ mode ++ "\"}")
    let request ← accepted s!"goals mode {mode}" .goals input
    match request.payload with
    | .goals args => require s!"goals mode {mode}" (args.mode? == some expected)
    | _ => throw s!"goals mode {mode}: wrong operation"
  rejectedExactly "goals invalid mode" .goals (positionBase.setObjVal! "mode" (json% "latest"))
    "mode: 'before' or 'after' expected"
  let goalsDefault ← accepted "goals omitted mode defaults before" .goals goalsBase
  match goalsDefault.payload with
  | .goals args => require "goals omitted mode defaults before" (args.mode? == some .before)
  | _ => throw "goals omitted mode: wrong operation"

  let runAt ← parse "run_at text/profile" "{\"path\":\"A.lean\",\"line\":2,\"character\":1,\"text\":\"exact h\",\"profile\":true}"
  let (runReq, _) ← (Beam.Lean.Operation.decode .runAt runAt).mapError fun err => s!"run_at text/profile: {err}"
  match runReq.payload with
  | .runAt args =>
      require "run_at text forwarded" (args.text == "exact h")
      require "run_at does not request a storage handle" args.storeHandle?.isNone
      require "run_at profile forwarded" (args.profile? == some true)
      require "run_at line converted" (args.line == 1)
  | _ => throw "run_at text/profile: wrong operation"
  let noVersion ← parse "run_at missing version" "{\"path\":\"A.lean\",\"line\":1,\"character\":0,\"text\":\"#check Nat\"}"
  let (missingVersionReq, _) ← (Beam.Lean.Operation.decode .runAt noVersion).mapError fun err => s!"run_at absent version: {err}"
  match missingVersionReq.payload with
  | .runAt args =>
      require "run_at omitted version stays absent" args.version?.isNone
      require "run_at omitted profile stays absent" args.profile?.isNone
  | _ => throw "run_at omitted version: wrong operation"
  let runVersion ← parse "run_at non-first version" "{\"path\":\"A.lean\",\"version\":7,\"line\":4,\"character\":9,\"text\":\"exact h\"}"
  let (versionReq, _) ← (Beam.Lean.Operation.decode .runAt runVersion).mapError fun err => s!"run_at forwards version: {err}"
  match versionReq.payload with
  | .runAt args => require "run_at forwards version and non-first position" (args.version? == some 7 && args.line == 3 && args.character == 9)
  | _ => throw "run_at forwards version: wrong operation"
  rejectedField "run_at rejects wrong profile type" .runAt
    (← parse "run_at wrong profile" "{\"path\":\"A.lean\",\"line\":2,\"character\":1,\"text\":\"exact h\",\"profile\":\"yes\"}") "profile"

def searchReferences : Except String Unit := do
  let searchBase ← parse "search base" "{\"path\":\"A.lean\",\"query\":\"Nat\"}"
  let (searchDefault, _) ← (Beam.Lean.Operation.decode .search searchBase).mapError fun err => s!"search default: {err}"
  match searchDefault.payload with
  | .search args => require "search omitted limit remains absent at this layer" args.limit?.isNone
  | _ => throw "search default: wrong operation"
  for (input, expected) in #[
      (json% {path: "A.lean", query: "Nat", limit: 1}, 1),
      (json% {path: "A.lean", query: "Nat", limit: 50}, 50)] do
    let (request, _) ← expectOk s!"search limit {expected}" (Beam.Lean.Operation.search.decode input)
    match request.payload with
    | .search args => require s!"search limit {expected} forwarded" (args.limit? == some expected)
    | _ => throw s!"search limit {expected}: wrong operation"
  for (label, input) in #[
      ("below minimum", json% {path: "A.lean", query: "Nat", limit: 0}),
      ("above maximum", json% {path: "A.lean", query: "Nat", limit: 51})] do
    rejectedExactly s!"search limit {label}" .search input "limit: integer between 1 and 50 expected"
  let searchInvalids : Array (String × String) := #[
    ("fraction", "1.5"), ("string", "\"2\""), ("bool", "true"), ("null", "null"), ("negative", "-2")]
  for (label, value) in searchInvalids do
    let input ← parse s!"search invalid limit {label}" ("{\"path\":\"A.lean\",\"query\":\"Nat\",\"limit\":" ++ value ++ "}")
    rejectedField s!"search invalid limit {label}" .search input "limit"
  let searchCombinations : Array (String × Json × String × Option String) := #[
    ("query only", json% {path: "A.lean", query: "  Nat  "}, "Nat", none),
    ("prefix only", json% {path: "A.lean", module_prefix: "  Init  "}, "", some "Init"),
    ("both", json% {path: "A.lean", query: "Nat", module_prefix: "Init"}, "Nat", some "Init")
  ]
  for (label, input, query, expectedPrefix) in searchCombinations do
    let (request, _) ← expectOk s!"search {label}" (Beam.Lean.Operation.search.decode input)
    match request.payload with
    | .search args =>
        require s!"search {label}: normalized query" (args.query == query)
        require s!"search {label}: normalized prefix" (args.modulePrefix? == expectedPrefix)
    | _ => throw s!"search {label}: wrong operation"
  for (label, input) in #[
      ("neither", json% {path: "A.lean"}),
      ("blank query", json% {path: "A.lean", query: "   "}),
      ("blank prefix", json% {path: "A.lean", module_prefix: "   "})] do
    rejectedExactly s!"search query/prefix {label}" .search input
      "query: non-empty string expected unless module_prefix is provided"
  let searchKind ← parse "search kind" "{\"path\":\"A.lean\",\"query\":\"Nat\",\"kind\":\"theorem\"}"
  let (searchKindReq, _) ← (Beam.Lean.Operation.decode .search searchKind).mapError fun err => s!"search kind theorem: {err}"
  match searchKindReq.payload with
  | .search args => require "search kind theorem" (args.kind? == some .«theorem»)
  | _ => throw "search kind theorem: wrong operation"
  rejectedField "search kind unknown" .search
    (← parse "search kind unknown" "{\"path\":\"A.lean\",\"query\":\"Nat\",\"kind\":\"type\"}") "kind"

  let refs ← parse "references defaults" "{\"path\":\"A.lean\",\"line\":1,\"character\":0}"
  let (refsReq, _) ← (Beam.Lean.Operation.decode .references refs).mapError fun err => s!"references defaults: {err}"
  match refsReq.payload with
  | .references args =>
      require "references default limit is 50" (args.limit? == some 50)
      require "include_declaration omitted remains absent" args.includeDeclaration?.isNone
  | _ => throw "references defaults: wrong operation"
  let refsFalse ← parse "references include_declaration false" "{\"path\":\"A.lean\",\"line\":1,\"character\":0,\"include_declaration\":false}"
  let (refsFalseReq, _) ← (Beam.Lean.Operation.decode .references refsFalse).mapError fun err => s!"references false: {err}"
  match refsFalseReq.payload with
  | .references args => require "include_declaration false remains explicit" (args.includeDeclaration? == some false)
  | _ => throw "references false: wrong operation"
  for (limit, valid) in #[(1, true), (200, true), (0, false), (201, false)] do
    let input ← parse s!"references limit {limit}"
      ("{\"path\":\"A.lean\",\"line\":1,\"character\":0,\"limit\":" ++ toString limit ++ "}")
    match Beam.Lean.Operation.decode .references input with
    | .ok (request, _) =>
        if !valid then throw s!"references limit {limit}: expected rejection"
        match request.payload with
        | .references args => require s!"references limit {limit}" (args.limit? == some limit)
        | _ => throw s!"references limit {limit}: wrong operation"
    | .error err =>
        if valid then throw s!"references limit {limit}: rejected: {err}"
        require s!"references limit {limit}: expected the documented range, got {err}"
          (err == "limit: integer between 1 and 200 expected")
  for (label, value) in #[("fraction", "1.5"), ("string", "\"2\""), ("bool", "true"), ("negative", "-1")] do
    let input ← parse s!"references invalid {label}" ("{\"path\":\"A.lean\",\"line\":1,\"character\":0,\"limit\":" ++ value ++ "}")
    rejectedExactly s!"references invalid limit {label}" .references input
      "limit: integer between 1 and 200 expected"

def syncSaveClose : Except String Unit := do
  let compactCases : Array (String × Option Bool × Bool) := #[("omitted", none, false), ("true", some true, true), ("false", some false, false)]
  for (label, value, compactExpected) in compactCases do
    let input ← parse s!"sync compact {label}" <|
      match value with
      | none => "{\"path\":\"A.lean\"}"
      | some true => "{\"path\":\"A.lean\",\"compact\":true}"
      | some false => "{\"path\":\"A.lean\",\"compact\":false}"
    let (request, presentation) ← (Beam.Lean.Operation.decode .sync input).mapError fun err => s!"sync compact {label}: {err}"
    require s!"sync compact {label}: presentation" (presentation.compactDiagnostics == compactExpected)
    match request.payload with
    | .syncFile _ => pure ()
    | _ => throw s!"sync compact {label}: wrong sync operation"
  for (label, source) in #[("null", "null"), ("string", "\"yes\""), ("number", "1")] do
    let input ← parse s!"sync compact {label}" ("{\"path\":\"A.lean\",\"compact\":" ++ source ++ "}")
    rejectedField s!"sync compact rejects {label}" .sync input "compact"
  let diagnosticCases : Array (String × Option String × Option Beam.Broker.DiagnosticScope × Option Bool) := #[
      ("omitted", none, none, none), ("errors", some "errors", some Beam.Broker.DiagnosticScope.errors, none),
      ("all", some "all", some Beam.Broker.DiagnosticScope.all, some true)]
  for (label, value, scope, result) in diagnosticCases do
    let input ← parse s!"sync diagnostics {label}" <|
      match value with
      | none => "{\"path\":\"A.lean\"}"
      | some "errors" => "{\"path\":\"A.lean\",\"diagnostics\":\"errors\"}"
      | some _ => "{\"path\":\"A.lean\",\"diagnostics\":\"all\"}"
    let (request, _) ← (Beam.Lean.Operation.decode .sync input).mapError fun err => s!"sync diagnostics {label}: {err}"
    match request.payload with
    | .syncFile args =>
        require s!"sync diagnostics {label}: scope" (args.diagnosticScope? == scope)
        require s!"sync diagnostics {label}: result flag" (args.diagnosticsInResult? == result)
    | _ => throw s!"sync diagnostics {label}: wrong operation"
  for (label, value) in #[("unknown", "\"verbose\""), ("alias warning", "\"warning\""), ("wrong type", "1")] do
    let input ← parse s!"sync diagnostic {label}" ("{\"path\":\"A.lean\",\"diagnostics\":" ++ value ++ "}")
    rejectedExactly s!"sync diagnostics rejects {label}" .sync input "diagnostics: 'errors' or 'all' expected"
  for (label, refresh, op) in #[("omitted", none, Beam.Broker.Op.syncFile), ("false", some false, .syncFile), ("true", some true, .refreshFile)] do
    let input ← parse s!"sync refresh {label}" <|
      match refresh with
      | none => "{\"path\":\"A.lean\",\"diagnostics\":\"all\"}"
      | some false => "{\"path\":\"A.lean\",\"diagnostics\":\"all\",\"refresh\":false}"
      | some true => "{\"path\":\"A.lean\",\"diagnostics\":\"all\",\"refresh\":true}"
    let request ← accepted s!"sync refresh {label}" .sync input
    require s!"sync refresh {label}: dispatch" (request.op == op)
    match request.payload with
    | .refreshFile args =>
        require "refresh keeps diagnostics scope and the result flag"
          (args.diagnosticScope? == some .all && args.diagnosticsInResult? == some true)
    | _ => pure ()
  let saveScopes : Array (String × Json × Option Beam.Broker.DiagnosticScope) := #[
    ("omitted", json% {path: "A.lean"}, none),
    ("errors", json% {path: "A.lean", diagnostic_scope: "errors"}, some .errors),
    ("all", json% {path: "A.lean", diagnostic_scope: "all"}, some .all)
  ]
  for (label, input, expected) in saveScopes do
    let (request, _) ← expectOk s!"save diagnostic_scope {label}" (Beam.Lean.Operation.save.decode input)
    match request.payload with
    | .saveOlean args => require s!"save diagnostic_scope {label} forwarded" (args.diagnosticScope? == expected)
    | _ => throw s!"save diagnostic_scope {label}: wrong operation"
  for invalid in #[json% "warnings", Json.null, json% true] do
    rejectedField s!"save scope {invalid.compress} rejected" .save
      ((json% {path: "A.lean"}).setObjVal! "diagnostic_scope" invalid) "diagnostic_scope"
  rejectedExactly "save refuses sync diagnostics" .save
    (json% {path: "A.lean", diagnostic_scope: "all", diagnostics: "all"})
    "save accepts no undeclared input fields: diagnostics"
  rejectedExactly "save refuses refresh" .save
    (json% {path: "A.lean", diagnostic_scope: "all", refresh: true})
    "save accepts no undeclared input fields: refresh"
  let close ← parse "close path" "{\"path\":\"A.lean\"}"
  let closeReq ← accepted "close path" .close close
  match closeReq.payload with
  | .close args => require "close path preserved" (args.path == "A.lean")
  | _ => throw "close path: wrong operation"
  rejectedExactly "close refuses save control" .close (json% {path: "A.lean", diagnostic_scope: "all"})
    "close accepts no undeclared input fields: diagnostic_scope"
  rejectedExactly "close refuses refresh control" .close (json% {path: "A.lean", refresh: true})
    "close accepts no undeclared input fields: refresh"

def workspaceDescriptor : Except String Unit := do
  let descriptor ← expectOk "workspace descriptor valid" <|
    Beam.Workspace.decodeDescriptorField (json% {workspace: {root: "/repo"}})
  require "workspace descriptor root" (descriptor.root == "/repo")
  require s!"workspace cache key: expected local:/repo, got {descriptor.cacheKey}"
    (descriptor.cacheKey == "local:/repo")
  require "workspace descriptor encodes only its root"
    (toJson descriptor == json% {root: "/repo"})
  for (label, input, expected) in #[
      ("absent", json% {path: "A.lean"}, "workspace is required"),
      ("null", json% {workspace: null},
        "invalid 'workspace': workspace descriptor must be an object, got null"),
      ("non-object", json% {workspace: "/repo"},
        "invalid 'workspace': workspace descriptor must be an object, got \"/repo\""),
      ("missing root", json% {workspace: {}},
        "invalid 'workspace': root: required value is missing (string expected)"),
      ("wrong root", json% {workspace: {root: 3}}, "invalid 'workspace': root: string expected"),
      ("extra field", json% {workspace: {root: "/repo", name: "repo"}},
        "invalid 'workspace': workspace descriptor accepts only the 'root' field"),
      ("old alias", json% {workspace: {path: "/repo"}},
        "invalid 'workspace': workspace descriptor accepts only the 'root' field")] do
    match Beam.Workspace.decodeDescriptorField input with
    | .error message =>
        require s!"workspace descriptor {label}: expected {expected}, got {message}" (message == expected)
    | .ok _ => throw s!"workspace descriptor {label}: expected rejection"

def pureCases : Array (Case (Unit → Except String Unit)) := #[
  ⟨"mcp.operation-wrapper", fun () => operationWrapper⟩,
  ⟨"mcp.todo-input", fun () => todoRanges⟩,
  ⟨"mcp.position-input", fun () => positions⟩,
  ⟨"mcp.search-reference-input", fun () => searchReferences⟩,
  ⟨"mcp.sync-save-close-input", fun () => syncSaveClose⟩,
  ⟨"mcp.workspace-descriptor", fun () => workspaceDescriptor⟩
]

end BeamTest.Mcp.OperationInputTest
