/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import Lean
import Beam.Broker.Protocol
import Beam.Cli.Error
import Beam.Cli.SessionCommand
import Beam.Cli.Usage
import Beam.Path
import Beam.LSP.Todo
import Beam.LSP.Lib.Position

open Lean

namespace Beam.Cli

open Beam.Broker

structure CliOptions where
  explicitRoot? : Option System.FilePath := none
  explicitControlDir? : Option System.FilePath := none
  jsonOutputFormat : JsonOutputFormat := .compact
  args : List String := []

/-- A pure argument parse. Path resolution and input reads stay in `CliM`, which lifts it. -/
abbrev CliParse := Except CliFailure

structure ParsedTextArg where
  text : String
  source : String := "argv"

def parseNatArg (name value : String) : CliParse Nat := do
  let some n := value.toNat?
    | throw <| CliFailure.argument name value (fun preview => s!"invalid {name} '{preview}'")
  pure n

/-- Parse a 1-based CLI line number and convert it to a 0-based internal LSP line. -/
def parseLineArg (name value : String) : CliParse Nat := do
  let n ← parseNatArg name value
  let some line := Beam.LSP.Lib.PublicPosition.lineToLsp? n
    | throw <| CliFailure.argument name value (fun preview => s!"{name} must be a 1-based positive integer, got '{preview}'")
  pure line

def joinTextArgs (args : List String) : Option String :=
  if args.isEmpty then none else some <| String.intercalate " " args

def hasSubstring (text needle : String) : Bool :=
  match text.splitOn needle with
  | [_] => false
  | _ => true

def textArgUsage (cmdHead : String) : String :=
  s!"usage: lean-beam [--pretty] [--root PATH] {cmdHead} [--profile] (--stdin | --text-file <path> | -- <text...> | <text...>)"

def textArgReadsStdin (args : List String) : Bool :=
  match args with
  | ["--stdin"] => true
  | _ => false

/-- Where command text comes from, selected before anything is read. -/
inductive TextArgInput where
  | stdin
  | file (path : String)
  | argv (text : String)
  deriving BEq, Repr

def parseTextArgInput (cmdHead : String) (args : List String) : CliParse TextArgInput := do
  let invalid := fun (_ : Unit) =>
    CliFailure.argument "text arguments" (String.intercalate " " args)
      (fun preview => s!"missing or invalid text arguments for {cmdHead}: {preview}") (some (textArgUsage cmdHead))
  match args with
  | [] => throw <| invalid ()
  | ["--stdin"] => pure .stdin
  | ["--text-file", path] => pure (.file path)
  | "--" :: rest => do
      let some text := joinTextArgs rest | throw <| invalid ()
      pure (.argv text)
  | "--stdin" :: _ | "--text-file" :: _ => throw <| invalid ()
  | _ => do
      let some text := joinTextArgs args | throw <| invalid ()
      pure (.argv text)

def parseTextArg (cmdHead : String) (args : List String) : CliM ParsedTextArg := do
  match ← parseTextArgInput cmdHead args with
  | .stdin => pure { text := ← (← IO.getStdin).readToEnd, source := "stdin" }
  | .file path => pure { text := ← readCliFile "--text-file" path, source := s!"text-file:{path}" }
  | .argv text => pure { text }

/-- Consume the optional profiling selector before a text input selector.
Reject a misplaced standalone argv flag rather than silently executing it as a Lean comment.
Do not inspect complete text arguments, file contents, or stdin. -/
def parseProfileArg (args : List String) : CliParse (Bool × List String) := do
  match args with
  | "--profile" :: "--profile" :: _ =>
      throw <| CliFailure.usage "duplicate --profile" none
  | "--profile" :: rest => pure (true, rest)
  | ["--text-file", _] => pure (false, args)
  | _ =>
      if args.contains "--profile" then
        throw <| CliFailure.usage
          "misplaced --profile: place it before the Lean text selector, for example --profile -- \"simp\". For a literal Lean comment, pass the complete text as one argument, via --stdin, or via --text-file."
          none
      pure (false, args)

def parseJsonText (label text : String) : CliParse Json := do
  match Json.parse text with
  | .ok json => pure json
  | .error err => throw <| CliFailure.argument label text (fun preview =>
      s!"invalid {label}: {(argumentPreview "parse error" err).preview}; input: {preview}")

def handleArgUsage (cmdHead : String) : String :=
  s!"usage: lean-beam [--pretty] [--root PATH] {cmdHead} <handle-json|-|--handle-file <path>>"

