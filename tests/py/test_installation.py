# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Staging checks that run before the stage fixture touches the destination."""

from pathlib import Path

import pytest
from beam_test.installation import _once, discard_shared_builds, stage
from beam_test.scratch import write_stub_command

pytest_plugins = ["pytester"]

# A session fixture shaped like `installation`, whose build only logs which process ran it.
SHARED_STAGING = """
import os

import pytest
from beam_test.installation import _once, _shared_root


@pytest.fixture(scope="session")
def staged(tmp_path_factory, pytestconfig):
    def build(root):
        root.mkdir()
        with open(root.parent / "builds", "a") as log:
            log.write(f"{os.getpid()}\\n")

    return _once(_shared_root(tmp_path_factory, pytestconfig) / "staged", build)
"""


@pytest.mark.on("posix")
@pytest.mark.parametrize("reported_prefix", ["/different/sdk", "relative/sdk", ""])
def test_stage_rejects_compiler_prefix_mismatch_before_staging(tmp_path, spawn, reported_prefix):
    selector = "leanprover/lean4:v4.36.0"
    sdk = tmp_path / "elan/toolchains/leanprover--lean4---v4.36.0"
    (sdk / "bin").mkdir(parents=True)
    observed_env = tmp_path / "compiler-env"
    lean = (
        "import os, pathlib\n"
        "observed = [os.environ.get(key, '') for key in ('HOME', 'TMPDIR', 'LAKE_CACHE_DIR')]\n"
        f"pathlib.Path({str(observed_env)!r}).write_text(''.join(line + '\\n' for line in observed))\n"
        f"print({reported_prefix!r})\n"
    )
    write_stub_command(sdk / "bin", "lean", lean)
    write_stub_command(sdk / "bin", "lake", "")
    destination = tmp_path / "installation"

    with pytest.raises(SystemExit, match="Admitted SDK prefix mismatch"):
        stage(destination, admitted=(selector, sdk), work=tmp_path / "work")

    home, temp, cache = observed_env.read_text(encoding="utf-8").splitlines()
    assert Path(home).name == "home"
    assert Path(temp).name == "tmp"
    assert Path(home).parent == Path(temp).parent
    # Construction builds Beam's own lakefile, whose artifact cache stays Lake's default (`env`).
    assert cache == ""
    assert not destination.exists()


def test_xdist_workers_share_one_staging(pytester, spawn):
    """*Catches* worker detection that misses xdist (as a harness `worker_id` fixture shadowing
    xdist's once did): every worker then stages its own installation."""
    pytester.makeconftest(SHARED_STAGING)
    pytester.makepyfile(**{f"test_user_{n}": "def test_uses(staged):\n    assert staged.is_dir()\n" for n in range(4)})
    base = pytester.path / "base"
    result = pytester.runpytest_subprocess("-p", "xdist", "-n", "2", "-p", "no:cacheprovider", "--basetemp", base)
    result.assert_outcomes(passed=4)
    assert len((base / "builds").read_text().splitlines()) == 1


def test_a_kept_scratch_drops_completed_shared_builds_but_keeps_failed_ones_and_test_evidence(tmp_path):
    """*Catches* a failed run that keeps gigabytes of rebuildable installation, or that deletes the
    evidence of a build that failed or of a test."""
    _once(tmp_path / "staged" / "installation", lambda root: (root / "bin").mkdir(parents=True))
    _once(tmp_path / "w-template", lambda root: root.mkdir())
    with pytest.raises(ZeroDivisionError):
        _once(tmp_path / "toolchains" / "installation", lambda root: (root.mkdir(parents=True), 1 / 0))
    (tmp_path / "test_case0").mkdir()
    discard_shared_builds(tmp_path)
    left = sorted(path.relative_to(tmp_path).as_posix() for path in tmp_path.rglob("*") if path.suffix != ".lock")
    assert left == ["staged", "test_case0", "toolchains", "toolchains/installation"]
