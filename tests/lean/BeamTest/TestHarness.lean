/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Author: Emilio J. Gallego Arias
-/

import Lean
import Lean.Data.Lsp.Ipc
import Beam.LSP.Lib.NativeLib
import BeamTest.Fixture

open Lean
open Lean.Lsp
open Lean.JsonRpc
open Lean.Lsp.Ipc

namespace BeamTest.TestHarness

structure RequestOutcome where
  result? : Option Json := none
  errorCode? : Option String := none
  errorMessage : String := ""
  deriving Inhabited

def errorCodeName : ErrorCode → String
  | .parseError => "parseError"
  | .invalidRequest => "invalidRequest"
  | .methodNotFound => "methodNotFound"
  | .invalidParams => "invalidParams"
  | .internalError => "internalError"
  | .serverNotInitialized => "serverNotInitialized"
  | .unknownErrorCode => "unknownErrorCode"
  | .contentModified => "contentModified"
  | .requestCancelled => "requestCancelled"
  | .rpcNeedsReconnect => "rpcNeedsReconnect"
  | .workerExited => "workerExited"
  | .workerCrashed => "workerCrashed"

def decodePublishDiagnostics (params : Json) : IO PublishDiagnosticsParams := do
  match fromJson? params with
  | .ok diagnosticParam => pure <| Ipc.normalizePublishDiagnosticsParams diagnosticParam
  | .error inner => throw <| IO.userError s!"Cannot decode publishDiagnostics parameters\n{inner}"

/-- Run `act` against one `lean --server` with the Beam plugin. The server's module search path is
the checkout's build output, stated here instead of inherited from `lake env`, so documents may
import the test library's built modules. The server also runs from that directory, which is outside
any Lake workspace: each file worker's `lake setup-file` then finds no lakefile and exits at once,
and never builds into the checkout. These cases test the plugin; the broker's worker cases own the
Lake path. A server that `act` leaves running (it failed before shutting the server down) is
killed and reaped; its file workers then see their stdin close and exit. -/
def withLeanServer (act : Ipc.IpcM α) : IO α := do
  let plugin ← BeamTest.Fixture.pluginPath
  let lean ← BeamTest.Fixture.Program.sdk "lean"
  let searchPath := (← BeamTest.Fixture.repoRoot) / ".lake" / "build" / "lib" / "lean"
  let child ← BeamTest.Fixture.spawn lean
    #["--server", s!"--plugin={plugin}", "-DstderrAsMessages=false", "-Dexperimental.module=true"]
    (stdio := Ipc.ipcStdioConfig) (cwd := searchPath) (env := #[("LEAN_PATH", some searchPath.toString)])
  BeamTest.Fixture.withFixtureCleanup (ReaderT.run act child) do
    -- An error here means the case already reaped the server (`Ipc.waitForExit`).
    if let .ok none ← child.tryWait.toBaseIO then
      child.kill
      discard child.wait

def initializeServer : Ipc.IpcM Unit := do
  let initializationOptions? : Option InitializationOptions := some {
    hasWidgets? := some true
    logCfg? := none
  }
  let capabilities : ClientCapabilities := {
    textDocument? := some {
      completion? := some {
        completionItem? := some {
          insertReplaceSupport? := true
        }
      }
    }
  }
  Ipc.writeRequest ⟨0, "initialize", { initializationOptions?, capabilities : InitializeParams }⟩
  let _ ← Ipc.readResponseAs 0 InitializeResult
  Ipc.writeNotification ⟨"initialized", InitializedParams.mk⟩

def shutdownServer (requestNo : Nat) : Ipc.IpcM Unit := do
  Ipc.shutdown requestNo
  discard <| Ipc.waitForExit

end BeamTest.TestHarness
