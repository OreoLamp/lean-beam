/-
Copyright (c) 2026 Lean FRO LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/


/-!
`beam-test-peer`, the scripted stand-in process Lean cases start when the subject is how Beam
treats a child, not what the child computes. It runs its arguments as steps, in order; `{pid}` in
an argument is the process ID of the peer that runs the step. Start it with `Fixture.Program.peer`.

```
out TEXT | err TEXT            write TEXT (no newline) to stdout or stderr
close-stdio                    close stdout and stderr; readers see EOF while the peer lives on
write PATH TEXT                write PATH atomically
append PATH TEXT               append TEXT to PATH
remove PATH                    remove PATH if present
await PATH MS                  wait until PATH exists; fail after MS, or once PATH's directory is gone
read-line                      read one line from stdin
open PATH | put TEXT           open PATH for writing (a FIFO blocks until it has a reader); write to it
sleep MS | hang                sleep MS milliseconds, or until killed
ignore-sigterm                 ignore SIGTERM (POSIX), so only SIGKILL ends the peer
exit CODE                      exit now with CODE
spawn STEP...                  start a descendant peer running the remaining steps, inheriting stdio
tcp-reset-server MS            print an ephemeral 127.0.0.1 port, accept one connection within MS,
                               and reset it once a line or EOF arrives on stdin
tcp-send-reset PORT TEXT       connect to 127.0.0.1:PORT, send TEXT, close with a reset
lsp-read PATH                  read one LSP message from stdin and write its body to PATH
lsp-replay FILE REQUEST        read one LSP request from stdin and write its body to REQUEST, copy
                               FILE to stdout, then end at EOF or a `!` byte on stdin
```

Without `exit`, the peer exits 0 after its last step. A failing step prints its reason on stderr and
exits 1.

Under any other name, the peer is a stand-in command: it runs the command line recorded beside it
in `NAME.argv` (arguments separated by NUL), then its own arguments, with its stdio, and exits with
that command's status. The command ends when the stand-in does, however it ends, as if the stand-in
had `exec`ed it. `beam_test.scratch.write_stub_command` makes Windows stand-ins this way: Windows
runs no shebang, and Beam looks for `NAME.exe`.
-/

namespace BeamTest.Peer

@[extern "lean_beam_peer_ignore_sigterm"] private opaque ignoreSigterm : IO Unit
@[extern "lean_beam_peer_close_stdio"] private opaque closeStdio : IO Unit
@[extern "lean_beam_peer_hold_descendants"] private opaque holdDescendants : IO Unit
@[extern "lean_beam_peer_tcp_accept"] private opaque tcpAccept (timeoutMs : UInt32) : IO UInt64
@[extern "lean_beam_peer_tcp_reset"] private opaque tcpReset (socket : UInt64) : IO Unit
@[extern "lean_beam_peer_tcp_send_reset"] private opaque tcpSendReset (port : UInt16) (payload : @& ByteArray) : IO Unit

private def number (step value : String) : IO Nat := do
  let some n := value.toNat? | throw <| IO.userError s!"{step}: expected a number, got {value.quote}"
  pure n

private def await (path : System.FilePath) (timeoutMs : Nat) : IO Unit := do
  let deadline := (← IO.monoMsNow) + timeoutMs
  let parent := path.parent.getD "."
  repeat
    if ← path.pathExists then return
    unless ← parent.isDir do throw <| IO.userError s!"await: {parent} is gone"
    if (← IO.monoMsNow) ≥ deadline then throw <| IO.userError s!"await: {path} did not appear"
    IO.sleep 5
  pure ()

/-- One LSP message body; the case that started the peer checks what it says. -/
private def readLspBody (stdin : IO.FS.Stream) : IO ByteArray := do
  let header ← stdin.getLine
  let some length := (header.dropPrefix? "Content-Length: ").bind (·.toString.trimAscii.toString.toNat?)
    | throw <| IO.userError s!"lsp-replay: expected a Content-Length header, got {header.quote}"
  unless (← stdin.getLine) == "\r\n" do throw <| IO.userError "lsp-replay: missing header separator"
  let body ← stdin.read length.toUSize
  unless body.size == length do throw <| IO.userError "lsp-replay: incomplete request body"
  pure body

