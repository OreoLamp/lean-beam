# Documentation Index

Single map of tracked documentation in this fork. Every file under `docs/` must appear here
(checked by [check-markdown-links.sh](../scripts/check-markdown-links.sh)).

## Documentation

Each topic has one owning document; link to it instead of restating it:

- product overview and fork notice: [README.md](../README.md)
- fork priorities, invariants, and agent workflow: [AGENTS.md](../AGENTS.md)
- code quality, test design, and review: [QUALITY_AND_REVIEW.md](QUALITY_AND_REVIEW.md)
- first-time installation, toolchain selection, permissions, and MCP client registration:
  [SETUP.md](SETUP.md)
- day-to-day CLI usage manual: [CLI.md](CLI.md)
- upgrades, toolchain changes, `doctor`, session recovery, and pruning:
  [MAINTENANCE.md](MAINTENANCE.md)
- public scope, known limitations index, and direction: [STATUS.md](STATUS.md)
- MCP protocol, workspace descriptors, and envelopes: [MCP.md](MCP.md)
- per-tool MCP input/output reference: [MCP_TOOLS.md](MCP_TOOLS.md)
- MCP transport framing, output budgets, admission, and shutdown invariants:
  [MCP_TRANSPORT_CONTRACT.md](MCP_TRANSPORT_CONTRACT.md)
- sync, save, progress, diagnostics, readiness, and stale-version behavior (CLI and MCP):
  [SYNC_AND_DIAGNOSTICS.md](SYNC_AND_DIAGNOSTICS.md)
- exclusive close-save and checkpoint publication model:
  [CLOSE_SAVE_MODEL.md](CLOSE_SAVE_MODEL.md)
- compatibility targets: [COMPATIBILITY.md](COMPATIBILITY.md),
  [validated-lean-toolchains](../validated-lean-toolchains), and
  [compatible-lean-release-lines](../compatible-lean-release-lines)
- custom/local Lean builds and stage0 qualification: [CUSTOM_TOOLCHAINS.md](CUSTOM_TOOLCHAINS.md)
- release-builder commands, packaged layouts, and the installation record contract:
  [TOOLCHAIN_BUNDLING.md](TOOLCHAIN_BUNDLING.md)
- feedback report format and confidential workspace handling: [FEEDBACK.md](FEEDBACK.md)
- profiling and output-contract follow-up notes: [PROFILING_FOLLOWUPS.md](PROFILING_FOLLOWUPS.md)
  and [OUTPUT_CONTRACT_FOLLOWUPS.md](OUTPUT_CONTRACT_FOLLOWUPS.md)
- the installed agent workflow: [skills/lean-beam/SKILL.md](../skills/lean-beam/SKILL.md)
- test suites, fixtures, and CI: [TESTING.md](TESTING.md)
- architecture map, cross-cutting invariants, and active Lean/Lake shims:
  [DEVELOPMENT.md](DEVELOPMENT.md)
- internal subsystem contracts: [internals/BROKER.md](internals/BROKER.md),
  [internals/WRAPPER_SESSION.md](internals/WRAPPER_SESSION.md), and
  [internals/MCP_INTERNALS.md](internals/MCP_INTERNALS.md)
- documentation map and writing rules: this document ([INDEX.md](INDEX.md))

## Documentation Guidelines

- Docs should be readable without local worktree history or private `review/` notes.
- State each load-bearing fact once in its owning doc and link to it elsewhere; every repeated
  number, flag, or policy is a surface that can drift.
- Put one decision, expectation, or limitation in each sentence; prefer compact prose without
  compressing distinct failure modes into one vague phrase.
- Make testing claims concrete by naming the exact command, scenario, fixture, or failure code.
- Separate what exists now from what is intentionally unsupported or planned; never document
  unimplemented commands or flags as if they exist.
- Update the section that owns a topic instead of appending a new paragraph for each change.
- Keep per-case test inventories in test docstrings or `tests/lsp-coverage/`, not in prose docs.
- Record removed behavior in [CHANGELOG.md](../CHANGELOG.md), not as "X was removed" prose.

## Commit Format

Use `<type>: <subject>` with an optional body explaining motivation and tradeoffs:

- Supported `<type>` values: `feat`, `fix`, `doc`, `style`, `refactor`, `test`, `chore`, `perf`
- Imperative, present tense, lowercase start, no trailing period
- Separate structural refactors from behavior changes so diffs stay easy to review
