# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Reject installation dependencies in Beam's shared execution modules."""

import re
from pathlib import Path

import pytest

pytestmark = pytest.mark.unit
REPO = Path(__file__).resolve().parents[2]
ROOTS = (
    "Beam.Version",
    "Beam.Runtime",
    "Beam.BuildInfo",
    "Beam.Broker.Config",
    "Beam.Cli.DaemonConfig",
    "Beam.Cli.DaemonManager",
    "Beam.Mcp.Projection",
    "Beam.Mcp.Protocol",
    "Beam.Mcp.Reporting",
    "Beam.Mcp.Server",
    "Beam.Mcp.StdioServer",
)
INSTALL_MODULES = ("Beam.Install", "Beam.Installation", "Beam.Cli.Installation", "Beam.Mcp.Application")
SHIPPED_ROOTS = ("Beam.Cli", "Beam.Broker.ServerMain", "Beam.Mcp.ServerMain", "Beam.LSP")


def violations_for(roots, forbidden):
    failures = []
    for root in roots:
        root_source = REPO / (root.replace(".", "/") + ".lean")
        if not root_source.is_file():
            raise FileNotFoundError(f"missing core module: {root_source}")
        pending = [(root, [root])]
        visited = set()
        while pending:
            module, chain = pending.pop()
            if module in visited:
                continue
            visited.add(module)
            if any(module == name or module.startswith(name + ".") for name in forbidden):
                failures.append(" -> ".join(chain))
                continue
            source = REPO / (module.replace(".", "/") + ".lean")
            if module.startswith("Beam.") and not source.is_file():
                failures.append("missing local module: " + " -> ".join(chain))
                continue
            if source.is_file():
                imports = re.findall(r"^(?:public[ \t]+)?import[ \t]+([^\n]+)", source.read_text(), re.MULTILINE)
                for line in imports:
                    pending.extend((name, [*chain, name]) for name in line.split("--", 1)[0].split())
    return failures


def assert_no_violations(failures):
    assert failures == [], "Installation dependencies leaked into core Beam:\n" + "\n".join(failures)


def test_shared_execution_modules_do_not_import_installation():
    assert_no_violations(violations_for(ROOTS, INSTALL_MODULES))


def test_shared_installation_modules_do_not_import_cli():
    roots = (
        "Beam.Installation.Lookup",
        "Beam.Installation.Manifest",
        "Beam.Installation.StandaloneLayout",
        "Beam.Installation.Bundled",
        "Beam.Mcp.Application",
        "Beam.Broker.ServerMain",
    )
    assert_no_violations(violations_for(roots, ("Beam.Cli",)))


def test_reporting_does_not_import_runtime_servers():
    forbidden = ("Beam.Broker.Server", "Beam.Mcp.Server", "Beam.Mcp.StdioServer", "Beam.Cli.DaemonManager")
    assert_no_violations(violations_for(("Beam.Mcp.Reporting",), forbidden))


def test_shipped_roots_do_not_import_source_installer():
    assert_no_violations(violations_for(SHIPPED_ROOTS, ("Beam.Install",)))
