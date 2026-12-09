# AGENTS.md

Priorities, invariants, and working rules for this repository — a **personal prototype fork** of
`lean-beam` (`mcp-redesign`), not intended for public use. Keep personal or tool-specific workflow
in user-level instruction files (such as `~/.claude/CLAUDE.md` or `~/.codex/AGENTS.md`), not here.

Where to look next:

- documentation map and doc rules: [docs/INDEX.md](docs/INDEX.md)
- code quality, test design, and review: [docs/QUALITY_AND_REVIEW.md](docs/QUALITY_AND_REVIEW.md)
- architecture and internal contracts: [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md)
- test suites and fixtures: [docs/TESTING.md](docs/TESTING.md)

## Core Priorities

**Non-negotiables (never traded away):**

- **Faithful to Lean.** Never guess, silently substitute defaults, or hide failures. Every report
  must reflect what Lean, Lake, or LSP actually established.
- **Isolated and safe.** Speculative requests stay isolated (see
  [Execution Model](#execution-model)), Beam never loses or corrupts user files, and cancellation
  stays cooperative (see [Cancellation Policy](#cancellation-policy)).

**When goals conflict, prefer them in this order:**

1. **Effective for agent Lean workflows.** Optimize for what real AI-assisted Lean work actually
   needs: direct capabilities, compact token-conscious outputs, and errors that say how to recover.
   Redesign or break APIs freely when a cleaner shape removes friction; do not preserve backwards
   compatibility for its own sake.
2. **Trustworthy.** Same request, same answer; honest failure boundaries; no silent skips, leaked
   state, or manufactured signals. If a guarantee cannot be established, fail visibly or narrow the
   claim.
3. **Minimal without loss.** Keep the irreducible core and cut the chaff: one owner per rule, one
   clear path, and a minimum error surface (no redundant knobs, duplicate abstractions, or repeated
   facts). Prefer a clean structural simplification over a small patch that leaves accidental
   complexity behind.
4. **Fast to run and iterate on.** Fix real latency and inner-loop friction (builds, tests, Lean
   round-trips) without weakening the above.

**Explicit non-goals (intentionally left out):**

- Public-release stability, backwards compatibility, or upstream PR constraints.
- Third-party npm/Node conformance suites.
- Speculative configuration knobs or features that do not serve a concrete workflow need.

**Cross-platform direction:** Target Linux, macOS, and Windows cleanly — keep shipped product
binaries and installation in compiled Lean (zero Python/Bash/CMake runtime requirements), and keep
dev, test, lint, and CI orchestration in pure cross-platform Python under `uv`.

## How To Work

1. **Start from user need and domains.** Identify who the work is for, what they need, and which
   domains it touches (systems engineering, Lean/LSP, testing, interface design, writing).
2. **Define constraints, verify premises, and state omissions before editing.** For each domain,
   decide what good looks like, verify structural premises of the plan (actual I/O boundaries,
   callers, code shape) with a quick grep or probe, and write down concrete constraints — limits or
   prohibitions, never extra features — plus what you are intentionally leaving out to keep the
   plan minimal.
3. **Share the plan and delegate cleanly.** Share the plan, tool choices, constraints, and
   intentional omissions with the user, and pass them along with the user need, scope/severity cap,
   and relevant pre-handoff checks to any subagents. Prefer diff-scoped or just-in-time single-slice
   audits over broad repo-wide inventories.
4. **Pause at mid-work review gates** to confirm the direction still serves the user need and
   sticks to the stated constraints.

For code, testing, and review craft (including raw-input verification, minimum error surface, and
tool choice), see [docs/QUALITY_AND_REVIEW.md](docs/QUALITY_AND_REVIEW.md).

## Technical Invariants

### Execution Model

Each speculative request behaves like an isolated sandbox:

- never mutate the document's real elaboration state
- never depend on side effects from a previous request
- never leak internal mutable state through the base API
- discard derived execution state unless the request explicitly stores a follow-up handle

### Cancellation Policy

Request cancellation is **soft (cooperative)** across Beam. Observe it at safe boundaries; do not
promise immediate interruption, rollback, or a universal completion deadline.

- cancellation signalling or a cancelled response is not proof that a producer has stopped
- retain ownership and cleanup obligations until settlement is established
- respect each operation's commit boundary; cancellation cannot undo a committed effect
- do not terminate a healthy shared backend solely to make request cancellation immediate
- treat forced shutdown and genuine delivery failure separately from ordinary cancellation

See the [current caller contract](docs/STATUS.md#soft-cancellation).

### Skill Boundaries

Keep `skills/lean-beam/SKILL.md` and MCP discovery text concise, moving optional workflow details
to `skills/lean-beam/references/` and shared MCP guidance to server instructions. Each tool
description must still make its effects and important limits clear on its own. Stay within the
budgets enforced by `tests/py/test_skill_budget.py` and `BeamTest.Mcp.DiscoveryTest`.

The skill owns agent workflow, decisions, and stop conditions; `docs/` owns contracts. Link to the
owning doc instead of restating it, except for core edit-loop and recovery steps that an offline or
sandboxed agent must follow standalone. Never describe planned MCP or CLI behavior as if it exists.

## Working Safely

- Run the focused suite and every real enclosing caller a shared change reaches before finishing:
  - Unit & static guards (Lean pure, Python unit, daemon-safety, task-priority): `uv run beam-test unit`
    (do not run bare `pytest` against legacy `tests/test-*.py` scripts)
  - Multi-language lint (auto-fix/format Python, then check Python, Shell, Markdown & Lean guards):
    `uv run lint` (or read-only `uv run lint --check` / `uv run beam-test lint`)
  - Skill budget: `uv run beam-test unit -k skill_budget`
  - Full/focused Lean & integration suites: see [choosing a suite](docs/TESTING.md#choosing-a-suite)
- Keep private audits, proposals, and refactoring plans in gitignored `review/` rather than
  polluting tracked docs (see `review/README.md` for active vs. archived layout).
- Keep custom fork features cleanly separated from core Lean/LSP shims where practical, to simplify
  pulling upstream Lean toolchain compatibility fixes.
- Do not treat the broker as a replacement for Lake.
- Keep destructive cleanup scoped to owned temp or worktree paths; never run broad `rm -rf`
  against repo-local `.beam`, install caches, or user homes.
- If a file is open in a live broker session, do not edit it out of band.
- If Lean reports stale or rebuild trouble unexpectedly, stop and surface it explicitly.
