# AGENTS.md

Beam's priorities, invariants, and guardrails for anyone changing this repository, human or AI.
Keep personal or tool-specific workflow in user-level instruction files (such as
`~/.claude/CLAUDE.md` or `~/.codex/AGENTS.md`), not here.

Where to look next:

- documentation map and commit workflow: [CONTRIBUTING.md](CONTRIBUTING.md)
- code quality, test design, and review: [docs/QUALITY_AND_REVIEW.md](docs/QUALITY_AND_REVIEW.md)
- which test suite to run: [docs/TESTING.md](docs/TESTING.md)
- architecture and internal contracts: [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md)

## Priorities

Beam aims to be a simple tool that is easy to use, in a codebase that is easy to work in.

Never traded away:

- results are faithful to Lean; failures are visible, never replaced by a guess or a default
- each request is isolated (see [Execution Model](#execution-model))
- Beam never loses or corrupts user files

When goals conflict, prefer them in this order:

1. **Simple to use.** Keep the public surface small, with one obvious way to do each thing.
   Keep responses small and typed, and make each error say how to recover. Agents are the main
   users, so output size counts toward ease of use.
2. **Stable.** The same request gives the same answer, with no flakiness, hangs, or surprising
   leftover state.
3. **Simple to work on.** Keep total complexity low: one owner per rule, fast focused tests, and
   docs that say each thing once. Changes should be easy to make and to review.
4. **Fast.** Fix costs that are real, never at the expense of the above.

For example, do not add a public mode flag to make a request faster; let the backend choose.

## Public API Guardrails

The core public request should remain conceptually `runAt(pos, "lean text")`:

- no required public mode flag for command vs tactic execution
- backend selection is internal
- keep request and response structures small and typed
- use transport errors for invalid params, stale state, cancellation, and internal faults
- avoid exposing internal execution details unless a concrete client need forces it

Follow-up handle APIs exist, but they are pre-stable extensions around the basic request, not the
main story of the project.

## Execution Model

Each request should behave like an isolated sandbox:

- never mutate the document's real elaboration state
- never depend on side effects from a previous request
- never leak internal mutable state through the base API
- discard derived execution state unless the request explicitly stores a follow-up handle

## Cancellation Policy

Request cancellation is **soft (cooperative)** across Beam. Observe it at safe boundaries; do not
promise immediate interruption, rollback, or a universal completion deadline. An active effect may
need to settle before releasing resources or reporting cancellation.

- cancellation signalling or a cancelled response is not proof that a producer has stopped
- retain ownership and cleanup obligations until settlement is established
- respect each operation's commit boundary; cancellation cannot undo a committed effect
- do not terminate a healthy shared backend solely to make request cancellation immediate
- treat forced shutdown and genuine delivery failure separately from ordinary cancellation

More responsive cancellation is future work, not a current guarantee or a reason to weaken safety.
See the [current caller contract](docs/STATUS.md#soft-cancellation).

## Skill Boundaries

The `lean-beam` skill is Lean-only. Rocq integration belongs to the separate
[rocq-beam](https://github.com/ejgallego/rocq-beam) project; do not introduce a shared skill layer.

Keep `skills/lean-beam/SKILL.md` and MCP discovery text concise, moving optional workflow details
to `skills/lean-beam/references/` and shared MCP guidance to server instructions. Each tool
description must still make its effects and important limits clear on its own. Stay within the
budgets enforced by `tests/test-skill-budget.py` and `BeamTest.Broker.McpProjectionTest`.

The skill owns agent workflow, decisions, and stop conditions; `docs/` owns contracts. Link to the
owning doc instead of restating it, except for core edit-loop and recovery steps that an offline or
sandboxed agent must be able to follow standalone.

In agent-facing skill text, prefer exact commands, stop conditions, stdout/stderr behavior, and
known stale-state recovery paths. Do not describe planned MCP or CLI behavior as if it exists.

## Working Safely

- pick the focused suite for the change from [the suite table](docs/TESTING.md#choosing-a-suite)
  and run it before committing
- prefer the `lean-beam` wrapper over raw LSP when the task fits
- keep destructive cleanup scoped to owned temp or worktree paths; never run broad `rm -rf`
  against repo-local `.beam`, install caches, or user homes
- if a file is open in a live broker session, do not edit it out of band
- if Lean reports stale or rebuild trouble unexpectedly, stop and surface it explicitly
