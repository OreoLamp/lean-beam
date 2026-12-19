# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Read the checkout's expected product version independently of installed executables."""

import re
import sys
from pathlib import Path


def read_project_version(repo: Path) -> str:
    text = (repo / "Beam/Version.lean").read_text(encoding="utf-8")
    return re.search(r'def projectVersion : String :=\s*"([^"]+)"', text)[1]


# `tests/test-beam-install.sh` runs this file.
if __name__ == "__main__":
    print(read_project_version(Path(sys.argv[1])))
