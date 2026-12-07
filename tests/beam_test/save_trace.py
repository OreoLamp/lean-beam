# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Check private save traces against independent target Lake readers.

Owned here so that the component case (repository SDK) and `tests/test-save-trace-format.py`
(one run per toolchain from `tests/test-beam-toolchain-compat.sh`, under system python3 without
pytest) execute the same check. Keep this module importable without pytest.
"""

import os
import subprocess
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
ORACLE = REPO / "tests/lean/BeamTest/Broker/SaveTraceOracle.lean"
EXE = ".exe" if os.name == "nt" else ""


def check_target_lake_reads_trace(fixture, root, env, prefixes):
    """The broker's written trace is readable by each target Lake and matches its artifact hashes.

    `fixture` is the built `beam-lake-helper-client-fixture`. It writes the trace and artifacts under
    `root`, then each SDK in `prefixes` runs the Beam-independent oracle (a Lake reader) over them.
    """
    subprocess.run([str(fixture), "save-trace-fixture", str(root)], cwd=root.parent, check=True, timeout=30, env=env)
    for prefix in prefixes:
        compiler = prefix / "bin" / ("lean" + EXE)
        actual = Path(
            subprocess.check_output([str(compiler), "--print-prefix"], text=True, env=env, timeout=10).strip()
        )
        assert actual.resolve() == prefix.resolve(), (prefix, actual)
        subprocess.run(
            [str(compiler), "--run", str(ORACLE), str(root)], cwd=root.parent, env=env, check=True, timeout=30
        )
        print(f"save trace format: {prefix}: passed", flush=True)
