# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""After Beam saves, plain Lake replays Beam's trace instead of rebuilding (T1A-15).

Every case runs once per toolchain the Slow installation stages. The project selects that toolchain,
and its own Lake is the oracle. Each case first edits a control copy of the built template, and plain
Lake must rebuild it, so a replay verdict cannot pass on a Lake that never rebuilds.

Not owned here: save verdicts and refusals (`broker.save-verdict.*`), publication over obstructed or
linked outputs (`broker.publication.*`), output-hash invalidation and the CLI edit loop
(`test_installed_save.py`), and changed-source and cancelled saves (`test_save_finalization.py`).
"""

import hashlib
import json
import re
import shutil
from dataclasses import dataclass
from pathlib import Path

import pytest
from beam_test.preflight import SLOW_TOOLCHAIN_MARKERS, read_selector

pytestmark = pytest.mark.slow
ROOT = Path(__file__).resolve().parents[2]
# Parametrized at collection, so read here; `multi_toolchain_runtime` admits the same selectors.
TOOLCHAINS = [read_selector(ROOT, marker) for marker in SLOW_TOOLCHAIN_MARKERS]

LAKEFILE = """name = "w"
defaultTargets = ["W", "S"]

[[lean_lib]]
name = "W"

[[lean_lib]]
name = "S"
leanOptions = {weak.structuredSetup = true}
"""

TEMPLATE = {
    "W.lean": "import W.A\nimport W.ModuleB\n",
    "W/A.lean": "import W.B\n\ndef aVal : Nat := bVal\n",
    "W/B.lean": "def bVal : Nat := 1\n",
    "W/ModuleB.lean": (
        "module\n\n@[noinline] public def moduleBVal : Nat := 1\n\nprivate def moduleBPrivateVal : Nat := 4\n"
    ),
    "S.lean": "import S.Uses\n",
    "S/Option.lean": """import Lean.Data.Options

register_option structuredSetup : Bool := {
  defValue := false
  descr := "test-only structured setup option"
}
""",
    # The declaration exists only if Lake's `leanOptions` reached the elaborator.
    "S/Uses.lean": """import Lean.Elab.Command
import S.Option

open Lean Elab Command

