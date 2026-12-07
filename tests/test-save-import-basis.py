#!/usr/bin/env python3
# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.
"""A checkpoint is refused unless its loaded imports still match the files Lake will trust."""

import argparse
import hashlib
import json
import os
import shutil
import sys
import tempfile
from pathlib import Path

from beam_test.host_skips import require_loopback
from beam_test.installed_project import InstalledProject, load_target
from beam_test.test_env import prepare_legacy_python

REPO = Path(__file__).resolve().parent.parent


def refused(case, *args, changed=None):
    response = case.beam(*args)
    assert not response["ok"], (args, response)
    error = response["error"]
    assert error["code"] == "saveImportsChanged", error
    if changed is not None:
        assert set(changed) <= set(error["data"]["changed_imports"]), error
    assert error["data"]["recovery_plan"] == [f'lean-beam refresh "{args[-1]}"'], error
    return error


def untrusted(case, module):
    build_result = case.lake_run("build", "--no-build", module, check=False)
    assert build_result.returncode != 0, module


def trusted(case, module):
    case.lake_run("build", "--no-build", module)


def digest(paths):
    return {str(path): hashlib.sha256(path.read_bytes()).hexdigest() for path in paths if path.is_file()}


def external_rebuild(case):
    case.project(
        {
            "W.lean": "import W.B\n",
            "W/A.lean": "def double (n : Nat) : Nat := n + n\n",
            "W/B.lean": "import W.A\n\ntheorem dz : double 1 = 2 := rfl\n",
        }
    )
    with case.owner():
        case.ok("sync", "W/B.lean")
        case.write({"W/A.lean": "def double (n : Nat) : Nat := n + n + 1\n"})
        case.lake_run("build", "W.A")
        error = refused(case, "save", "W/B.lean", changed=["W.A"])
        assert error["data"]["sync"]["readiness"]["save_ready"], error
        untrusted(case, "W.B")
        refreshed = case.ok("refresh", "W/B.lean")
        assert not refreshed["readiness"]["save_ready"], refreshed
        case.write({"W/B.lean": "import W.A\n\ntheorem dz : double 1 = 3 := rfl\n"})
        case.ok("save", "W/B.lean")
        trusted(case, "W.B")


def transitive_unchanged_olean(case):
    case.project(
        {
            "W.lean": "import W.B\n",
            "W/C.lean": "def c : Nat := 1\n",
            "W/A.lean": "import W.C\n\ndef aa : Nat := 0\n",
            "W/B.lean": "import W.A\n\ntheorem tc : c = 1 := rfl\n",
        }
    )
    with case.owner():
        case.ok("sync", "W/B.lean")
        olean = case.root / ".lake/build/lib/lean/W/A.olean"
        before = olean.read_bytes()
        case.write({"W/C.lean": "def c : Nat := 2\n"})
        case.lake_run("build", "W.A")
        assert olean.read_bytes() == before, "direct import olean should stay unchanged"
        refused(case, "save", "W/B.lean", changed=["W.C"])
        untrusted(case, "W.B")


def legacy_private_body(case):
    case.project(
        {
            "W.lean": "import W.A\n",
            "W/C.lean": "module\n\npublic def value : Nat := 0\n",
            "W/B.lean": "module\n\npublic import W.C\n",
            "W/A.lean": "import W.B\n\ntheorem p : value = 0 := rfl\n",
        }
    )
    with case.owner():
        case.ok("sync", "W/A.lean")
        b_trace = case.root / ".lake/build/lib/lean/W/B.trace"
        before = b_trace.read_bytes()
        case.write({"W/C.lean": "module\n\npublic def value : Nat := 1\n"})
        case.lake_run("build", "W.C", "W.B")
        assert b_trace.read_bytes() == before, "the direct module import's trace should stay unchanged"
        refused(case, "save", "W/A.lean", changed=["W.C"])
        untrusted(case, "W.A")


def split_namespace(case):
    dependency = case.root.parent / "dependency"
    case.write(
        {
            "lean-toolchain": case.toolchain + "\n",
            "lakefile.toml": 'name = "dep"\n[[lean_lib]]\nname = "Remote"\nroots = ["Shared.Remote"]\n',
            "Shared/Remote.lean": "def remote : Nat := 1\n",
        },
        root=dependency,
    )
    case.project(
        {
            "Shared/Local.lean": "def localValue : Nat := 0\n",
            "App.lean": "import Shared.Local\nimport Shared.Remote\n\ntheorem q : localValue = 0 := rfl\n",
        },
        lakefile='name = "app"\ndefaultTargets = ["Local", "App"]\n'
        '[[require]]\nname = "dep"\npath = "../dependency"\n'
        '[[lean_lib]]\nname = "Local"\nroots = ["Shared.Local"]\n'
        '[[lean_lib]]\nname = "App"\n',
    )
    with case.owner():
        case.ok("sync", "App.lean")
        case.write({"Shared/Local.lean": "def localValue : Nat := 1\n"})
        case.lake_run("build", "Shared.Local")
        refused(case, "save", "App.lean", changed=["Shared.Local"])
        untrusted(case, "App")


