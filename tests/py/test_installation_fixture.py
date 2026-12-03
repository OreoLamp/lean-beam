# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

import os
import shlex
from pathlib import Path

import installation_fixture
import pytest

pytestmark = pytest.mark.unit


@pytest.mark.skipif(os.name == "nt", reason="Linux/Unix SDK admission probe")
@pytest.mark.parametrize("reported_prefix", ["/different/sdk", "relative/sdk", ""])
def test_stage_rejects_compiler_prefix_mismatch_before_staging(tmp_path, monkeypatch, reported_prefix):
    selector = "leanprover/lean4:v4.36.0"
    sdk = tmp_path / "elan/toolchains/leanprover--lean4---v4.36.0"
    (sdk / "bin").mkdir(parents=True)
    observed_env = tmp_path / "compiler-env"
    lean = sdk / "bin/lean"
    lean.write_text(
        "#!/bin/sh\n"
        f'printf \'%s\\n\' "$HOME" "$TMPDIR" "$LAKE_CACHE_DIR" > {shlex.quote(str(observed_env))}\n'
        f"printf '%s\\n' {shlex.quote(reported_prefix)}\n",
        encoding="utf-8",
    )
    lean.chmod(0o755)
    lake = sdk / "bin/lake"
    lake.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    lake.chmod(0o755)
    monkeypatch.setenv("ELAN_HOME", str(tmp_path / "elan"))

    repo = tmp_path / "repo"
    stage_fixture = repo / ".lake/build/bin/beam-installation-stage-fixture"
    stage_fixture.parent.mkdir(parents=True)
    stage_fixture.write_text("#!/bin/sh\nexit 91\n", encoding="utf-8")
    stage_fixture.chmod(0o755)
    (repo / "lean-toolchain").write_text(selector + "\n", encoding="utf-8")
    monkeypatch.setattr(installation_fixture, "REPO", repo)
    destination = tmp_path / "installation"

    with pytest.raises(SystemExit, match="Admitted SDK prefix mismatch"):
        installation_fixture.stage(destination)

    home, temp, cache = observed_env.read_text(encoding="utf-8").splitlines()
    assert Path(home).name == "home"
    assert Path(temp).name == "tmp"
    assert Path(home).parent == Path(temp).parent
    assert Path(cache) == Path(home).parent / "lake-cache"
    assert not destination.exists()
