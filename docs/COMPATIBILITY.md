# Compatibility Targets

Supported Lean toolchains, protocol revisions, and on-disk schema versions for this fork.
Backwards-compatibility policy for public APIs lives in [AGENTS.md](../AGENTS.md#core-priorities);
keep shims or versioned branches only for the named targets below.

## Current Targets

The [native toolchain build/install interface](TOOLCHAIN_BUNDLING.md) also targets an explicitly
supplied native Lean installation, including development compilers, when its build and runtime
regression passes. The standalone toolchain registries below govern the standalone install path.

Windows x86_64 native support is experimental and limited to the toolchain build/install interface
and its bundled CLI, MCP server, daemon, and LSP plugin. The checkout installer and shell wrappers
target Linux and macOS. Native CI coverage does not establish official elan Windows distribution
support; see [distribution qualification](STATUS.md#distribution).

A Lean release line is the canonical `major.minor` family recorded in
`compatible-lean-release-lines`. An exact toolchain variant is a canonical immutable
`major.minor.patch` or `major.minor.patch-rcN` name within that family.

- The supported Lean release window is 4.34–4.37. The repository defaults to 4.37.0.
  Lean 4.28–4.33, including their RC and patch variants, are no longer admitted by the
  validated-toolchain or compatible-release-line registries.
  Lean 4.33 is retired because its module writer can report success after a payload or close-time
  write failure. Beam cannot recover the missing error by checking its later artifact copy.
  The [upstream fix](https://github.com/leanprover/lean4/pull/14204) checks stream failure after
  closing the generated module. The validated minimum,
  [Lean 4.34.1](https://github.com/leanprover/lean4/blob/v4.34.1/src/library/module.cpp#L394-L404),
  includes this fix.
- Exact CI-validated Lean toolchains listed in `validated-lean-toolchains`: the latest stable point
  release of each stable line, plus the pinned RC before its stable release. Linux runs the exact
  compatibility matrix; macOS runs it in full
  mode, while combined mode qualifies the repository-pinned version. Installer tests prebuild every
  validated toolchain in both modes. See the [CI map](TESTING.md#ci-map).
  The pinned default is the only RC admitted to that matrix. Other canonical RC and patch toolchains remain admitted by release lines in
  `compatible-lean-release-lines`. Release-line variants must build and pass the local plugin
  qualification probe for their exact fingerprint.
  Shims must name the Lean/Lake API boundary they support and should be removed when the support
  window no longer needs them.
- Lean 4.34–4.36 declare `IO.Process.Child.pid` with a consuming child argument, but their C
  runtime implementations borrow that argument; 4.37 declares it borrowed.
  Beam uses the borrowed `Beam.processChildPid` declaration
  to avoid retaining child objects and their standard-stream pipe handles. Remove this declaration
  when every supported SDK borrows the child in `IO.Process.Child.pid`.
- Lean 4.37 runs child processes on libuv
  ([lean4#16418](https://github.com/leanprover/lean4/pull/16418)), which reaps each child as soon
  as it exits; earlier POSIX runtimes reap only in `Child.wait` or `Child.tryWait`.
  `Beam/ProcessJob.lean` selects its POSIX child observation and termination during elaboration. On
  4.37 it uses Lean's non-consuming `tryWait` and `Child.kill`, which signals a `setsid` group under
  the runtime's lock. On 4.34–4.36 it observes with a non-reaping `waitid` and keeps an exited
  leader unreaped, so its group ID cannot be reused before termination. On 4.37 that last guarantee
  narrows to Lean's: once every member of an owned group has exited, a later termination request
  may signal a new group that reused its ID. Remove the earlier branch when 4.37 is the minimum.
- Lean nightly toolchain distributions, qualified separately on Linux by
  [Lean Nightly](../.github/workflows/nightly.yml) through the native build/install interface.
  Each run selects one dated SDK and records its compiler identity. Standalone installations require
  explicit custom-toolchain admission for nightly toolchains; native builds use their supplied SDK
  directly. Nightlies are not added to the validated release registry.
- Module saves publish the `.ir.sig` companion and its Lake output descriptor on every supported
  toolchain. The internal module-save request requires an IR signature output path. Save traces
  use Lake's full `ModulePreSetup.trace` directly. Lake 4.34–4.35 require the C output descriptor;
  4.36, 4.37 and current nightly SDKs use optional `ModuleOutputDescrs.c?`. Beam supplies the generated C
  descriptor on both shapes.
- `Lean.Lsp.VersionedTextDocumentIdentifier` uses positional construction and matching across
  the `version?` → `version` field rename in
  [Lean #16237](https://github.com/leanprover/lean4/pull/16237), reverted by
  [Lean #16356](https://github.com/leanprover/lean4/pull/16356). Both forms carry a `DocumentUri`
  and an `Option Nat`. Progress accepts an unknown version; snapshot-bound requests require one.
  Named version fields can be used again when every supported SDK includes the rename.
- Standalone installation manifest schema 4 and native installation manifest schema 3.
  Earlier installation records do not establish a complete component
  set and must be reinstalled; they are not accepted as current installation inventories.
- [CLI session descriptor](../Beam/Daemon/Protocol.lean) schema 5. It freezes one workspace binding,
  the canonical owning installation root, generation identity, lifecycle, endpoint, and capability.
  Workspace bindings require a Lean
  command, plugin, toolchain, and bundle identity. Descriptors and their workspace bindings reject
  undeclared fields, including removed Rocq configuration. Schema-less, schema-1, the superseded
  schema-2 multi-binding shape, schema 3 with its obsolete client-executable and
  caller-selected-port fields, schema 4 without installation ownership, and unknown records are
  reported and remain fenced. Normal startup does not decode, delete, or migrate them.
  Opaque records cannot establish installation ownership; after independently stopping their
  original owner, an operator must preserve and archive them explicitly. Typed descriptors require
  their exact generation ID and the owning installation for recovery. A different installation
  cannot stop or recover that owner. Persisted PIDs are never recovery signal capabilities.
- Foreground wrapper owners handle SIGINT and, on POSIX, SIGTERM/SIGHUP through cleanup. Windows
  supports the SIGINT watcher; POSIX termination/hangup tests do not establish Windows console-group
  shutdown behavior. Attached commands retain one-shot SIGINT interruption and inherited TERM/HUP
  dispositions. Owner shutdown is cooperative, including during synchronous I/O.
- MCP `2026-07-28` is the preferred stdio protocol revision. MCP `2025-11-25` remains a named
  transition target for initialization-based clients. Reconsider the legacy path before the 0.3
  release once the clients named by the setup guide can all use per-request metadata.
- Codex CLI `0.147.0` is the validated target for the client-specific
  `mcp_servers.lean-beam.supports_parallel_tool_calls = true` adapter owned by
  `scripts/install-mcp.sh`. Remove the adapter once the supported Codex client infers safe
  concurrency from MCP tool annotations or otherwise no longer requires the setting.
- Documented real client requirements, when they name an owner and removal condition.

## Raising The Minimum Lean Version

Raising the minimum Lean version must enable a concrete correctness, API, or maintainability
improvement — not reduced CI time alone. Remove any shim whose supported Lean window no longer
needs it.
