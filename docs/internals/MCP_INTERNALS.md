# MCP Internals and Broker Stream Contract

Internal architecture, module ownership, and private broker-stream invariants for `lean-beam-mcp`.
For the public protocol and tool contract, see [MCP.md](../MCP.md) and [MCP_TOOLS.md](../MCP_TOOLS.md);
for transport admission, output budgets, and shutdown semantics, see
[MCP_TRANSPORT_CONTRACT.md](../MCP_TRANSPORT_CONTRACT.md).

## Code Ownership

- [Beam/Broker/Protocol.lean](../../Beam/Broker/Protocol.lean) owns broker request, response, handle,
  and stream envelopes.
- [Beam/Broker/Server.lean](../../Beam/Broker/Server.lean) owns workspace runtimes, document state,
  sessions, metrics, cancellation, and handle invalidation.
- [Beam/Lean/Operation.lean](../../Beam/Lean/Operation.lean) owns curated Lean operations, typed inputs,
  schemas, and operation-to-broker adapters.
- [Beam/Workspace/Protocol.lean](../../Beam/Workspace/Protocol.lean) owns the public local descriptor
  and broker-internal lifecycle types.
- [Beam/Lean/Workspace.lean](../../Beam/Lean/Workspace.lean) owns Lean/Lake root validation.
- [Beam/Mcp/Projection.lean](../../Beam/Mcp/Projection.lean) owns MCP tool names, descriptors, and schemas.
- [Beam/Mcp/Render.lean](../../Beam/Mcp/Render.lean) renders MCP tool results and errors as compact plain
  text for `content[0].text`.
- [Beam/Output.lean](../../Beam/Output.lean) owns the shared normalized CLI/MCP result and error projection.
- [Beam/Mcp/Protocol.lean](../../Beam/Mcp/Protocol.lean) owns MCP JSON-RPC helpers.
- [Beam/Mcp/Reporting.lean](../../Beam/Mcp/Reporting.lean) owns runtime-free logging policy and raw-text
  projection data shared by execution and delivery.
- [Beam/Mcp/Options.lean](../../Beam/Mcp/Options.lean) owns executable options and usage.
- [Beam/Mcp/Application.lean](../../Beam/Mcp/Application.lean) composes executable startup, installation
  identity, exact membership lookup for workspace creation, and reuse admission against the retained
  runtime description.
- [Beam/Version.lean](../../Beam/Version.lean) holds pure identity data and rendering; installation
  discovery belongs to the application adapters.
- [Beam/Mcp/Server.lean](../../Beam/Mcp/Server.lean) owns descriptor resolution, lazy broker-runtime
  access, idle/LRU workspace eviction, the typed protocol-family state machine, and the synchronous
  protocol-test seam.
- [Beam/Mcp/StdioServer.lean](../../Beam/Mcp/StdioServer.lean) owns the permanent stdin reader,
  concurrent coordination, cancellation, cache-control barriers, idle-workspace sweeper, and shutdown.
- [Beam/Mcp/StdioOutput.lean](../../Beam/Mcp/StdioOutput.lean) owns bounded output reservations,
  notification buffering, and the sole stdout writer.
- [Beam/Mcp/ServerMain.lean](../../Beam/Mcp/ServerMain.lean) is the executable entry point.

## MCP Projection And Dispatch Boundaries

MCP work goes through the shared Lean operation layer in
[Beam/Lean/Operation.lean](../../Beam/Lean/Operation.lean) and the typed projection in
[Beam/Mcp/Projection.lean](../../Beam/Mcp/Projection.lean). `Beam.Lean.Operation` owns curated
operations, typed inputs, broker adapters, descriptions, and base schemas. The MCP projection adds
its required workspace descriptor and normalizes result names.

Every workspace-bound request carries `{"workspace":{"root":"/absolute/project"}}`, resolved through
[Beam/Lean/Workspace.lean](../../Beam/Lean/Workspace.lean) and canonicalized before deriving the private
broker cache key. MCP protocol state never stores a current/default workspace. `ServerState` owns only
the optional shared `ServerRuntime` and its runtime-control mutex; workspace membership and canonical
roots remain broker-owned. In-process lifecycle calls use `initWorkspaceWithConfig` and `dropWorkspace`
directly rather than routing through broker JSON dispatch.

CLI and MCP share semantic dispatch, not transport coordination:

- A CLI daemon accepts one broker request per socket connection; the connection owns routing and
  disconnect cancellation.
- MCP multiplexes requests over one stdio stream; `Beam.Mcp.StdioServer` owns exact JSON-RPC ID
  routing, serialized output, client cancellation, and workspace-control barriers.