def handleArgReadsStdin (args : List String) : Bool :=
  match args with
  | "-" :: _ => true
  | _ => false

private def extractHandleJson (json : Json) : Json :=
  match json.getObjVal? "next_handle" with
  | .ok handle => handle
  | .error _ =>
      match json.getObjVal? "result" with
      | .ok result =>
          match result.getObjVal? "next_handle" with
          | .ok handle => handle
          | .error _ => json
      | .error _ => json

def parseHandleText (raw : String) : CliParse Handle := do
  let json ← parseJsonText "handle json" raw
  match fromJson? (extractHandleJson json) with
  | .ok handle => pure handle
  | .error err =>
      throw <| CliFailure.argument "handle payload" raw (fun preview =>
        s!"invalid handle payload: {(argumentPreview "handle error" err).preview}; input: {preview}")

def parseHandleArg (arg : String) : CliM Handle := do
  let raw ←
    if arg == "-" then
      (← IO.getStdin).readToEnd
    else
      pure arg
  parseHandleText raw

def parseHandleInput (cmdHead : String) (args : List String) : CliM (Handle × List String) := do
  match args with
  | [] =>
      throw <| CliFailure.usage s!"missing handle input for {cmdHead}" (some (handleArgUsage cmdHead))
  | "--handle-file" :: path :: rest =>
      pure ((← parseHandleText (← readCliFile "--handle-file" path)), rest)
  | "--handle-file" :: _ =>
      throw <| CliFailure.usage s!"missing handle input for {cmdHead}" (some (handleArgUsage cmdHead))
  | arg :: rest =>
      pure ((← parseHandleArg arg), rest)

private def parseLeanDiagnosticScopeArgs
    (command : String)
    (args : List String) : CliParse Beam.Broker.DiagnosticScope :=
  let usage := s!"usage: lean-beam [--pretty] [--root PATH] {command} <path> [+all-diagnostics]"
  match args with
  | [] => pure Beam.Broker.DiagnosticScope.errors
  | ["+all-diagnostics"] => pure Beam.Broker.DiagnosticScope.all
  | _ => throw <| CliFailure.argument s!"{command} arguments" (String.intercalate " " args)
      (fun preview => s!"invalid {command} arguments: {preview}") (some usage)

def parseLeanSyncArgs (args : List String) : CliParse Beam.Broker.DiagnosticScope :=
  parseLeanDiagnosticScopeArgs "sync" args

def parseLeanRefreshArgs (args : List String) : CliParse Beam.Broker.DiagnosticScope :=
  parseLeanDiagnosticScopeArgs "refresh" args

def parseLeanSaveArgs (args : List String) : CliParse Beam.Broker.DiagnosticScope :=
  parseLeanDiagnosticScopeArgs "save" args

def parseLeanCloseSaveArgs (args : List String) : CliParse Beam.Broker.DiagnosticScope :=
  parseLeanDiagnosticScopeArgs "close-save" args

def leanReferencesUsage : String :=
  "usage: lean-beam [--pretty] [--root PATH] references <path> <version> <line> <character> [--include-declaration|--exclude-declaration]"

def parseLeanReferencesArgs (args : List String) : CliParse Bool := do
  match args with
  | [] => pure true
  | ["--include-declaration"] => pure true
  | ["--exclude-declaration"] => pure false
  | _ =>
      throw <| CliFailure.argument "references arguments" (String.intercalate " " args)
        (fun preview => s!"invalid references arguments: {preview}") (some leanReferencesUsage)

def leanGoalsUsage : String :=
  "usage: lean-beam [--pretty] [--root PATH] goals before|after <path> <version> <line> <character>"

def parseLeanGoalsModeArg (mode : String) : CliParse GoalMode := do
  match mode with
  | "before" => pure .before
  | "after" => pure .after
  | _ => throw <| CliFailure.argument "goals mode" mode (fun preview => s!"invalid goals mode '{preview}'") (some leanGoalsUsage)

private def parseTodoKindArg (value : String) : CliParse Beam.LSP.Todo.TodoKind := do
  match fromJson? (α := Beam.LSP.Todo.TodoKind) (Json.str value) with
  | .ok kind => pure kind
  | .error err =>
      let allowed := String.intercalate ", " Beam.LSP.Todo.TodoKind.allKeys.toList
      throw <| CliFailure.argument "todo kind" value (fun preview =>
        s!"invalid todo kind '{preview}' (expected one of: {allowed}): {(argumentPreview "kind error" err).preview}")

