/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/

import BeamTest.Case
import BeamTest.Assert
import BeamTest.Stdio
import Beam.Mcp.StdioServer

open Lean

namespace BeamTest.Mcp.FramingTest

/-!
Line framing of the stdio transport, run in process: `runStdio` reads the bytes given as stdin to
EOF and its replies are read back from stdout. The default `Options` resolve no runtime, so every
reply here is produced without one. Each rejected frame is followed by a valid request, whose reply
shows the reader recovered; reading to EOF exposes a missing or extra reply. The real process
stdin (CRLF, an unterminated last frame) stays with `test_mcp_application.py`.
-/

private def discover (id : String) : String :=
  "{\"jsonrpc\":\"2.0\",\"id\":\"" ++ id ++ "\",\"method\":\"server/discover\",\"params\":{\"_meta\":{" ++
    "\"io.modelcontextprotocol/protocolVersion\":\"" ++ Beam.Mcp.protocolVersion ++
    "\",\"io.modelcontextprotocol/clientCapabilities\":{}}}}"

private def initializeNullParams (id : String) : String :=
  "{\"jsonrpc\":\"2.0\",\"id\":" ++ id ++ ",\"method\":\"initialize\",\"params\":null}"

/-- The reply frames for `stdin`, after `runStdio` returned at EOF without writing to stderr. -/
private def serve (label stdin : String) : IO (Array Json) := do
  let exit ← BeamTest.Stdio.capture (stdin := stdin) do
    Beam.Mcp.Server.runStdio {}
    pure 0
  BeamTest.Assert.require s!"{label}: stderr: {exit.stderr}" exit.stderr.isEmpty
  BeamTest.Assert.require s!"{label}: replies end with a newline: {exit.stdout}" (exit.stdout.endsWith "\n")
  (exit.stdout.splitOn "\n").dropLast.toArray.mapM fun frame => IO.ofExcept <|
    (Json.parse frame).mapError (s!"{label}: reply is not JSON: {frame}: " ++ ·)

private def requireCount (label : String) (frames : Array Json) (count : Nat) : IO Unit :=
  BeamTest.Assert.require s!"{label}: expected {count} replies, got {frames.size}: {frames.map (·.compress)}"
    (frames.size == count)

/-- The reply's ID exactly as written on the wire. -/
private def replyId (reply : Json) : String :=
  (reply.getObjValD "id").compress

private def requireDiscovered (label : String) (reply : Json) (id : String) : IO Unit := do
  BeamTest.Assert.require s!"{label}: reply ID {replyId reply}, expected \"{id}\"" (replyId reply == s!"\"{id}\"")
  let versions := reply.getObjValD "result" |>.getObjValD "supportedVersions"
  BeamTest.Assert.require s!"{label}: {reply.compress} lists {Beam.Mcp.protocolVersion}"
    ((versions.getArr?.toOption.getD #[]).contains (toJson Beam.Mcp.protocolVersion))

private def requireError (label : String) (reply : Json) (id : String) (code : Int) (message : String) :
    IO Unit := do
  BeamTest.Assert.require s!"{label}: reply ID {replyId reply}, expected {id}" (replyId reply == id)
  let error := reply.getObjValD "error"
  BeamTest.Assert.require s!"{label}: {reply.compress} has code {code}" (error.getObjValD "code" == toJson code)
  let text := (error.getObjValD "message").getStr?.toOption.getD ""
  BeamTest.Assert.require s!"{label}: '{text}' contains '{message}'" (text.contains message)

/-- A terminated frame gets exactly one reply, whichever line ending it uses. -/
private def terminated (ending : String) : IO Unit := do
  let frames ← serve s!"ending {ending.quote}" (discover "one" ++ ending)
  requireCount "terminated" frames 1
  requireDiscovered "terminated" frames[0]! "one"

/-- A rejected frame gets one error, with the request ID when the envelope has a usable one. -/
private def rejected (frame id : String) (code : Int) (message : String) : IO Unit := do
  let frames ← serve frame (frame ++ discover "after" ++ "\n")
  requireCount frame frames 2
  requireError frame frames[0]! id code message
  requireDiscovered s!"{frame}: recovery" frames[1]! "after"

/-- An integral request ID spelled as a decimal or an exponent is answered as the integer. -/
private def integralId (spelling : String) : IO Unit := do
  let frames ← serve spelling (initializeNullParams spelling ++ "\n")
  requireCount spelling frames 1
  requireError spelling frames[0]! "1" (-32602) "initialize params must be an object, got null"

@[beam_cases inprocess]
def framingCases : Array (Case (IO Unit)) := #[
  ⟨"mcp.framing.lf", terminated "\n"⟩,
  ⟨"mcp.framing.crlf", terminated "\r\n"⟩,
  ⟨"mcp.framing.unterminated-final-frame", do
    let frames ← serve "unterminated" (initializeNullParams "\"eof-tail\"")
    requireCount "unterminated" frames 1
    requireError "unterminated" frames[0]! "\"eof-tail\"" (-32602) "initialize params must be an object, got null"⟩,
  ⟨"mcp.framing.invalid-envelope-with-usable-id",
    rejected "{\"jsonrpc\":\"1.0\",\"id\":\"invalid-envelope\",\"method\":\"server/discover\"}\n"
      "\"invalid-envelope\"" (-32600) "jsonrpc=\"2.0\""⟩,
  ⟨"mcp.framing.duplicate-member",
    rejected "{\"jsonrpc\":\"2.0\",\"id\":\"duplicate\",\"method\":\"server/discover\",\"params\":{},\"params\":{}}\n"
      "null" (-32700) "duplicate object key"⟩,
  ⟨"mcp.framing.blank-line", rejected "\n" "null" (-32700) "unexpected end of input"⟩,
  ⟨"mcp.framing.fractional-request-id",
    rejected "{\"jsonrpc\":\"2.0\",\"id\":1.5,\"method\":\"server/discover\"}\n"
      "null" (-32600) "request id must be a string or integer"⟩,
  ⟨"mcp.framing.decimal-request-id", integralId "1.0"⟩,
  ⟨"mcp.framing.exponent-request-id", integralId "1e0"⟩
]

end BeamTest.Mcp.FramingTest