- Both converge on `ServerRuntime.dispatchRequestWithHandle`, whose admission handle is the shared
  cancellation and drain boundary. `ServerRuntime` remains transport-agnostic.

### Stdio Coordination Invariants

- One dedicated input task reads stdin; one transport writer owns every stdout message.
- Admitted workers, notifications, and broker cleanup never wait for stdout capacity; only full
  rejection-reserve saturation pauses input, delaying later cancellation and EOF observation.
- The server emits no JSON-RPC requests to clients.
- Request IDs preserve string-versus-integer kind and exact value.
- Ordinary calls may overlap; cache eviction globally fences earlier execution and cleanup, and
  later broker work waits for that eviction's execution and cleanup; neither fence waits for stdout.
- Execution completion releases broker resources and execution admission independently of delivery;
  pending output is bounded by byte budgets and retains no dedicated waiting thread.
- Observed EOF closes admission and starts backend teardown before joining execution; an unread
  response cannot hold backend resources alive.
- Queued evictions may be cancelled; started evictions retain a truthful terminal outcome.
- Terminal acceptance and exact ID retirement share the cancellation cutoff; late publishers and
  completions cannot affect another generation that reuses the same external request ID.
- Nested state locks flow `routing → request → output`; no physical output or broker cleanup runs
  under these locks, and detached workspace cleanup runs outside the MCP runtime mutex.
- JSON-RPC envelopes and current-method parameter objects reject undeclared fields; protocol
  extensions belong in `_meta` or a deliberately versioned schema change.

### Adding An MCP-Facing Operation

1. Add or reuse a `Beam.Lean.Operation` with a typed input, broker adapter, description, and closed
   schema.
2. Project it through `Beam.Mcp.Projection` and classify its Beam-managed effects in
   `ToolName.annotations`. Do not expose raw LSP or generic broker escape hatches.
3. Require the workspace descriptor in the generated schema; pass only the canonical private key to
   the broker.
4. Normalize agent-facing output in [Beam/Output.lean](../../Beam/Output.lean) and render plain text in
   [Beam/Mcp/Render.lean](../../Beam/Mcp/Render.lean). Keep errors typed until the transport edge.
5. Update projection, protocol, render, and real stdio coverage.

### Broker Protocol Envelopes

Broker `Request` values wrap a tagged `RequestPayload` in a small routing/correlation envelope. The
explicit codec keeps the daemon wire format flat: `op` selects the payload decoder, required fields
decode directly to non-optional fields, and unrelated fields are rejected.

Broker `Response` and `StreamMessage` values are tagged unions internally. `StreamMessage` owns
`clientRequestId` uniformly across progress, diagnostic, and terminal response variants; semantic
`Response` values do not own transport identity. Internal request and pending error channels carry
`ResponseFailure`, never the full response sum.

## Internal Broker Stream Contract

The daemon transport is a private implementation boundary. A completed delivery consists of zero or
more `fileProgress`, `diagnostic`, and `workspaceOutput` messages followed by one terminal `response`.
At most one terminal response is sent per request, and no request messages follow it. An uncertain
partial write requires abandoning the connection; connection closure does not establish operation
completion. The terminal response carries the latest progress observation available when constructed.

`workspaceOutput` carries a stdout/stderr source, 1–8192 UTF-8 bytes of text, and an `omittedBefore`
flag. One request shares a 256 KiB/256-record buffer across its Lake helpers. Normal completion seals
the buffer and preserves its tail before the terminal response; cancellation revokes publishers and
discards optional output.

[Beam/Broker/Output.lean](../../Beam/Broker/Output.lean) separates execution from delivery for TCP and
CLI requests: it keeps the latest pending `fileProgress` update (64 KiB budget) and reserves
16 MiB/64 records for required diagnostics. Only one consumer writes; helper pipe drains, request
cancellation, and execution cleanup never wait for physical output.

Each TCP connection has one receive owner (`Beam.Broker.Transport.Connection`, using 4096-byte
lookahead). After a timeout, interruption, or framing error, discard the connection.

## Protocol Revision Changes And Conformance Adapter

`Beam.Mcp.protocolVersion` is the preferred modern MCP revision, `Beam.Mcp.perRequestProtocolVersions`
is advertised by discovery and unsupported-version errors, and `Beam.Mcp.legacyProtocolVersion` is the
initialization-based compatibility revision. Do not add an initialization-only revision to the
per-request list.

The Streamable HTTP bridge under [tests/mcp_http_bridge.py](../../tests/mcp_http_bridge.py) is a thin
test/conformance adapter over the stdio executable, not a separate product transport.
