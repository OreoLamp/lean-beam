# Output contract follow-ups

These are planned investigations and changes, not guarantees of the current API. The shared
presentation work in [#373](https://github.com/leanprover/lean-beam/pull/373) establishes consistent
public results and recovery data. Keep the following work independently reviewable rather than
expanding that PR into a broker or resource-lifetime redesign.

## Integration before final qualification

- [ ] Rebase onto the landed [#365](https://github.com/leanprover/lean-beam/pull/365) and reconcile
  session-control error data. Public fields must be `remedy_command`, `recovery_command`,
  `recovery_precondition`, `installation_root`, `current_installation_root`, and `session_dir`;
  `generation`, `root`, `detail`, and `diagnostics` retain their names. Preserve the separate status
  remedy and conditional generation-specific recovery command exactly. Update the CLI error and
  installed daemon-session tests (`tests/py/test_installed_daemon_sessions.py`), SETUP/STATUS, and skill workflow guidance together. Qualify the integrated
  head; projection-only fixtures do not replace those real session-control tests.
- [ ] Rebase onto the landed [#368](https://github.com/leanprover/lean-beam/pull/368), cover its
  `saveImportsChanged` producer in the exhaustive broker-error fixtures, and update its public
  recovery assertions to `changed_imports`, `unresolved_imports`, and `recovery_plan`.

## Architecture, in priority order

- [ ] **Carry typed error data from producers to public projection.** Give `BrokerFailure` a tagged
  error-data type, including session-control recovery data at its owning boundary. Use one total
  public projection match over those variants, so new variants require handling at compile time.
  Eliminate JSON decoding used to rediscover which producer created the payload. Keep genuinely
  opaque backend evidence explicit, preserve original receipts, and retain schema-drift tests at
  external JSON boundaries. This is the first typing follow-up: the current code/key/reason
  classification and representative fixtures cannot provide the compiler guarantee of typed data.

- [ ] **Give stats and open-document payloads one typed schema owner.** Share result types between
  broker producers and public projection. Decode JSON at transport boundaries; remove redundant
  producer encoding and presentation decoding where the call is already typed. Preserve explicit
  global/workspace scope and test complete CLI/MCP results for both scopes. Completion means schema
  changes no longer require parallel field lists in producers and presentation code.
- [ ] **Make invalid output-operation combinations unrepresentable.** Replace combinations such
  as `.broker .stats`, which require a runtime rejection, with constructors that carry the correct
  result family and scope. Preserve all supported operations without adding public mode flags or
  inferring scope from payload shape. Completion means invalid combinations fail at construction
  rather than becoming `invalidResult` at presentation time.
- [ ] **Give speculative diagnostics explicit location provenance.** Establish which locations
  Lean can supply for document text and speculative input, then define a small typed representation
  that distinguishes those origins. Test multiline snippets and nested tactics. Record the exact
  upstream Lean dependency for unavailable information; never manufacture document ranges from
  snippet-relative offsets. Ship useful unpatched behavior separately from upstream-dependent work.
- [ ] **Measure agent-visible noise before changing MCP representations.** Capture what supported
  clients actually show from `content` and `structuredContent`, including errors, proof states and
  large diagnostic results. Report serialized bytes separately from rendered text and measured
  token exposure. Evaluate redundant workspace context and MCP output schemas against those
  measurements. In particular, evaluate `todo` items that repeat message, range and severity inside
  an embedded LSP diagnostic: retain genuinely additional LSP information without duplicate text or
  ambiguous severity encodings. Preserve supported protocol behavior and one result schema across compact/pretty
  output; do not add format modes without a concrete client need.

## Resource ownership

- [ ] **Review stream, publisher, task and retained-handle lifetimes.** Identify concrete duplicated
  cleanup or lifetime defects before introducing callback-scoped/RAII-style helpers. Preserve
  cancellation, cleanup-failure precedence, committed receipts, handle invalidation, and the rule
  that a partial stdout write must not trigger a second response. Keep the pure output projector
  free of resource-management abstractions. Completion is a targeted fix with fault-path tests,
  or a documented finding that the existing ownership scopes are sufficient.

## Agent recovery and usability

- [ ] **Use Beam-only stale-dependency recovery while documents are open.** Reconcile
  `syncBarrierIncomplete` recovery plans and human messages with #368's external-build boundary.
  Replace the `lake build` suggestion with tested save/refresh steps and a clear stop condition
  when upstream errors must be fixed. Keep structured plans and prose consistent. Remove the raw
  `fileProgress=...` fragment from human messages or use the public `document_progress` spelling.

- [ ] **Expose requested diagnostic replay consistently on CLI and MCP.** Evaluate a CLI equivalent
  of MCP's `diagnostics_in_result`. Distinguish an omitted replay from a requested empty array,
  preserve bounded output, and define stdout/stderr behavior before adding the option.
- [ ] **Give stale handles an actionable recovery hint.** A bare `contentModified`/“File changed.”
  should identify the required sync and fresh `run-at-handle` step without implying the old
  speculative state can be recovered. Test edit, close/reopen and session-restart invalidation.
- [ ] **Make recovery commands portable.** Coordinate structured command/argument representations
  with [#371](https://github.com/leanprover/lean-beam/issues/371), which tracks Windows-shell remedies.
  Keep the current `recovery_plan` command-string contract until a separately reviewed replacement
  defines execution and display semantics for all supported shells; do not introduce legacy aliases.

For each item, record its owner, issue/PR and acceptance evidence when work starts. Qualification of
#373 remains separate: review the final diff, freeze its head, run projection/writer tests and Fast
and defensive Slow, repeat real CLI/MCP proof and handle probes, and require hosted checks for that
exact head before recommending merge.
