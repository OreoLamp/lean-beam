/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import Beam.Mcp.StdioServer
import BeamTest.Assert
import BeamTest.Fixture

/-!
An MCP client in the test's own process. Messages enter where the stdio reader hands them over
(`Coordinator.handleIncoming`) and replies leave through the real output writer, so a case takes the
admission, fencing, cancellation and delivery path the server takes. Only the bytes are missing.
-/

namespace BeamTest.Mcp

open Lean
open Beam.Mcp.StdioServer.Internal (Coordinator)
open BeamTest.Assert (require)

structure Client where
  coordinator : Coordinator
  opts : Beam.Mcp.Server.Options
  private frames : Std.Mutex (Array Json)
  private replies : Std.Mutex (Std.HashMap String (IO.Promise Json))

namespace Client

def state (client : Client) : Beam.Mcp.Server.ServerState := client.coordinator.state

/-- Every frame the server has written, in order: replies and notifications. -/
def sent (client : Client) : IO (Array Json) := client.frames.atomically get

private def isReply (frame : Json) : Bool := (frame.getObjVal? "method").toOption.isNone

/-- Every notification the server has written, in order. -/
def notifications (client : Client) : IO (Array Json) :=
  return (← client.sent).filter (!isReply ·)

private def deliver (client : Client) (message : Json) : IO Unit := do
  match Beam.Mcp.Incoming.fromJson? message with
  | .ok incoming => client.coordinator.handleIncoming client.opts incoming
  | .error error => client.coordinator.handleInvalidMessage message error

private def envelope (method : String) (params? : Option Json) (id? : Option Json := none) : Json :=
  Json.mkObj <| [("jsonrpc", toJson "2.0"), ("method", toJson method)] ++
    (id?.map (("id", ·))).toList ++ (params?.map (("params", ·))).toList

def notify (client : Client) (method : String) (params? : Option Json := none) : IO Unit :=
  client.deliver (envelope method params?)

/-- Send one request and return its whole JSON-RPC reply. -/
def request (client : Client) (label : String) (id : Nat) (method : String)
    (params? : Option Json := none) : IO Json := do
  let id := toJson id
  let reply ← IO.Promise.new
  client.replies.atomically <| modify (·.insert id.compress reply)
  client.deliver (envelope method params? id)
  let some (some reply) ← Beam.waitTaskWithTimeout reply.result? 60000
    | throw <| IO.userError s!"{label}: no reply to request {id.compress}"
  pure reply

/-- `tools/call` parameters; `_meta` is for a progress token or a modern request's context. -/
def toolParams (name : String) (arguments : Json := Json.mkObj []) (meta? : Option Json := none) : Json :=
  Json.mkObj <| [("name", toJson name), ("arguments", arguments)] ++ (meta?.map (("_meta", ·))).toList

/-- The `_meta` that marks a request as a modern one. -/
def modernMeta : Json :=
  Json.mkObj [
    ("io.modelcontextprotocol/protocolVersion", toJson Beam.Mcp.protocolVersion),
    ("io.modelcontextprotocol/clientCapabilities", Json.mkObj [])]

def legacyInitializeParams : Json :=
  Json.mkObj [
    ("protocolVersion", toJson Beam.Mcp.legacyProtocolVersion),
    ("capabilities", Json.mkObj []),
    ("clientInfo", Json.mkObj [("name", toJson "beam-mcp-protocol-test"), ("version", toJson "0")])]

/-- The legacy handshake, which must precede a legacy session's operations. -/
def handshake (client : Client) : IO Unit := do
  discard <| BeamTest.Assert.requireObjVal "initialize" "result" <|
    ← client.request "initialize" 1 "initialize" (some legacyInitializeParams)
  client.notify "notifications/initialized"

end Client

/-- Run `act` against a fresh server, then close the session as the end of input does. -/
def withClient (opts : Beam.Mcp.Server.Options) (act : Client → IO α) : IO α := do
  let frames ← Std.Mutex.new #[]
  let replies ← Std.Mutex.new {}
  let writer ← Beam.Mcp.StdioOutput.start fun frame => do
    let json ← IO.ofExcept <| (Json.parse frame.text).mapError IO.userError
    frames.atomically <| modify (·.push json)
    if Client.isReply json then
      if let some reply := (← replies.atomically get)[(json.getObjValD "id").compress]? then
        reply.resolve json
  let coordinator ← Coordinator.ofOutput writer {}
  BeamTest.Fixture.withFixtureCleanup (act { coordinator, opts, frames, replies }) do
    coordinator.closeTransport
    let some (some (.ok ())) ← Beam.waitTaskWithTimeout writer.finishedTask 10000
      | throw <| IO.userError "the MCP output writer did not finish"

end BeamTest.Mcp
