#!/usr/bin/env python3
# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Pre-flight check for drift and file overlap with active upstream PRs and issues.

Refs are read from the configured remote whose URL points at --repo, or from refs/remotes/upstream/
when no remote matches. It never changes the working tree or local branches. With --fetch, it
updates that remote's tracking refs and stores open PR heads, including PRs from forks, under
refs/remotes/<remote>-pr/<number>.

Usage:
  python3 scripts/check-upstream-overlap.py Beam/Output.lean Beam/Mcp/
  python3 scripts/check-upstream-overlap.py --query "open documents"
  python3 scripts/check-upstream-overlap.py --fetch
"""

import argparse
import json
import os
import re
import subprocess
import sys
import urllib.error
import urllib.request
from datetime import datetime, timedelta, timezone

DEFAULT_REPO = "leanprover/lean-beam"


def git(*args: str, check: bool = True) -> subprocess.CompletedProcess:
    return subprocess.run(
        ["git", *args],
        capture_output=True,
        text=True,
        check=check,
    )


def ref_exists(ref: str) -> bool:
    return git("rev-parse", "--verify", "--quiet", ref, check=False).returncode == 0


def remote_urls() -> dict[str, str]:
    proc = git("remote", "-v", check=False)
    urls = {}
    for line in proc.stdout.splitlines():
        parts = line.split()
        if len(parts) >= 2:
            urls.setdefault(parts[0], parts[1])
    return urls


def points_at(url: str, repo: str) -> bool:
    normalized = url.rstrip("/").removesuffix(".git")
    return re.search(r"github\.com[:/]" + re.escape(repo) + "$", normalized, re.IGNORECASE) is not None


def resolve_namespace(repo: str) -> str:
    """Return the remote name whose tracking refs mirror `repo`."""
    urls = remote_urls()
    for name, url in urls.items():
        if points_at(url, repo):
            return name
    if "upstream" in urls:
        raise SystemExit(
            f"remote 'upstream' points at {urls['upstream']}, not {repo}; "
            f"add a remote for {repo} or pass --repo to match an existing remote"
        )
    return "upstream"


def detect_base(explicit: str | None, ns: str) -> str:
    if explicit:
        return explicit
    candidates = list(dict.fromkeys((f"{ns}/main", "origin/main", "main")))
    for candidate in candidates:
        if ref_exists(candidate):
            return candidate
    raise SystemExit(f"could not find base branch (tried {', '.join(candidates)})")


def fetch_branches(repo: str, ns: str) -> None:
    url = f"https://github.com/{repo}.git"
    proc = git("fetch", "--prune", "--quiet", url, f"+refs/heads/*:refs/remotes/{ns}/*", check=False)
    if proc.returncode != 0:
        print(f"warning: git fetch {url} failed: {proc.stderr.strip()}", file=sys.stderr)


def fetch_pull_heads(repo: str, ns: str, numbers: list[int]) -> None:
    """Mirror the heads of the given open PRs, dropping refs for PRs that are no longer open."""
    prefix = f"refs/remotes/{ns}-pr/"
    existing = git("for-each-ref", "--format=%(refname)", prefix, check=False).stdout.split()
    wanted = {f"{prefix}{n}" for n in numbers}
    for ref in existing:
        if ref not in wanted:
            git("update-ref", "-d", ref, check=False)
    if not numbers:
        return
    url = f"https://github.com/{repo}.git"
    refspecs = [f"+refs/pull/{n}/head:{prefix}{n}" for n in numbers]
    proc = git("fetch", "--quiet", url, *refspecs, check=False)
    if proc.returncode != 0:
        print(f"warning: fetching PR heads from {url} failed: {proc.stderr.strip()}", file=sys.stderr)


def pr_head_ref(pr: dict, ns: str, repo: str) -> str | None:
    """Return a local ref holding the PR's head, or None when it has not been fetched."""
    pull_ref = f"{ns}-pr/{pr['number']}"
    if ref_exists(pull_ref):
        return pull_ref
    head = pr.get("head", {})
    head_ref = head.get("ref")
    head_repo = (head.get("repo") or {}).get("full_name")
    if head_ref and head_repo == repo and ref_exists(f"{ns}/{head_ref}"):
        return f"{ns}/{head_ref}"
    return None


def fetch_github_json(url: str) -> list | dict | None:
    headers = {
        "Accept": "application/vnd.github+json",
        "User-Agent": "lean-beam-check-upstream-overlap",
    }
    token = os.environ.get("GITHUB_TOKEN") or os.environ.get("GH_TOKEN")
    if token:
        headers["Authorization"] = f"Bearer {token}"
    req = urllib.request.Request(url, headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=15) as resp:
            return json.loads(resp.read().decode("utf-8"))
    except (urllib.error.URLError, TimeoutError, json.JSONDecodeError) as err:
        print(f"note: GitHub API unavailable ({err}); using local git refs only", file=sys.stderr)
        return None


