#!/usr/bin/env python3
# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Pre-flight check for drift and file overlap with active upstream PRs and issues.

It never changes the working tree or local branches. With --fetch, it updates the
remote-tracking refs under refs/remotes/upstream/.

Usage:
  python3 scripts/check-upstream-overlap.py Beam/Output.lean Beam/Mcp/
  python3 scripts/check-upstream-overlap.py --query "open documents"
  python3 scripts/check-upstream-overlap.py --fetch
"""

import argparse
from datetime import datetime, timedelta, timezone
import json
import os
import subprocess
import sys
import urllib.error
import urllib.request

DEFAULT_REPO = "leanprover/lean-beam"


def git(*args: str, check: bool = True) -> subprocess.CompletedProcess:
    return subprocess.run(
        ["git", *args],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        check=check,
    )


def ref_exists(ref: str) -> bool:
    return git("rev-parse", "--verify", "--quiet", ref, check=False).returncode == 0


def detect_base(explicit: str | None) -> str:
    if explicit:
        return explicit
    for candidate in ("upstream/main", "origin/main", "main"):
        if ref_exists(candidate):
            return candidate
    raise SystemExit("could not find base branch (tried upstream/main, origin/main, main)")


def fetch_upstream(repo: str) -> None:
    url = f"https://github.com/{repo}.git"
    proc = git("fetch", "--prune", "--quiet", url, "+refs/heads/*:refs/remotes/upstream/*", check=False)
    if proc.returncode != 0:
        print(f"warning: git fetch {url} failed: {proc.stderr.strip()}", file=sys.stderr)


def fetch_github_json(url: str) -> list | None:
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


def matches_target(path: str, targets: list[str]) -> bool:
    for raw in targets:
        target = raw.strip().rstrip("/")
        if not target:
            continue
        if path == target or path.startswith(target + "/"):
            return True
    return False


def upstream_remote_branches(base: str) -> list[tuple[str, str, str]]:
    """Return (ref, commit_date_iso, subject) for upstream remote branches ahead of base."""
    proc = git(
        "for-each-ref",
        "--sort=-committerdate",
        "--format=%(committerdate:short)\t%(refname:short)\t%(subject)",
        "refs/remotes/upstream/",
        check=False,
    )
    results = []
    for line in proc.stdout.splitlines():
        if not line:
            continue
        date_str, ref, subject = line.split("\t", 2)
        if ref in ("upstream/main", "upstream/HEAD", base):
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
    if mt.returncode == 0:
        print("merge_check: clean")
    else:
        conflicts = [
            line for line in mt.stdout.splitlines() if line.startswith("CONFLICT")
        ]
        print(f"merge_check: {len(conflicts)} conflict(s)")
        for line in conflicts:
            print(f"  {line}")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "paths",
        nargs="*",
        help="Planned files or directories to check. Defaults to files changed in <base>...HEAD.",
    )
    parser.add_argument("--base", default=None, help="Base ref (default: first of upstream/main, origin/main, main).")
    parser.add_argument("--repo", default=DEFAULT_REPO, help=f"GitHub owner/repo (default: {DEFAULT_REPO}).")
    parser.add_argument("--days", type=int, default=21, help="Days threshold for active PRs (default: 21).")
    parser.add_argument("--query", default=None, help="Optional case-insensitive keywords to match open issues.")
    parser.add_argument("--fetch", action="store_true", help="Fetch upstream branches over HTTPS before checking.")
    parser.add_argument("--no-github", action="store_true", help="Skip GitHub API lookups; use local git refs only.")
    args = parser.parse_args()

    if args.fetch:
        fetch_upstream(args.repo)

    base = detect_base(args.base)
    if not args.paths:
        print_branch_drift(base)
        diff = git("diff", "--name-only", f"{base}...HEAD").stdout.splitlines()
        targets = [p for p in diff if p]
    else:
        targets = list(args.paths)

    pr_by_branch: dict[str, dict] = {}
    have_pr_list = False
    issues_data: list | None = None
    if not args.no_github:
        prs = fetch_github_json(f"https://api.github.com/repos/{args.repo}/pulls?state=open&per_page=100")
        if prs is not None:
            have_pr_list = True
            for pr in prs:
                head_ref = pr.get("head", {}).get("ref")
                head_repo = (pr.get("head", {}).get("repo") or {}).get("full_name")
                if head_ref and head_repo == args.repo:
                    pr_by_branch[f"upstream/{head_ref}"] = pr
        if args.query:
            issues_data = fetch_github_json(
                f"https://api.github.com/repos/{args.repo}/issues?state=open&per_page=100"
            )

    if targets:
        cutoff = (datetime.now(timezone.utc) - timedelta(days=args.days)).strftime("%Y-%m-%d")
        active_hits = []
        stale_hits = []
        for ref, date_str, subject in upstream_remote_branches(base):
            pr = pr_by_branch.get(ref)
            if have_pr_list and pr is None:
                continue
            changed = git("diff", "--name-only", f"{base}...{ref}", check=False).stdout.splitlines()
            overlap = sorted(p for p in changed if matches_target(p, targets))
            if not overlap:
                continue
            if pr:
                updated = pr["updated_at"][:10]
                draft = " [DRAFT]" if pr.get("draft") else ""
                label = f"#{pr['number']}{draft} ({updated}): {pr['title']} [{ref}]"
            else:
                updated = date_str
                label = f"{ref} ({updated}): {subject}"
            entry = (updated, label, overlap)
            if updated >= cutoff:
                active_hits.append(entry)
            else:
                stale_hits.append(entry)

        print(f"\ntargets ({len(targets)}): {', '.join(targets[:10])}" + (" ..." if len(targets) > 10 else ""))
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
            iss for iss in issues_data
            if "pull_request" not in iss
            and all(term in iss.get("title", "").lower() for term in terms)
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
