# Code quality, testing, and review guidelines

Aim for minimalism without loss: keep the irreducible core, cut the chaff, and build the simplest
system that behaves faithfully and performs well. Judge complexity across the whole system, not
only across an individual diff: small local additions accumulate into structural complexity over
time.

This document owns code, test, and review craft. Fork priorities, invariants, and working rules
live in [AGENTS.md](../AGENTS.md); the documentation map and doc rules live in
[INDEX.md](INDEX.md).

## Counting complexity

Count what a reader or maintainer must hold in mind, weighted by how many places pay for it. That
includes what callers must know, what components must coordinate, and what future changes will
have to touch:

- states the types allow but that must never occur;
- rules with more than one owner, which must be changed together;
- calls that work only in a particular order the interface does not enforce;
- interface surface: parameters, modes, flags, exported fields, and their interactions;
- conversions between representations, and the distinctions each could lose;
- special cases, fallbacks, and dead compatibility paths.

Every extra knob, exported field, or repeated number is an error surface that can break, go stale,
or contradict another layer. A small increase in one component that removes a larger amount from
several others is usually a good change. Moving complexity out of one component into several
others, or growing another component by more than the first shrinks, is usually a bad one.

Two trade-offs come up often:

- **Public interfaces weigh more than internals.** Interface complexity is paid by every caller
  and agent, so simplifying a tool or CLI interface usually justifies some internal cost — though
  not unlimited cost.
- **Prefer lower total complexity over small diffs.** A targeted patch that leaves accidental
  complexity in place is often worse than a broader refactor; do not reject a cleaner design
  purely for its diff size. Before changing structure, make sure tests cover the behavior the
  refactor must preserve. Do not polish assertions or helpers in place inside a file already marked
  for retirement.

## Writing code

- **Verify raw inputs and upstream semantics first.** Before building on a Lean, Lake, LSP, OS, or
  test-harness API or log stream, check what it was actually designed to record, how its pipeline
  transforms or filters signals (sampling windows, timeouts, caps, truncation, quality flags), and
  where using it outside its contract will manufacture artifacts or blind spots.
- **Give each responsibility one owner.** Each type and function should have one coherent
  responsibility. Put decisions and invariants where the information needed to enforce them
  already lives. Callers should not repeat defaults, validation, or policy. Neither splitting nor
  combining is the default: judge both by the obligations they create elsewhere. A module can hide
  complex work behind a simple interface without exposing each internal step.
- **Keep ownership visible where it lives.** When a responsibility moves, state the new boundary
  in the owning module's top comment (and in an existing architecture doc if one already covers
  that boundary), remove the old implementation and redundant checks in the same change when
  feasible, and note any deferred cleanup in the relevant `review/` plan.
- **Design interfaces for minimum error surface.** Offer one clear path for each task. Use a
  default for an omitted optional input only when its meaning is documented and unambiguous.
  Require an explicit choice when the caller needs to decide. Avoid flags whose meaning depends on
  other flags. Keep shims only for targets named in [COMPATIBILITY.md](COMPATIBILITY.md).
- **Use the right tool for the job.** Pick the data structure, compiler/solver check, system
  primitive, or harness boundary that fits the problem natively rather than layering workarounds on
  the wrong abstraction.
- **Keep decisions pure and push I/O outward.** Read external inputs where they enter the system.
  Pass the relevant values to pure logic and return typed decisions or results. A fact that only
  the I/O code can observe, such as which file operation failed, belongs with that code. Code that
  must act on a fresh observation, such as rechecking a document version immediately before
  committing, stays with the owner of the effect. Do not introduce an intermediate object or layer
  just to move a small amount of code out of an I/O function.
- **Represent valid states directly, with the simplest type that does it.** Use variants with the
  fields each case requires. Store a fact once when other fields can be derived from it. Exclude
  the invalid states that matter, and stop there: an encoding that costs every caller more than the
  states it rules out is a net loss. In Lean, prefer plain inductives and structures over proof
  fields unless a proof removes real checking elsewhere.
- **Avoid `!` and `panic!` in Lean unless a local invariant guarantees safety.** Compiled Lean code
  that panics prints a message and continues with `default` unless `LEAN_ABORT_ON_PANIC` is set, so
  a violated invariant produces a wrong value instead of a crash. Prefer indexing with a proof, an
  `Option` or `Except` result with an explicit error, or a total function. When `!` is justified,
  state the invariant that makes it safe.
- **Validate at the boundary, then trust the value.** Validate raw input where it enters and pass
  the resulting typed value onward. Internal consumers should not check the same invariant again.
  Recheck facts that can change after validation when correctness depends on their current value.
- **Fail visibly; do not substitute silent defaults.** Return a typed error for missing required
  data or malformed data — whether from external inputs, backend responses, or internal
  conversions — including when an invalid optional value would otherwise fall back to a default.
  Follow the interface contract for whether to reject or ignore unknown fields. Catch only the
  failures the code can handle or report meaningfully.