def rejected_close_save(case):
    case.project(
        {
            "W.lean": "import W.B\n",
            "W/A.lean": "def a : Nat := 1\n",
            "W/B.lean": "import W.A\n\ntheorem ta : a = 1 := by\n  rfl\n",
        }
    )
    outputs = [case.root / ".lake/build/lib/lean/W" / f"B.{ext}" for ext in ("olean", "ilean", "trace")]
    with case.owner():
        version = case.ok("sync", "W/B.lean")["version"]
        handle = case.ok("run-at-handle", "W/B.lean", str(version), "4", "2", "skip")["next_handle"]
        before = digest(outputs)
        case.write({"W/A.lean": "def a : Nat := 1\ndef a2 : Nat := 2\n"})
        case.lake_run("build", "W.A")
        refused(case, "close-save", "W/B.lean", changed=["W.A"])
        assert digest(outputs) == before, "a refused close-save must keep the previous checkpoint"
        files = case.ok("open-files")["session"]["files"]
        assert any(f["path"] == "W/B.lean" for f in files), files
        continued = case.ok("run-with", "W/B.lean", json.dumps(handle), "rfl")
        assert continued["success"], continued


def beam_saved_dependency(case):
    case.project(
        {
            "W.lean": "import W.B\n",
            "W/A.lean": "def a : Nat := 1\n",
            "W/B.lean": "import W.A\n\ntheorem ta : a = 1 := rfl\n",
        }
    )
    with case.owner():
        case.ok("sync", "W/B.lean")
        case.write({"W/A.lean": "def a : Nat := 1\ndef a2 : Nat := 2\n"})
        case.ok("save", "W/A.lean")
        response = case.beam("save", "W/B.lean")
        assert response["error"]["code"] in ("syncBarrierIncomplete", "saveImportsChanged"), response
        case.ok("refresh", "W/B.lean")
        case.ok("save", "W/B.lean")
        trusted(case, "W.B")


def unchanged_imports(case):
    case.project(
        {
            "W.lean": "import W.B\n",
            "W/A.lean": "def a : Nat := 1\n",
            "W/B.lean": "import W.A\n\ntheorem ta : a = 1 := rfl\n",
        }
    )
    with case.owner():
        for index in range(3):
            case.write(
                {
                    "W/B.lean": f"import W.A\n\ntheorem ta : a = 1 := rfl\ntheorem t{index} : a + {index} = {index + 1} := rfl\n"
                }
            )
            case.ok("save", "W/B.lean")
        trusted(case, "W.B")


def trace_fingerprint(path):
    trace = json.loads(path.read_text())
    return trace["depHash"], trace["outputs"]


def source_dir_resave(case):
    case.project(
        {
            "src/W.lean": "import W.B\n",
            "src/W/A.lean": "def a : Nat := 1\n",
            "src/W/B.lean": "import W.A\n\ntheorem ta : a = 1 := rfl\n",
        },
        lakefile='name = "w"\ndefaultTargets = ["W"]\n[[lean_lib]]\nname = "W"\nsrcDir = "src"\n',
    )
    trace = case.root / ".lake/build/lib/lean/W/A.trace"
    with case.owner():
        case.ok("sync", "src/W/B.lean")
        before = trace_fingerprint(trace)
        case.ok("save", "src/W/A.lean")
        # Only the publication record of the Lake module W.A can refuse the importer here.
        assert trace_fingerprint(trace) == before, "re-saving unchanged W.A should keep its trace"
        refused(case, "save", "src/W/B.lean", changed=["W.A"])
        case.ok("refresh", "src/W/B.lean")
        case.ok("save", "src/W/B.lean")
        trusted(case, "W.B")


def inherited_search_path(case):
    case.project(
        {
            "W.lean": "import W.B\n",
            "W/A.lean": "def a : Nat := 1\n",
            "W/B.lean": "import W.A\n\ntheorem ta : a = 1 := rfl\n",
        }
    )
    # As under `lake env lean-beam serve`: Lake prepends the same library directory again.
    with case.owner(LEAN_PATH=str(case.root / ".lake/build/lib/lean")):
        case.ok("save", "W/B.lean")
        case.ok("refresh", "W/B.lean")
        case.ok("save", "W/B.lean")
        trusted(case, "W.B")


CASES = [
    external_rebuild,
    transitive_unchanged_olean,
    legacy_private_body,
    split_namespace,
    rejected_close_save,
    beam_saved_dependency,
    unchanged_imports,
    inherited_search_path,
    source_dir_resave,
]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--installation", type=Path, default=os.environ.get("BEAM_TEST_INSTALLATION"))
    parser.add_argument("--toolchain", default=(REPO / "lean-toolchain").read_text().strip())
    parser.add_argument("--keep", action="store_true", help="keep the temporary projects")
    args = parser.parse_args()
    installation, target = load_target(args.installation, args.toolchain, ["bin/lean-beam"])
    require_loopback()
    base = Path(tempfile.mkdtemp(prefix="beam-save-import-basis-")).resolve()
    try:
        for case in CASES:
            print(f"save import basis: {case.__name__}", flush=True)
            case(InstalledProject(base / case.__name__, installation, installation / target["lean"], args.toolchain))
    finally:
        if args.keep:
            print(f"kept {base}", file=sys.stderr)
        else:
            shutil.rmtree(base, ignore_errors=True)


if __name__ == "__main__":
    prepare_legacy_python()
    main()
