# Contributing & Workflow

This repository is a personal prototype fork of `lean-beam` on `mcp-redesign`. Keep changes clean,
well-tested, and modular so proven improvements remain easy to maintain or port selectively.

## Workflow

- separate structural refactors from behavior changes so diffs stay easy to review
- run the focused suite for the change before committing (see
  [choosing a suite](docs/TESTING.md#choosing-a-suite))
- keep user-facing docs and `skills/lean-beam/` aligned with behavior when the workflow surface changes
- keep custom fork features isolated cleanly from core Lean/LSP shims where practical, to simplify
  pulling upstream Lean toolchain compatibility fixes
- do not treat the broker as a replacement for Lake

## Documentation

Docs should be readable without local worktree history or private review context. Prefer compact
prose, but do not compress several policies or failure modes into one abstract phrase.

Each topic has one owning document; link to it instead of restating it:

- product use and orientation: [README.md](README.md)
- first-time installation, toolchain selection, permissions, and MCP client registration:
  [docs/SETUP.md](docs/SETUP.md)
- day-to-day CLI usage manual: [docs/CLI.md](docs/CLI.md)
- upgrades, toolchain changes, `doctor`, session recovery, and pruning:
  [docs/MAINTENANCE.md](docs/MAINTENANCE.md)
- public scope, known limitations index, and direction: [docs/STATUS.md](docs/STATUS.md)
- MCP protocol, workspace descriptors, and envelopes: [docs/MCP.md](docs/MCP.md)
- per-tool MCP input/output reference: [docs/MCP_TOOLS.md](docs/MCP_TOOLS.md)
- MCP transport framing, output budgets, admission, and shutdown invariants:
  [docs/MCP_TRANSPORT_CONTRACT.md](docs/MCP_TRANSPORT_CONTRACT.md)
- sync, save, progress, diagnostics, readiness, and stale-version behavior (CLI and MCP):
  [docs/SYNC_AND_DIAGNOSTICS.md](docs/SYNC_AND_DIAGNOSTICS.md)
- exclusive close-save and checkpoint publication model:
  [docs/CLOSE_SAVE_MODEL.md](docs/CLOSE_SAVE_MODEL.md)
- compatibility targets: [docs/COMPATIBILITY.md](docs/COMPATIBILITY.md),
  [validated-lean-toolchains](validated-lean-toolchains), and
  [compatible-lean-release-lines](compatible-lean-release-lines)
- custom/local Lean builds and stage0 qualification:
  [docs/CUSTOM_TOOLCHAINS.md](docs/CUSTOM_TOOLCHAINS.md)
- release-builder commands, packaged layouts, and the installation record contract:
  [docs/TOOLCHAIN_BUNDLING.md](docs/TOOLCHAIN_BUNDLING.md)
- feedback report format and confidential workspace handling:
  [docs/FEEDBACK.md](docs/FEEDBACK.md)
- profiling and output-contract follow-up notes: [docs/PROFILING_FOLLOWUPS.md](docs/PROFILING_FOLLOWUPS.md) and [docs/OUTPUT_CONTRACT_FOLLOWUPS.md](docs/OUTPUT_CONTRACT_FOLLOWUPS.md)
- the installed agent workflow: [skills/lean-beam/SKILL.md](skills/lean-beam/SKILL.md)
- product priorities, invariants, and guardrails for changes: [AGENTS.md](AGENTS.md)
- code quality, test design, and review: [docs/QUALITY_AND_REVIEW.md](docs/QUALITY_AND_REVIEW.md)
- test suites, fixtures, and CI: [docs/TESTING.md](docs/TESTING.md)
- architecture map, cross-cutting invariants, and active Lean/Lake shims:
  [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md)
- internal subsystem contracts: [docs/internals/BROKER.md](docs/internals/BROKER.md),
  [docs/internals/WRAPPER_SESSION.md](docs/internals/WRAPPER_SESSION.md), and
  [docs/internals/MCP_INTERNALS.md](docs/internals/MCP_INTERNALS.md)
- documentation map and commit conventions: this document

Guidelines:

- put one decision, expectation, or limitation in each sentence
- define Beam-specific terms before using them as shorthand
- make testing claims concrete by naming the command, scenario, fixture, or failure code
- separate what exists now from what is intentionally unsupported, planned, or a safe follow-up
- use examples when documenting a subtle policy, failure mode, or recovery path
- describe contracts and how to choose between options; keep per-case test inventories in test
  docstrings or `tests/lsp-coverage/`
- update the section that owns a topic instead of appending a paragraph for each change
- link to the owning doc instead of restating a contract, including between user-facing docs and
  internals
- record removed behavior in `CHANGELOG.md`, not as "X was removed" prose in docs

## Commits

Use `<type>: <subject>` with an optional body explaining motivation and tradeoffs:

- Supported `<type>` values: `feat`, `fix`, `doc`, `style`, `refactor`, `test`, `chore`, `perf`
- Imperative, present tense, lowercase start, no trailing period
- Avoid mixing unrelated changes into one commit when the diff can be split cleanly
