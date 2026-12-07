# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""A printed session remedy runs as printed and reaches the right installation (C6).

Remedy kinds and their argv are pure `cli.daemon-control.session-decisions`. What only an
installation shows is how the printed executable resolves. `DaemonManager.lean` prints two forms:

- a bare `lean-beam`, resolved through `PATH` (`wrapperSessionCommand`): the `noLiveSession`
  `serve` remedy, the `status` remedy of a refused `serve` over an existing descriptor and of a
  session-selector mismatch, and the owner's printed `stop` line;
- the owning installation's absolute `bin/lean-beam` (`installationSessionCommand`): the
  configuration-mismatch `stop`, the `sessionInstallationMismatch` control command, the
  `sessionShutdownUnconfirmed` `status`, and every `recover --generation`.

One case runs each form. Not owned here: the remedy texts and exact argv (pure and component
`test_cli_process.py` cases), and stopping across installations without a remedy
(`test_installation_entrypoints.py`).
"""

import os
import shutil

import pytest
from beam_test.installed_project import foreground_owner
from beam_test.json_wire import decode_json
from beam_test.process_tree import Process, still_running
from beam_test.process_watchdog import run_json_command

pytestmark = pytest.mark.integration


@pytest.fixture
def case(tmp_path, installed_runtime, pytestconfig):
    selector = (pytestconfig.rootpath / "lean-toolchain").read_text(encoding="utf-8").strip()
    project = installed_runtime.project(tmp_path, toolchain=selector)
    project.write({"lean-toolchain": selector + "\n", "lakefile.toml": 'name = "remedies"\n'})
    return project


def path_first(case, installation):
    return dict(case.env, PATH=str(installation.root / "bin") + os.pathsep + case.env["PATH"])


def run(argv, case, env):
    result, response = run_json_command(argv, cwd=case.root, env=env, timeout=60, scratch=case.env["TMPDIR"])
    return result, response


def remedy(response):
    command = response["error"]["data"]["remedy_command"]
    return [command["executable"], *command["arguments"]]


def test_a_bare_remedy_runs_through_path_and_reaches_the_installation_that_printed_it(case, installed_runtime):
    env = path_first(case, installed_runtime)
    selection = ["--root", case.root, "--session-dir", case.session_dir]
    result, refused = run([case.wrapper, *selection, "stats"], case, env)
    assert result.returncode == 3 and refused["error"]["code"] == "noLiveSession", (result, refused)
    serve = remedy(refused)
    assert serve[0] == "lean-beam" and serve[-1] == "serve", serve

    def stop(_owner):
        result, response = run([case.wrapper, *selection, "stop"], case, env)
        assert result.returncode == 0, (result, response)

    with foreground_owner(
        serve, session_dir=case.session_dir, cwd=case.root, env=env, logs=case.root.parent / "owner", stop=stop
    ) as owner:
        recorded = decode_json(owner.descriptor.read_bytes())["installationRoot"]
        assert recorded == str(installed_runtime.root.resolve()), recorded
        result, retried = run([case.wrapper, *selection, "stats"], case, env)
        assert result.returncode == 0 and retried["ok"] is True, (result, retried)


def test_an_absolute_remedy_reaches_its_owner_with_another_installation_first_on_path(
    case, installed_runtime, second_installation
):
    env = path_first(case, second_installation)
    with case.owner() as owner:
        daemon = Process.of(decode_json(owner.descriptor.read_bytes())["pid"])
        other = second_installation.root / "bin" / "lean-beam"
        selection = ["--root", case.root, "--session-dir", case.session_dir]
        result, refused = run([other, *selection, "stats"], case, env)
        assert result.returncode == 1 and refused["error"]["code"] == "setupError", (result, refused)
        stop = remedy(refused)
        assert stop[0] == str(installed_runtime.root.resolve() / "bin" / "lean-beam") and stop[-1] == "stop", stop
        assert shutil.which("lean-beam", path=env["PATH"]) == str(other), "the other installation is not first"
        result, stopped = run(stop, case, env)
        assert result.returncode == 0 and stopped["result"]["state"] == "stopping", (result, stopped)
        assert owner.process.wait(timeout=30) == 0, owner.evidence()
        assert not still_running([daemon], 30)
        assert not owner.descriptor.exists()
