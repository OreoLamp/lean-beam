# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

import os
from pathlib import Path

import pytest
from beam_test import installation_fixture
from beam_test.fixture_files import write_stub_command

pytestmark = pytest.mark.unit


@pytest.mark.skipif(os.name == "nt", reason="Linux/Unix SDK admission probe")
@pytest.mark.parametrize("reported_prefix", ["/different/sdk", "relative/sdk", ""])
def test_stage_rejects_compiler_prefix_mismatch_before_staging(tmp_path, monkeypatch, reported_prefix):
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
    monkeypatch.setenv("ELAN_HOME", str(tmp_path / "elan"))

    repo = tmp_path / "repo"
    write_stub_command(repo / ".lake/build/bin", "beam-installation-stage-fixture", "raise SystemExit(91)\n")
    (repo / "lean-toolchain").write_text(selector + "\n", encoding="utf-8")
    destination = tmp_path / "installation"

    with pytest.raises(SystemExit, match="Admitted SDK prefix mismatch"):
        installation_fixture.stage(destination, repo=repo)

    home, temp, cache = observed_env.read_text(encoding="utf-8").splitlines()
    assert Path(home).name == "home"
    assert Path(temp).name == "tmp"
    assert Path(home).parent == Path(temp).parent
    assert Path(cache) == Path(home).parent / "lake-cache"
    assert not destination.exists()
