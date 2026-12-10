# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""The lookup remedy is a POSIX command line that runs the source installer exactly.

The Lean `installation.lookup.remedy` case owns the remedy's content rules; this case owns that the
emitted text, executed by a shell in a checkout, passes the exact install root and the complete
target set to the installer despite quotes in every path and name.
"""

import pytest
from beam_test.json_wire import decode_json
from beam_test.scratch import write_stub_command

pytestmark = pytest.mark.on("posix")


def test_remedy_command_runs_the_source_installer_with_the_exact_root_and_targets(
    tmp_path, products, spawn, execution_env, bash
):
    command = [products("beam-installation-construction-fixture"), "lookup-remedy", tmp_path]
    recipe = spawn.run(command, cwd=tmp_path, env=execution_env, timeout=30)
    assert recipe.returncode == 0, recipe.stderr
    remedy = decode_json(recipe.stdout.encode())
    # Execute only a stand-in source installer that records its root and arguments.
    checkout = tmp_path / "Beam checkout's"
    installer = (
        "import os, sys\n"
        "with open('remedy-arguments', 'wb') as out:\n"
        "    for value in [os.environ.get('BEAM_INSTALL_ROOT', ''), *sys.argv[1:]]:\n"
        "        out.write(os.fsencode(value) + b'\\0')\n"
    )
    write_stub_command(checkout / "scripts", "install-beam.sh", installer)

    executed = spawn.run(["bash", "-c", remedy["command"]], cwd=checkout, env=execution_env, timeout=15)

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
