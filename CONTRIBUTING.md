# Contributing

This repository is public but still pre-stable. Favor conservative, well-tested changes over feature
sprawl.

## Workflow

- branch from the latest `main` of
  [leanprover/lean-beam](https://github.com/leanprover/lean-beam); keep each branch short and
  single-purpose
- separate structural refactors from behavior changes so each PR stays easy to review and rebase
- start with an issue or early draft PR before multi-day work on a widely shared module
- before starting, and again before opening or rebasing a PR, you can run
  `python3 scripts/check-upstream-overlap.py [paths]` to see drift and file overlap with active
  upstream PRs and issues; add `--fetch` to include PRs from forks
- do not merge one unmerged feature branch into another: PRs are squash-merged, so the merged
  commits disappear and the second branch then conflicts with its own changes; if you must stack,
  keep commits linear and rebase onto `main` with `git rebase --onto` after the base PR merges
- run the focused suite for the change before opening a PR (see
  [choosing a suite](docs/TESTING.md#choosing-a-suite))
- keep user-facing docs aligned with behavior when the workflow surface changes
- do not treat the broker as a replacement for Lake; when behavior gets too build-system-specific,
  say so explicitly in the PR

## Documentation

Public docs should be readable without local worktree history or private review context. Prefer
compact prose, but do not compress several policies or failure modes into one abstract phrase.

Each topic has one owning document; link to it instead of restating it:

- product use and orientation: [README.md](README.md)
- user setup, supported toolchains, first CLI use, MCP setup, installer locations, and offline notes:
  [docs/SETUP.md](docs/SETUP.md)
- public beta scope, limitations, and direction: [docs/STATUS.md](docs/STATUS.md)
- exact MCP implementation, protocol, tool-list, and conformance notes: [docs/MCP.md](docs/MCP.md)
- per-tool MCP input/output reference: [docs/MCP_TOOLS.md](docs/MCP_TOOLS.md)
- MCP transport framing, output budgets, admission, and shutdown invariants:
  [docs/MCP_TRANSPORT_CONTRACT.md](docs/MCP_TRANSPORT_CONTRACT.md)
- exact sync, save, progress, diagnostics, readiness, and stale-version behavior:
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
- architecture, internal contracts, and optional maintainer tooling:
  [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md)
- branching, commits, changelog, and PRs: this document

Guidelines:

- put one decision, expectation, or limitation in each sentence
- define Beam-specific terms before using them as shorthand
- make testing claims concrete by naming the command, CI job, scenario, fixture, or failure code
- separate what exists now from what is intentionally unsupported, planned, or a safe follow-up
- use examples when documenting a subtle policy, failure mode, or recovery path
- describe contracts and how to choose between options; keep per-case test inventories in test
  docstrings or `tests/lsp-coverage/`
- update the section that owns a topic instead of appending a paragraph for each change
- link to the owning doc instead of restating a contract, including between user-facing docs and
  internals
- record removed behavior in `CHANGELOG.md`, not as "X was removed" prose in docs

## Commits

Follow Lean upstream's commit-message shape:

```text
<type>: <subject>

<body>
```

Supported `<type>` values:

- `feat`
- `fix`
- `doc`
- `style`
- `refactor`
- `test`
- `chore`
- `perf`

Guidelines:

- use imperative, present tense
- do not capitalize the first letter in the subject
- do not end the subject with a period
- keep the first line concise and behavior-oriented
- mention the user-visible behavior or subsystem being changed
- use the body to explain motivation and contrast with previous behavior when that context matters
- avoid mixing unrelated changes into one commit when the diff can be split cleanly

Examples:

- `fix: improve refresh and stale dependency recovery`
- `fix: improve save readiness reporting`
- `doc: split human-facing README from contributor workflow guidance`

This repository does not yet enforce Lean's `changelog-*` label process.

## Changelog Entries

Add user-facing changes under the appropriate subsection of `CHANGELOG.md`'s `Unreleased` section
once a PR is ready to merge (skipping `CHANGELOG.md` on early drafts avoids needless merge
conflicts across concurrent PRs). Keep each entry outcome-oriented and end it with the pull
request number and primary author's GitHub handle in this form:

```markdown
- Describe the user-visible outcome
  ([#216](https://github.com/leanprover/lean-beam/pull/216), @ejgallego).
```

Use the pull request author unless the contributors agree that another primary author is more
accurate. Related changes from one pull request may share one entry; unrelated user-visible changes
should remain separate. Documentation-only maintenance does not need an entry unless it changes
public guidance or records a compatibility or behavior correction.

## Pull Requests

PRs should make review cheap and should also read well as the final squash commit message.
You can run `scripts/pr-message.sh` to scaffold the public PR title and body rather than
hand-rolling them from local status notes or validation transcripts.

When the combined upstream job is insufficient for a macOS-sensitive change, use
`python3 scripts/extended-ci.py --wait` from a clean, committed worktree before marking the PR ready.
See [extended fork CI](docs/TESTING.md#extended-fork-ci) for setup and how to associate a result with
the exact PR revision.

Guidelines:

- use the commit convention for the PR title: `<type>: <subject>`, without generator or tool
  prefixes such as `[codex]`
- start the PR body with a short paragraph beginning `This PR ...`
- summarize the problem and useful outcome in the body itself; issue links are not a substitute
- add a few bullets only for behavior, compatibility, review risk, or maintainer-visible workflow
  changes
- keep local worktree names, write-scope notes, and routine command transcripts out of the public
  body
- do not add a `Testing` or `Validation` section for routine checks that CI already runs
- treat CI as the validation record; mention tests only for rare validation that CI cannot represent,
  and explain why that result matters to review
- put questions and extra coordination in PR comments rather than the PR description

If the change affects the wrapper, install flow, bundle resolution, or broker protocol, say that
explicitly.
