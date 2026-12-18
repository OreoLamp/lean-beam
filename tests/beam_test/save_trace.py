# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Check private save traces against independent target Lake readers.

Owned here so that the component case (repository SDK) and `tests/test-save-trace-format.py`
(one run per toolchain from `tests/test-beam-toolchain-compat.sh`, under system python3 without
pytest) execute the same check. Keep this module importable without pytest.
"""

from pathlib import Path

from . import REPO_ROOT
from .processes import run
from .sdk import exe

ORACLE = REPO_ROOT / "tests/lean/BeamTest/Broker/SaveTraceOracle.lean"


def check_target_lake_reads_trace(fixture, root, env, prefixes):
    """The broker's written trace is readable by each target Lake and matches its artifact hashes.

    `fixture` is the built `beam-lake-helper-client-fixture`. It writes the trace and artifacts under
    `root`, then each SDK in `prefixes` runs the Beam-independent oracle (a Lake reader) over them.
    """

    def check(command, timeout):
        result = run(command, cwd=root.parent, env=env, timeout=timeout)
        assert result.returncode == 0, f"{command}\n{result.stdout}\n{result.stderr}"
        return result.stdout

    check([fixture, "save-trace-fixture", root], 30)
    for prefix in prefixes:
        compiler = prefix / "bin" / exe("lean")
        actual = Path(check([compiler, "--print-prefix"], 10).strip())
        assert actual.resolve() == prefix.resolve(), (prefix, actual)
        check([compiler, "--run", ORACLE, root], 30)
        print(f"save trace format: {prefix}: passed", flush=True)