def fetch_github_pages(url: str, max_pages: int = 10) -> list | None:
    """Fetch every page of a GitHub list endpoint (100 items per page)."""
    items: list = []
    for page in range(1, max_pages + 1):
        sep = "&" if "?" in url else "?"
        data = fetch_github_json(f"{url}{sep}per_page=100&page={page}")
        if not isinstance(data, list):
            return None if page == 1 else items
        items.extend(data)
        if len(data) < 100:
            return items
    print(f"note: stopped after {max_pages} pages of {url}", file=sys.stderr)
    return items


def report_base_freshness(repo: str, base: str, use_github: bool) -> None:
    """Say when the local base ref differs from GitHub's main, so stale refs are not silent."""
    local = git("rev-parse", "--verify", "--quiet", base, check=False).stdout.strip()
    fetch_head = git("rev-parse", "--git-path", "FETCH_HEAD", check=False).stdout.strip()
    if fetch_head and os.path.exists(fetch_head):
        age = datetime.now(timezone.utc) - datetime.fromtimestamp(os.path.getmtime(fetch_head), timezone.utc)
        print(f"last fetch: {age.days}d {age.seconds // 3600}h ago")
    if not use_github or not local:
        return
    branch = fetch_github_json(f"https://api.github.com/repos/{repo}/branches/main")
    remote = (branch or {}).get("commit", {}).get("sha") if isinstance(branch, dict) else None
    if remote and remote != local:
        def ancestor(a: str, b: str) -> bool:
            return git("merge-base", "--is-ancestor", a, b, check=False).returncode == 0
        if git("cat-file", "-e", f"{remote}^{{commit}}", check=False).returncode != 0 or ancestor(local, remote):
            state = "is behind"
        elif ancestor(remote, local):
            state = "is ahead of"
        else:
            state = "has diverged from"
        print(f"note: local {base} ({local[:8]}) {state} GitHub main ({remote[:8]}); "
              "rerun with --fetch for current results")


def matches_target(path: str, targets: list[str]) -> bool:
    for raw in targets:
        target = raw.strip().rstrip("/")
        if not target:
            continue
        if path == target or path.startswith(target + "/"):
            return True
    return False


def remote_branches(ns: str, base: str) -> list[tuple[str, str, str]]:
    """Return (ref, commit_date_iso, subject) for the remote's branches ahead of base."""
    proc = git(
        "for-each-ref",
        "--sort=-committerdate",
        "--format=%(committerdate:short)\t%(refname:short)\t%(subject)",
        f"refs/remotes/{ns}/",
        check=False,
    )
    results = []
    for line in proc.stdout.splitlines():
        if not line:
            continue
        date_str, ref, subject = line.split("\t", 2)
        if ref in (f"{ns}/main", f"{ns}/HEAD", ns, base):
            continue
        ahead = git("rev-list", "--count", f"{base}..{ref}", check=False)
        if ahead.returncode == 0 and ahead.stdout.strip().isdigit() and int(ahead.stdout.strip()) > 0:
            results.append((ref, date_str, subject))
    return results