elab "#structured_option_decl" : command => do
  if structuredSetup.get (← getOptions) then
    liftCoreM <| addDecl <| Declaration.defnDecl {
      name := `structuredOptionValue
      levelParams := []
      type := mkConst ``Nat
      value := mkNatLit 11
      hints := ReducibilityHints.opaque
      safety := DefinitionSafety.safe
    }

#structured_option_decl

def structuredSetupRevision : Nat := 1
""",
}


@dataclass(frozen=True)
class Case:
    module: str
    edit: tuple[str, str, str]
    command: str
    target: str
    check: str


CASES = {
    "ordinary": Case(
        "W.B",
        ("W/B.lean", "bVal : Nat := 1", "bVal : Nat := 2"),
        "close-save",
        "W.A",
        "import W.A\n\nexample : aVal = 2 := rfl\n",
    ),
    "module": Case(
        "W.ModuleB",
        ("W/ModuleB.lean", "moduleBVal : Nat := 1", "moduleBVal : Nat := 2"),
        "close-save",
        "W.ModuleB",
        "import W.ModuleB\n\nexample : moduleBVal = 2 := by\n  rfl\n",
    ),
    "leanOptions": Case(
        "S.Uses",
        ("S/Uses.lean", "Revision : Nat := 1", "Revision : Nat := 2"),
        "save",
        "S.Uses",
        "import S.Uses\n\n#check structuredOptionValue\nexample : structuredSetupRevision = 2 := rfl\n",
    ),
}


@pytest.fixture(scope="module", params=TOOLCHAINS)
def toolchain(request):
    return request.param


@pytest.fixture(scope="module")
def built_template(multi_toolchain_runtime, tmp_path_factory, toolchain):
    template = multi_toolchain_runtime.project(tmp_path_factory.mktemp("replay-template"), toolchain=toolchain)
    template.project(TEMPLATE, lakefile=LAKEFILE)
    return template.root


@pytest.fixture(scope="module")
def toolchain_context(multi_toolchain_runtime, tmp_path_factory, toolchain):
    """Query the toolchain's Lake/Lean versions once per toolchain instead of per case."""
    probe = multi_toolchain_runtime.project(tmp_path_factory.mktemp("replay-context"), toolchain=toolchain)
    probe.root.mkdir(parents=True, exist_ok=True)

    def observe(*args):
        return probe.lake_run(*args).stdout.strip()

    return {
        "toolchain": toolchain,
        "lake": observe("--version"),
        "lean": observe("env", "lean", "--version"),
        "leanRevision": observe("env", "lean", "--githash"),
    }


@pytest.fixture
def copy(multi_toolchain_runtime, built_template, toolchain, tmp_path):
    return lambda name: multi_toolchain_runtime.project(tmp_path / name, toolchain=toolchain, template=built_template)


def edit(project, case):
    path, old, new = case.edit
    source = project.root / path
    text = source.read_text(encoding="utf-8")
    assert old in text, (path, text)
    source.write_text(text.replace(old, new), encoding="utf-8")


def lake_jobs(project, case, log):
    """Build the case's target and return Lake's verbose job verbs for the edited module."""
    result = project.lake_run("build", "-v", case.target, check=False)
    log.write_text(result.stdout + result.stderr, encoding="utf-8")
    assert result.returncode == 0, log.read_text(encoding="utf-8")
    pattern = rf"\b(Replayed|Built|Building) {re.escape(case.module)}(?![\w.])"
    return set(re.findall(pattern, result.stdout + result.stderr))


def record_context(context, installation, packet):
    (packet / "context.json").write_text(json.dumps(context, indent=2) + "\n", encoding="utf-8")
    shutil.copyfile(installation / "manifest.json", packet / "installation-manifest.json")


def record_outputs(project, case, destination):
    """Hash Beam's outputs and keep its trace, hash and setup records; replay can rewrite them."""
    destination.mkdir()
    files = []
    parent, _, name = case.module.rpartition(".")
    for directory in (".lake/build/lib/lean", ".lake/build/ir"):
        for path in sorted((project.root / directory / parent.replace(".", "/")).glob(name + ".*")):
            relative = path.relative_to(project.root)
            stat = path.stat()
            files.append(
                {
                    "path": str(relative),
                    "sha256": hashlib.sha256(path.read_bytes()).hexdigest(),
                    "size": stat.st_size,
                    "mtimeNanos": stat.st_mtime_ns,
                }
            )
            if path.name.endswith((".trace", ".hash", ".setup.json")):
                (destination / relative).parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(path, destination / relative)
    (destination / "files.json").write_text(json.dumps(files, indent=2) + "\n", encoding="utf-8")


@pytest.mark.parametrize("kind", CASES)
def test_lake_replays_a_beam_save_instead_of_rebuilding(
    multi_toolchain_runtime, toolchain_context, copy, failure_evidence, kind
):
    case, packet = CASES[kind], failure_evidence

    control = copy("control")
    record_context(toolchain_context, multi_toolchain_runtime.root, packet)
    edit(control, case)
    jobs = lake_jobs(control, case, packet / "control.log")
    assert jobs & {"Built", "Building"} and "Replayed" not in jobs, ("plain Lake did not rebuild the edit", jobs)

    saved = copy("saved")
    edit(saved, case)
    try:
        with saved.owner():
            result = saved.ok(case.command, case.edit[0])
            (packet / "save.json").write_text(json.dumps(result, indent=2) + "\n", encoding="utf-8")
    finally:
        if (saved.root.parent / "owner").is_dir():
            shutil.copytree(saved.root.parent / "owner", packet / "owner")
    record_outputs(saved, case, packet / "before-replay")
    jobs = lake_jobs(saved, case, packet / "replay.log")
    assert jobs == {"Replayed"}, ("Lake did not replay Beam's save", jobs)

    (saved.root / "Check.lean").write_text(case.check, encoding="utf-8")
    saved.lake_run("env", "lean", "Check.lean")