def leanTodoUsage : String :=
  "usage: lean-beam [--pretty] [--root PATH] todo <path> <version> [<startLine> <startCharacter> <endLine> <endCharacter>] [--kind <kind> ...]"

def parseLeanTodoArgs (args : List String) : CliParse (Option (Array Beam.LSP.Todo.TodoKind)) := do
  let rec loop (args : List String) (kinds : Array Beam.LSP.Todo.TodoKind) :
      CliParse (Option (Array Beam.LSP.Todo.TodoKind)) := do
    match args with
    | [] =>
        pure (if kinds.isEmpty then none else some kinds)
    | "--kind" :: kind :: rest =>
        loop rest (kinds.push (← parseTodoKindArg kind))
    | _ =>
        throw <| CliFailure.argument "todo arguments" (String.intercalate " " args)
          (fun preview => s!"invalid todo arguments: {preview}") (some leanTodoUsage)
  loop args #[]

private def WrapperSessionCommand.arguments : WrapperSessionCommand → Array String
  | .serve => #["serve"]
  | .status => #["status"]
  | .stop => #["stop"]
  | .recoverGeneration generation => #["recover", "--generation", generation]

private def sessionCommand (executable : String)
    (root sessionDir : System.FilePath)
    (command : WrapperSessionCommand) : Beam.CommandInvocation := {
  executable
  arguments := #["--root", root.toString, "--session-dir", sessionDir.toString] ++ command.arguments
}

/-- One exact public wrapper-session invocation, without shell quoting. -/
def wrapperSessionCommand (root sessionDir : System.FilePath)
    (command : WrapperSessionCommand) : Beam.CommandInvocation :=
  sessionCommand "lean-beam" root sessionDir command

/-- Both installation layouts expose the public frontend under bin; Windows uses a native executable. -/
def installationSessionCommand (installationRoot root sessionDir : System.FilePath)
    (command : WrapperSessionCommand) : Beam.CommandInvocation :=
  let executable := installationRoot / "bin" /
    (if System.Platform.isWindows then "lean-beam.exe" else "lean-beam")
  sessionCommand executable.toString root sessionDir command

def installationCommandFallback : String :=
  "If the owning installation's executable no longer exists, interrupt the original foreground owner or use its supervisor."

def parseEnvFlag (raw : String) : Bool :=
  let normalized := raw.trimAscii.toString.toLower
  !(normalized.isEmpty || normalized == "0" || normalized == "false" || normalized == "no")

def envFlag? (name : String) : IO (Option Bool) := do
  match ← IO.getEnv name with
  | some raw => pure <| some (parseEnvFlag raw)
  | none => pure none

private def rootResolutionFailure (root : String) (error : IO.Error) : CliFailure :=
  match error with
  | .noFileOrDirectory .. => .argument "--root" root (fun preview => s!"workspace root does not exist: {preview}")
  | .permissionDenied .. => .argument "--root" root (fun preview => s!"permission denied while resolving workspace root: {preview}")
  | .inappropriateType .. => .argument "--root" root (fun preview => s!"workspace root is not a directory: {preview}")
  | .invalidArgument .. => .argument "--root" root (fun preview => s!"workspace root cannot be resolved: {preview}")
  | _ =>
      { CliFailure.argument "--root" root (fun preview =>
          s!"cannot resolve workspace root '{preview}': {(argumentPreview "IO detail" error.toString).preview}") with
        failure.error.code := "internalError", exitCode := 1 }

private def resolveExplicitRootArg (root : String) : CliM System.FilePath := do
  let requested := System.FilePath.mk root
  let path ← match ← (Beam.resolveExistingPath requested).toBaseIO with
    | .ok path => pure path
    | .error (.noFileOrDirectory ..) =>
        -- realPath can mask permission failures and cycles as ENOENT. Refine using typed stat.
        match ← requested.metadata.toBaseIO with
        | .error error => throw <| rootResolutionFailure root error
        | .ok _ => throw <| .argument "--root" root (fun preview => s!"workspace root cannot be resolved: {preview}")
    | .error error => throw <| rootResolutionFailure root error
  let metadata ← match ← path.metadata.toBaseIO with
    | .ok metadata => pure metadata
    | .error error => throw <| rootResolutionFailure root error
  unless metadata.type == .dir do
    throw <| .argument "--root" root (fun preview => s!"workspace root is not a directory: {preview}")
  pure path