private partial def steps (held : Option IO.FS.Handle) : List String → IO UInt32
  | [] => pure 0
  | "out" :: text :: rest => do
      let out ← IO.getStdout; out.putStr text; out.flush; steps held rest
  | "err" :: text :: rest => do
      let err ← IO.getStderr; err.putStr text; err.flush; steps held rest
  | "close-stdio" :: rest => do closeStdio; steps held rest
  | "write" :: path :: text :: rest => do
      let tmp := System.FilePath.mk s!"{path}.{← IO.Process.getPID}.tmp"
      IO.FS.writeFile tmp text
      IO.FS.rename tmp path
      steps held rest
  | "append" :: path :: text :: rest => do
      IO.FS.withFile path .append (·.putStr text); steps held rest
  | "remove" :: path :: rest => do
      if ← System.FilePath.pathExists path then IO.FS.removeFile path
      steps held rest
  | "await" :: path :: ms :: rest => do await path (← number "await" ms); steps held rest
  | "read-line" :: rest => do discard <| (← IO.getStdin).getLine; steps held rest
  | "open" :: path :: rest => do steps (some (← IO.FS.Handle.mk path .write)) rest
  | "put" :: text :: rest => do
      let some handle := held | throw <| IO.userError "put: no file is open"
      handle.putStr text; handle.flush; steps held rest
  | "sleep" :: ms :: rest => do IO.sleep (← number "sleep" ms).toUInt32; steps held rest
  | "hang" :: _ => do
      repeat IO.sleep 1000
      pure 0
  | "ignore-sigterm" :: rest => do ignoreSigterm; steps held rest
  | "exit" :: code :: _ => do pure (← number "exit" code).toUInt32
  | "spawn" :: rest => do
      discard <| IO.Process.spawn {
        cmd := (← IO.appPath).toString, args := rest.toArray
        stdin := .inherit, stdout := .inherit, stderr := .inherit }
      pure 0
  | "tcp-reset-server" :: ms :: rest => do
      let socket ← tcpAccept (← number "tcp-reset-server" ms).toUInt32
      -- The parent says when: a reset before its connect completes would fail the connect instead.
      discard <| (← IO.getStdin).getLine
      tcpReset socket
      steps held rest
  | "tcp-send-reset" :: port :: text :: rest => do
      tcpSendReset (← number "tcp-send-reset" port).toUInt16 text.toUTF8; steps held rest
  | "lsp-read" :: path :: rest => do
      IO.FS.writeBinFile path (← readLspBody (← IO.getStdin))
      steps held rest
  | "lsp-replay" :: file :: request :: rest => do
      let stdin ← IO.getStdin
      IO.FS.writeBinFile request (← readLspBody stdin)
      let out ← IO.getStdout
      out.write (← IO.FS.readBinFile file)
      out.flush
      let release ← stdin.read 1
      unless release.isEmpty || release == "!".toUTF8 do
        throw <| IO.userError "lsp-replay: unexpected release byte"
      steps held rest
  | step :: _ => throw <| IO.userError s!"unknown or incomplete step {step.quote}"

private def standIn (app : System.FilePath) (args : List String) : IO UInt32 := do
  let recorded := (← IO.FS.readFile (app.withExtension "argv")).splitOn "\x00"
  let cmd :: leading := recorded | throw <| IO.userError "stand-in: no recorded command"
  holdDescendants
  let child ← IO.Process.spawn {
    cmd, args := (leading ++ args).toArray, stdin := .inherit, stdout := .inherit, stderr := .inherit }
  child.wait

def main (args : List String) : IO UInt32 := do
  let app ← IO.appPath
  if app.fileStem != some "beam-test-peer" then
    try return ← standIn app args
    catch error =>
      IO.eprintln s!"beam-test-peer as {app}: {error}"
      return 1
  let pid := toString (← IO.Process.getPID)
  -- Steps after `spawn` belong to the descendant, which substitutes its own PID.
  let (own, descendant) := args.span (· != "spawn")
  try
    steps none (own.map (·.replace "{pid}" pid) ++ descendant)
  catch error =>
    IO.eprintln s!"beam-test-peer: {error}"
    pure 1

end BeamTest.Peer

def main := BeamTest.Peer.main
