# Wrapper Session And Control-Directory Contract

Internal ownership, security, and lifecycle contract for the CLI wrapper (`lean-beam`) and its
foreground-owned daemon (`lean-beam serve`). For user-facing CLI commands, see [CLI.md](../CLI.md);
for recovery procedures, see [MAINTENANCE.md](../MAINTENANCE.md).

## Session Descriptor And Foreground Ownership

A CLI session descriptor is the schema-versioned `beam-daemon.json` inside the selected session
directory. It contains one generation identity, random capability, lifecycle state (`live` or
`draining`), loopback endpoint, and frozen workspace binding.

- Exactly one foreground `lean-beam serve` process owns a generation. It launches the daemon in a
  dedicated process session, passes identity, configuration hash, and random capability over piped
  stdin, and retains the write end.
- The daemon watches stdin EOF: EOF closes admission, marks admitted requests for cancellation, shuts
  down backend sessions, and stops the listener. There is no heartbeat, lease, or time-based expiry.
- Every wrapper request (including cancellation, probes, and shutdown) verifies the selected generation
  via the daemon's bounded same-connection identity greeting before presenting the capability.
- Ordinary wrapper commands never start a daemon, take the session mutation lock, or rewrite control
  files; they attach read-only to the frozen binding. Persisted PIDs are display-only diagnostics and
  are never probed or signalled.

## Control-Directory Permissions And Locations

Before creating a lock or descriptor, Beam creates a missing control leaf with mode `0700` (or
validates that an existing leaf is a real, non-symlinked `0700` directory owned by the current OS user;
on Windows, owned by the current user with an allow-only DACL). Existing permissions are never mutated.
The mode-`0600` descriptor is written via an exclusive random temporary file; reads and updates reject
symlinks and non-files.

- Default session directory: `<root>/.beam`.
- `--session-dir DIR`: exact absolute path repeated by every participant.
- `BEAM_SESSION_ROOT`: absolute writable base under which canonical roots are hashed (for sandboxed or
  read-only trees). Never fall back implicitly between locations.

## Startup, Shutdown, And Recovery Fences

- **Startup:** The daemon binds loopback port `0` and emits one typed readiness message on private
  stdout only after its listener and lifetime watchers are installed. Daemon stderr drains into a
  private startup-log inode (up to 64 KiB) with bounded in-memory fallback.
- **Shutdown:** `lean-beam --root ROOT stop` transitions the exact generation from `live` to `draining`
  under the control lock before sending authenticated shutdown. Normal holder exit removes only its
  exact draining generation after confirmed leader exit and stderr EOF.
- **Abnormal exit / owner loss:** Unexpected daemon exit or abrupt owner loss retains the descriptor
  fenced until explicit `lean-beam --root ROOT recover --generation ID` quarantines that exact
  generation without signalling any process.
- **Installation isolation:** Stop and recover compare the descriptor's recorded concrete installation
  root against the invoking executable's concrete root; independent installations cannot control each
  other's owners.
- **Wrapper vs standalone broker:** Wrapper-owned daemons reject `initWorkspace`, `listWorkspaces`, and
  `dropWorkspace` (`ServerMode`). Standalone multi-workspace broker mode is maintainer/test-only.

## Module Map

- [Beam/Cli.lean](../../Beam/Cli.lean): top-level dispatch (`Beam.Cli.main`); [Beam/Cli/Main.lean](../../Beam/Cli/Main.lean) is the executable root.
- [Beam/Cli/Commands.lean](../../Beam/Cli/Commands.lean),
  [Beam/Cli/Args.lean](../../Beam/Cli/Args.lean),
  [Beam/Cli/Usage.lean](../../Beam/Cli/Usage.lean),
  [Beam/Cli/Output.lean](../../Beam/Cli/Output.lean): command table, argument parsing, usage, and
  boundary presentation.
- [Beam/Cli/DaemonManager.lean](../../Beam/Cli/DaemonManager.lean),
  [Beam/Cli/Lock.lean](../../Beam/Cli/Lock.lean),
  [Beam/Daemon/Paths.lean](../../Beam/Daemon/Paths.lean),
  [Beam/Daemon/Startup.lean](../../Beam/Daemon/Startup.lean): registry management, kernel-backed locks,
  OS-assigned endpoint readiness, and non-signalling recovery.
- [Beam/Cli/Broker.lean](../../Beam/Cli/Broker.lean),
  [Beam/Cli/LeanOperation.lean](../../Beam/Cli/LeanOperation.lean): broker plumbing, progress, and
  connection-owned interrupt cancellation.
- [Beam/Cli/Info.lean](../../Beam/Cli/Info.lean),
  [Beam/Cli/Prune.lean](../../Beam/Cli/Prune.lean),
  [Beam/Cli/ClientDoctor.lean](../../Beam/Cli/ClientDoctor.lean): `doctor`, `prune`, and static client
  configuration inspection.
- [Beam/Path.lean](../../Beam/Path.lean), [Beam/System.lean](../../Beam/System.lean): canonical path
  resolution and process helpers.
- [Beam/Installation](../../Beam/Installation) (shipped reader/lookup) vs
  [Beam/Install](../../Beam/Install) (source-side `beam-install-runtime`, never imported by shipped
  binaries).
- Installer shell split: [scripts/install-beam.sh](../../scripts/install-beam.sh) (orchestration),
  [scripts/install-lib.sh](../../scripts/install-lib.sh) (helpers),
  [scripts/install-locations.sh](../../scripts/install-locations.sh) (paths/prompting),
  [scripts/install-mcp.sh](../../scripts/install-mcp.sh) (MCP registration).