private def resolveSessionDirArg (dir : String) : CliM System.FilePath := do
  let path := System.FilePath.mk dir
  match ← (Beam.observeEntry path).toBaseIO with
  | .ok .absent => Beam.resolvePathForCreation path
  | .ok kind =>
      if kind == .symlink || kind == .junction then
        throw <| .argument "--session-dir" dir (fun preview => s!"--session-dir does not accept a symbolic-link leaf: '{preview}'")
      if let .reparse _ := kind then
        throw <| .argument "--session-dir" dir (fun preview => s!"--session-dir does not accept a reparse-point leaf: '{preview}'")
      Beam.resolveExistingPath path
  | .error error => throw <| .argument "--session-dir" dir (fun preview =>
      s!"cannot inspect --session-dir '{preview}': {(argumentPreview "IO detail" error.toString).preview}")

private def misplacedPrettyCommand? : List String → Option String
  | [] => none
  | command :: rest =>
      let textBearing := command == "run-at" || command == "run-at-handle" ||
        command == "run-with" || command == "run-with-linear" || command == "workspace-symbols"
      let knownCommand := (commandUsage? command).isSome || command == "help" || command == "-h"
      if textBearing || !knownCommand then
        none
      else if rest.contains "--pretty" then
        some command
      else
        none

/-- Global selectors as written, before any path is resolved. -/
structure GlobalArgs where
  root? : Option String := none
  sessionDir? : Option String := none
  jsonOutputFormat : JsonOutputFormat := .compact
  args : List String := []
  deriving BEq, Repr

/-- A failure after `--pretty` keeps the pretty format it selected. -/
private def CliFailure.inFormat (failure : CliFailure) (format : JsonOutputFormat) : CliFailure :=
  if format == .pretty then { failure with jsonOutputFormat := .pretty } else failure

/-- Parse the global selector prefix. Command-level text stays opaque. -/
partial def parseGlobalArgs (parsed : GlobalArgs := {}) : List String → CliParse GlobalArgs
  | args =>
      let fail (failure : CliFailure) : CliParse GlobalArgs := throw (failure.inFormat parsed.jsonOutputFormat)
      match args with
      | "--pretty" :: rest => parseGlobalArgs { parsed with jsonOutputFormat := .pretty } rest
      | "--root" :: root :: rest =>
          if parsed.root?.isSome then
            fail <| .usage "--root was specified more than once" (some "usage: lean-beam [--pretty] --root PATH <command> ...")
          else parseGlobalArgs { parsed with root? := some root } rest
      | ["--root"] => fail <| .usage "--root requires PATH" (some "usage: lean-beam [--pretty] --root PATH <command> ...")
      | "--session-dir" :: dir :: rest =>
          if parsed.sessionDir?.isSome then
            fail <| .usage "--session-dir was specified more than once"
              (some "usage: lean-beam [--pretty] [--root PATH] --session-dir DIR <command> ...")
          else if !(System.FilePath.mk dir).isAbsolute then
            fail <| .argument "--session-dir" dir (fun preview => s!"--session-dir requires an absolute path, got '{preview}'")
          else parseGlobalArgs { parsed with sessionDir? := some dir } rest
      | ["--session-dir"] => fail <| .usage "--session-dir requires DIR" (some "usage: lean-beam [--pretty] [--root PATH] --session-dir DIR <command> ...")
      | rest =>
          match misplacedPrettyCommand? rest with
          | some command =>
              fail <| CliFailure.argument "--pretty" "--pretty"
                (fun _ => "--pretty is a global JSON formatting option; place it before the command, for example: lean-beam --pretty " ++ command ++ " ...")
                (commandUsage? command)
          | none => pure { parsed with args := rest }

/-- Resolve the selected root and session directory on the filesystem. -/
def GlobalArgs.resolve (parsed : GlobalArgs) : CliM CliOptions := do
  try
    return {
      explicitRoot? := ← parsed.root?.mapM resolveExplicitRootArg
      explicitControlDir? := ← parsed.sessionDir?.mapM resolveSessionDirArg
      jsonOutputFormat := parsed.jsonOutputFormat
      args := parsed.args }
  catch failure => throw (failure.inFormat parsed.jsonOutputFormat)

def parseCliOptions (args : List String) : CliM CliOptions := do
  (← parseGlobalArgs {} args).resolve

end Beam.Cli