- **Make error messages actionable.** Agents act on the message text. Name the input or state
  involved, what is wrong with it, and how to recover.
- **Keep data paths direct.** Convert only when a boundary requires a different representation.
  Keep data and errors typed while code still needs their meaning, and serialize or render at the
  edge. Do not stringify typed errors or responses and parse them back to recover control flow.
  Check that each conversion preserves the distinctions the next consumer needs.
- **Make resource and state ownership explicit.** Every spawned process, temporary file, lock, or
  reservation should have one clear owner responsible for cleanup on success, error, and
  cancellation. Open the cleanup scope before setup so partial setup cannot leak, and report
  cleanup failures alongside the primary failure rather than replacing it. Under the
  [cancellation policy](../AGENTS.md#cancellation-policy), keep resources the producer may still
  use until it settles, or hand them to an owner who can observe settlement. Define when an effect
  commits and document what remains committed if cleanup fails afterward. Never hold a shared lock
  across blocking work or callbacks; take what the work needs under the lock, release it, then do
  the work.
- **Deduplicate rules, not resemblance.** Extract a helper when it gives one rule a single owner.
  Leave code alone that only looks similar: if the copies would not change together, merging them
  couples unrelated decisions.
- **Comment what the code cannot say.** State invariants, ownership, reasons for a non-obvious
  choice, and contracts the types do not express. Do not restate what the code does. Update a
  comment in the same change as the code it describes.
- **Optimize where the cost is real.** Address clear bottlenecks without measuring first — such as
  quadratic growth on user-sized inputs (e.g. repeated `List` appends in a loop), unnecessary I/O
  or subprocess spawns on a hot path, or full scans per request. Do not optimize costs that are
  obviously negligible. Measure only when the answer is unclear. Output size is a real cost for MCP
  clients, because they pay for it in tokens.

## Writing tests

- **Give each case one observable contract.** Several assertions are appropriate when they are
  needed to establish that contract. Give each behavior a single test owner at its level of
  abstraction. Setup may exercise another behavior, and a higher level may rely on it to prove
  that the pieces compose.
- **Run each case at the cheapest level that can observe it.** Test pure rules and boundary
  parsing directly, without starting a Lean backend. Test adapters for translation, routing, and
  error propagation. Test stateful components for transitions, isolation, and lifetimes. At the
  highest level, exercise realistic sequences of tool calls through the actual entry point and
  check the outcome of the workflow. Keep lower-level case matrices with their owners.
- **Prioritize logic bugs and fallible boundaries.** Identify a plausible implementation mistake
  each case would catch. Cover accepted and rejected input classes, defaults, boundary values,
  and meaningful field interactions at the parser. For open-ended input, cover the distinct rules
  and failure modes. A total Lean function can still return the wrong answer, so test its
  semantics when they can be wrong. Skip tests for failure modes its types already exclude.
- **Declare inputs and expected outcomes.** Use named cases, small fixtures, or expected event
  traces. Keep setup, execution, waiting, and cleanup in the harness. Take the expected result
  from a reviewed literal or fixture, a specification, or an independent trusted source. A second
  entry point that shares the implementation can check agreement, but it cannot establish that
  the shared result is correct. Avoid assertions that follow from fixture construction alone.
- **Keep cases independent.** A case must not depend on another case's order, output, or leftover
  state. Isolate the mutable state that can affect each case. Share infrastructure when relevant
  state is partitioned between cases or reliably reset before reuse. Give a case its own
  workspace, session, or process when it needs that boundary for isolation.
- **Verify regression and non-trivial tests actually catch failures.** When fixing a bug or
  changing subtle behavior, add the regression test first and see it fail on the old code. For
  other non-trivial tests where a vacuous pass is plausible, probe production code directly (not
  copy-paste stand-ins), isolate each conditional branch fault on its own, include a fault outside
  the rows just touched, and confirm the specific owning assertion fails; a pass observed earlier
  or through a neighboring suite does not validate it. When a fixture changes setup, re-derive
  which code path the case actually exercises instead of assuming the old assertion still hits it.
- **Control the environment and test execution.** Declare which environment values construction
  and execution need, including values that must be absent. Use explicit child environments and
  test-owned workspaces, configuration, and output paths. Observe isolation claims directly (temp
  roots before and after) rather than inferring them from exit status. A case about an environment
  setting should deliberately vary that setting. Verify tier placement empirically with
  non-required prerequisites disabled (for example, `unshare -rn` for loopback-free suites), and
  check that the runner executes each case in every configuration it is claimed for, including warm
  builds.
- **Make failures visible and deterministic.** Check that assertion settings cannot silently
  disable checks, and that subprocess errors and exit status reach the test result. Order
  concurrent cases with observable events, not sleeps, end waits at their cause (EOF, reader error,
  or disposal) rather than only at their deadline, and bound failures with timeouts.
- **Treat test helpers as code, and keep them thin.** Share a helper instead of copying it into
  each test, keep scenario hooks out of transport helpers, report totals and omitted counts on
  bounded diagnostic buffers (printing effective settings, not ambient ones), and test any helper
  whose mistakes would hide failures (such as a response collector or watchdog). Do not copy a
  production formatter or rebuild a whole output format in a helper — that duplicates the contract
  and can mask format bugs; parsing only the fields an assertion needs against the documented
  format is fine, provided the copied grammar is pinned with literal samples and fails loudly on
  malformed lines claiming a known kind.
- **Preserve coverage when removing tests.** Inventory every reachable caller (and fixture-binary
  mode) before modifying or deleting a shared helper or test driver. If a contract still needs
  coverage, map it to a registered case ID at its original assertion strength (exact messages and
  literals, not weakened substrings) and confirm the runner executes it. A tautology, a retired
  contract, or a check made redundant by a type invariant can be removed without a replacement.
- **Automate recurring mechanical checks.** For example, give the harness deliberately conflicting
  environment values and check what settings actually reach the child process. Keep that check in
  one place. Use review for questions that need judgment, such as whether a test would catch a
  plausible logic bug.
- **Keep documented examples faithful.** Generate illustrative examples from the implementation
  or check them against actual output to prevent drift. When an example defines expected behavior,
  establish the expected result independently and compare the implementation against it.

### Repository risk checklist

Beam's recurring failure modes. Cover the ones a change touches:

- position selection at boundaries, including whitespace, comments, and 1-based vs 0-based edges;
- choice between a proof basis and a command basis;
- nested tactic blocks;
- stale snapshots, auto-refresh boundaries, and files changed on disk;
- state leaking between requests, which must behave as isolated probes;
- cooperative cancellation during active work and around commit, including which resources the
  producer still holds after a cancelled response;
- handle invalidation, when handle behavior is touched;
- output changes, which must be checked together across CLI JSON, MCP text, tool descriptions,
  and documented examples;
- public CLI error wording and exit status: pair a cheap parser-level check with the focused
  wrapper test, and run it after the final error assertion is written;
- host environment differences: shell startup files such as `BASH_ENV`, Git env overrides,
  inherited paths, toolchain packaging, and ad-hoc skips that hide a check on some hosts.

## Reviewing a change

Scale review depth to the risk and size of the change; a small local fix does not need every step
below. Mid-work review gates on multi-step or delegated work belong to the
[workflow](../AGENTS.md#how-to-work).

1. **Establish the intended behavior and inspect the surrounding area.** Identify what the change
   is meant to do, what callers rely on, and what snapshot you are reviewing. Read far enough
   beyond the touched lines to see the owners, consumers, tests, and any accumulated complexity or
   split responsibilities the change sits inside.
2. **Trace full paths through the code.** Follow representative inputs from entry through
   decoding, decision, effects, and output — both successful and failing cases. Ask where each
   default, invariant, error, and cleanup obligation is owned. Check callers for contracts that
   only work because they repeat a rule or call things in a hidden order.
3. **Challenge what the types and conversions permit.** Try missing fields, unexpected values,
   related fields that disagree, and values on either side of a boundary. Follow meaningful
   distinctions through each conversion and output format. Check changed public behavior against
   its schema, tool description, and documented examples.
4. **Check variations easy to miss while authoring.** Walk partial failure, stale state, retry,
   cancellation, and overlapping calls as applicable. Identify when an effect commits and who owns
   resources through cleanup. For tooling and tests, check unset, empty, and overridden environment
   variables, and warm vs. cold builds. Use the repository risk checklist for touched areas.
5. **Audit coverage by contract.** For each significant risk, identify the lowest level that can
   catch it and any higher level needed to prove composition. Probe a suspected gap before adding
   coverage — a gap is a hypothesis until a fault slips past existing checks. Verify the expected
   result is independent and the test fails when the likely mistake is introduced. Confirm the
   runner actually executes the case and reports failures.
6. **Look for concrete simplifications.** Identify unused paths, repeated decisions, avoidable
   conversions, and interfaces that export internal complexity. State which work a simplification
   removes and which behavior must be preserved. Record independent pre-existing complexity as a
   follow-up in `review/` unless the change actively compounds it.
7. **Generalize from the instance to the class.** When you find a broken instance, identify the
   rule it breaks, check wherever that rule is implemented, and ask whether one owner, a stronger
   type, or a better test can prevent the whole class.

### Reporting findings

Give each finding a disposition based on consequence, affected paths, and available evidence:

- **Blocking.** Resolve before landing when a defect, design risk, or unanswered question makes
  the change unsafe (wrong results, lost caller information, unsafe state transitions, or hidden
  test failures). Explain the consequence.
- **Should fix.** Fix or record an explicit reason to defer when the issue has a meaningful
  consequence.
- **Optional.** Low-impact improvements and style preferences.

Use **Question** alongside the disposition when intent or evidence is unclear, and state what
would resolve it. For Blocking and Should fix findings, give the source location, triggering
condition, consequence, and a concrete correction, and distinguish reproduced evidence from
code-inspection inferences.
