# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Read the checkout's expected product version independently of installed executables."""

import argparse
import re
from pathlib import Path

_DECLARATION = re.compile(r"^[ \t]*(?:(?:private|protected|noncomputable)\s+)*def\s+projectVersion\b", re.MULTILINE)
_LITERAL = re.compile(r'def projectVersion : String :=\n  "([0-9A-Za-z][0-9A-Za-z.+-]*)"(?=\n(?:\n|\Z)|\Z)')


def read_project_version(repo: Path) -> str:
    source = repo / "Beam/Version.lean"
    text = source.read_text(encoding="utf-8")
    declarations = list(_DECLARATION.finditer(text))
    if len(declarations) != 1:
        raise ValueError(f"{source}: expected exactly one projectVersion declaration, found {len(declarations)}")
    literal = _LITERAL.match(text, declarations[0].start())
    if literal is None:
        raise ValueError(f"{source}: expected projectVersion to be a standalone string literal")
    return literal[1]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("repo", type=Path)
    args = parser.parse_args()
    try:
        print(read_project_version(args.repo))
    except (OSError, ValueError) as error:
        parser.exit(1, f"{error}\n")


if __name__ == "__main__":
    main()
