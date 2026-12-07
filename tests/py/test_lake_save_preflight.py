# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""The Lake helper refuses an unsupported save setup before it fetches any dependency.

The helper under test is the checkout's `beam-daemon-fixture` in `lake-helper` mode, driven by
`beam-lake-helper-client-fixture`. The contract is the helper's decision on a Lake workspace, not the
installed layout, so no staged installation is involved.
"""

import json
import subprocess

import pytest
from beam_test.json_wire import decode_json

pytestmark = pytest.mark.component

BATCH_ONLY_ARGS = '  moreLeanArgs := #["-Dweak.batchOnlySetup=true"]\n'
STALE_HASH = "0000000000000000"


def write_project(root, scope, toolchain):
    (root / "lean-toolchain").write_text(toolchain, encoding="utf-8")
    (root / "Main.lean").write_text("def answer : Nat := 42\n", encoding="utf-8")
    # The marker is written when Lake fetches the dependency, including in no-build mode.
    # The structured control proves that this is reachable from prepare-save.
    (root / "lakefile.lean").write_text(
        "import Lake\nopen Lake DSL\n\npackage save_preflight where\n"
        + (BATCH_ONLY_ARGS if scope == "package" else "")
        + "\ntarget preparationProbe pkg : Unit := do\n"
        '  IO.FS.writeFile (pkg.dir / "dependency-entered") "entered"\n'
        "  return Job.pure ()\n\n"
        "lean_lib Main where\n  extraDepTargets := #[`preparationProbe]\n"
        + (BATCH_ONLY_ARGS if scope == "library" else "")
        + ("  leanOptions := #[⟨`weak.batchOnlySetup, true⟩]\n" if scope == "structured" else ""),
        encoding="utf-8",
    )


def prior_checkpoint(root):
    artifacts = [
        root / ".lake/build" / path
        for path in ["lib/lean/Main.olean", "lib/lean/Main.ilean", "lib/lean/Main.trace", "ir/Main.c"]
    ]
    for path in artifacts:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(b"prior checkpoint\n")
    return {path: path.read_bytes() for path in artifacts}


@pytest.fixture
def prepare_save(tmp_path, repo_sdk, checkout_binary, execution_env, pytestconfig):
    """Run the helper's `prepare-save` on a scope's project; return (response, entered, prior, project)."""
    client = checkout_binary("beam-lake-helper-client-fixture")
    helper = checkout_binary("beam-daemon-fixture")
    # The helper selects Lean by name; resolve it to the admitted SDK rather than a host shim.
    env = dict(execution_env, PATH=f"{repo_sdk / 'bin'}:{execution_env['PATH']}")

    def run(scope):
        root = tmp_path / scope
        root.mkdir()
        write_project(root, scope, (pytestconfig.rootpath / "lean-toolchain").read_text(encoding="utf-8"))
        # Rejection must not invalidate an existing trace or overwrite any prior output.
        prior = prior_checkpoint(root)
        mtime = (root / "Main.lean").stat().st_mtime_ns
        request = {
            "root": str(root),
            "path": str(root / "Main.lean"),
            # Deliberately stale: unsupported setup must win before source trace validation.
            "sourceHash": STALE_HASH,
            "sourceMTimeSec": mtime // 1_000_000_000,
            "sourceMTimeNsec": mtime % 1_000_000_000,
        }
        # The fixture resolves its default plugin as `.lake/build/lib` relative to its cwd.
        result = subprocess.run(
            [str(client), str(helper), "prepare-save", "30000"],
            input=json.dumps(request).encode("utf-8"),
            capture_output=True,
            cwd=pytestconfig.rootpath,
            timeout=40,
            check=False,
            env=env,
        )
        assert result.returncode == 0, result
        response = decode_json(result.stdout)
        return response, (root / "dependency-entered").exists(), prior

    return run


@pytest.mark.parametrize("scope", ["package", "library"])
def test_unsupported_setup_is_rejected_before_dependency_fetch(prepare_save, scope):
    response, entered, prior = prepare_save(scope)
    assert not entered, ("unsupported setup entered dependency preparation", response)
    failure = response["error"]
    assert failure["code"] == "saveUnsupportedSetup", response
    assert failure["data"]["path"] == "Main.lean", failure
    assert failure["data"]["reason"] == "Lake module uses batch-only moreLeanArgs", failure
    assert "Move shared -D settings from moreLeanArgs to leanOptions" in failure["message"], failure
    assert "run lake build" in failure["message"], failure
    assert {path: path.read_bytes() for path in prior} == prior


def test_structured_options_reach_dependency_preparation(prepare_save):
    """The control: a supported setup gets past the preflight to the dependency, then fails on the stale hash."""
    response, entered, prior = prepare_save("structured")
    assert entered, ("supported setup never reached dependency preparation", response)
    assert response["error"]["code"] == "contentModified", response
    assert {path: path.read_bytes() for path in prior} == prior