def print_branch_drift(base: str) -> None:
    head = git("rev-parse", "--abbrev-ref", "HEAD").stdout.strip()
    ahead = git("rev-list", "--count", f"{base}..HEAD").stdout.strip()
    behind = git("rev-list", "--count", f"HEAD..{base}").stdout.strip()
    print(f"branch: {head} vs {base} (ahead {ahead}, behind {behind})")
    if ahead == "0":
        return
    mt = git("merge-tree", "--write-tree", "HEAD", base, check=False)
    conflicts = [line for line in mt.stdout.splitlines() if line.startswith("CONFLICT")]
    if mt.returncode == 0:
        print("merge_check: clean")
    elif mt.returncode == 1 and conflicts:
        print(f"merge_check: {len(conflicts)} conflict(s)")
        for line in conflicts:
            print(f"  {line}")
    else:
        # Exit status 1 without CONFLICT lines, or any other status, is a merge-tree failure
        # (for example a git older than 2.38), not a conflict count.
        detail = (mt.stderr or mt.stdout).strip().splitlines()
        print(f"merge_check: unavailable ({detail[0] if detail else f'git merge-tree exited {mt.returncode}'})")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "paths",
        nargs="*",
        help="Planned files or directories to check. Defaults to files changed in <base>...HEAD.",
    )
    parser.add_argument("--base", default=None, help="Base ref (default: first of <remote>/main, origin/main, main).")
    parser.add_argument("--repo", default=DEFAULT_REPO, help=f"GitHub owner/repo (default: {DEFAULT_REPO}).")
    parser.add_argument("--days", type=int, default=21, help="Days threshold for active PRs (default: 21).")
    parser.add_argument("--query", default=None, help="Optional case-insensitive keywords to match open issues.")
    parser.add_argument(
        "--fetch", action="store_true", help="Fetch branches and open PR heads over HTTPS before checking."
    )
    parser.add_argument("--no-github", action="store_true", help="Skip GitHub API lookups; use local git refs only.")
    args = parser.parse_args()

    ns = resolve_namespace(args.repo)
    if args.fetch:
        fetch_branches(args.repo, ns)

    base = detect_base(args.base, ns)
    if not args.fetch:
        report_base_freshness(args.repo, base, not args.no_github)
    if not args.paths:
        print_branch_drift(base)
        diff = git("diff", "--name-only", f"{base}...HEAD").stdout.splitlines()
        targets = [p for p in diff if p]
    else:
        targets = list(args.paths)

    prs: list | None = None
    issues_data: list | None = None
    if not args.no_github:
        prs = fetch_github_pages(f"https://api.github.com/repos/{args.repo}/pulls?state=open")
        if args.query:
            issues_data = fetch_github_pages(f"https://api.github.com/repos/{args.repo}/issues?state=open")

    if targets:
        # With the open-PR list, check each PR's head; without it, fall back to every remote branch.
        candidates: list[tuple[str, str, str]] = []
        notes: list[str] = []
        if prs is not None:
            if args.fetch:
                fetch_pull_heads(args.repo, ns, [pr["number"] for pr in prs])
            unchecked = []
            for pr in prs:
                ref = pr_head_ref(pr, ns, args.repo)
                if ref is None:
                    unchecked.append(f"#{pr['number']}")
                    continue
                updated = pr["updated_at"][:10]
                draft = " [DRAFT]" if pr.get("draft") else ""
                candidates.append((ref, updated, f"#{pr['number']}{draft} ({updated}): {pr['title']} [{ref}]"))
            if unchecked:
                notes.append(
                    f"{len(unchecked)} open PR(s) have no local head and were not checked: "
                    f"{', '.join(unchecked)}; rerun with --fetch"
                )
        else:
            for ref, date_str, subject in remote_branches(ns, base):
                candidates.append((ref, date_str, f"{ref} ({date_str}): {subject}"))
            if not candidates:
                notes.append(
                    f"no branches found under refs/remotes/{ns}/, so overlap was not checked; "
                    f"rerun with --fetch or add a remote for {args.repo}"
                )

        cutoff = (datetime.now(timezone.utc) - timedelta(days=args.days)).strftime("%Y-%m-%d")
        active_hits = []
        stale_hits = []
        for ref, updated, label in candidates:
            changed = git("diff", "--name-only", f"{base}...{ref}", check=False).stdout.splitlines()
            overlap = sorted(p for p in changed if matches_target(p, targets))
            if not overlap:
                continue
            entry = (updated, label, overlap)
            if updated >= cutoff:
                active_hits.append(entry)
            else:
                stale_hits.append(entry)

        print(f"\ntargets ({len(targets)}): {', '.join(targets[:10])}" + (" ..." if len(targets) > 10 else ""))
        for note in notes:
            print(f"\nnote: {note}")
        if active_hits:
            print(f"\n[active_overlaps] (updated within {args.days}d)")
            for _, label, overlap in sorted(active_hits, reverse=True):
                preview = ", ".join(overlap[:8]) + (f" (+{len(overlap) - 8} more)" if len(overlap) > 8 else "")
                print(f"- {label}\n  files ({len(overlap)}): {preview}")
        else:
            print(f"\n[active_overlaps] none (within {args.days}d)")

        if stale_hits:
            print(f"\n[older_overlaps] (older than {args.days}d)")
            for _, label, overlap in sorted(stale_hits, reverse=True):
                print(f"- {label} ({len(overlap)} file(s))")
    else:
        print("\ntargets: none (working branch has no file changes vs base; pass paths to check pre-flight)")

    if args.query and issues_data is not None:
        terms = [t.lower() for t in args.query.split() if t]
        matches = [
            iss
            for iss in issues_data
            if "pull_request" not in iss and all(term in iss.get("title", "").lower() for term in terms)
        ]
        print(f"\n[matching_issues] query={args.query!r}")
        if matches:
            for iss in matches:
                print(f"- #{iss['number']} ({iss['updated_at'][:10]}): {iss['title']}")
        else:
            print("- none")

    return 0


if __name__ == "__main__":
    sys.exit(main())
