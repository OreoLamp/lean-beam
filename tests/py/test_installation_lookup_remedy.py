# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""The lookup remedy is a POSIX command line that runs the source installer exactly.

The Lean `installation.lookup.remedy` case owns the remedy's content rules; this case owns that the
emitted text, executed by a shell in a checkout, passes the exact install root and the complete
target set to the installer despite quotes in every path and name.
"""

import os
import subprocess

import pytest
from beam_test.fixture_files import write_stub_command
from beam_test.json_wire import decode_json

pytestmark = [pytest.mark.component, pytest.mark.skipif(os.name != "posix", reason="the remedy is a POSIX command")]


def test_remedy_command_runs_the_source_installer_with_the_exact_root_and_targets(
    tmp_path, checkout_binary, execution_env, require_host_tool
):
    require_host_tool("bash", "installation-lookup-remedy")
    recipe = subprocess.run(
        [checkout_binary("beam-installation-construction-fixture"), "lookup-remedy", tmp_path],
        cwd=tmp_path,
        env=execution_env,
        check=True,
        capture_output=True,
        timeout=30,
    )
    remedy = decode_json(recipe.stdout)
    # Execute only a stand-in source installer that records its root and arguments.
    checkout = tmp_path / "Beam checkout's"
    installer = (
        "import os, sys\n"
        "with open('remedy-arguments', 'wb') as out:\n"
        "    for value in [os.environ.get('BEAM_INSTALL_ROOT', ''), *sys.argv[1:]]:\n"
        "        out.write(os.fsencode(value) + b'\\0')\n"
    )
    write_stub_command(checkout / "scripts", "install-beam.sh", installer)

    executed = subprocess.run(
        ["bash", "-c", remedy["command"]], cwd=checkout, env=execution_env, capture_output=True, timeout=15
    )

    assert executed.returncode == 0, executed
    arguments = (checkout / "remedy-arguments").read_bytes().split(b"\0")
    assert arguments.pop() == b"", arguments
    assert [argument.decode("utf-8") for argument in arguments] == [
        str(tmp_path / "install root's"),
        "--toolchain",
        "leanprover/lean4:v4.35.0",
        "--custom-toolchain",
        "retained'alias",
        "--custom-toolchain",
        "requested'alias",
    ]
