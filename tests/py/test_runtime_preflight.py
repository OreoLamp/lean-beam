# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

import errno
import json
import os
from pathlib import Path

import pytest
from beam_test.fixture_files import link_or_copy
from beam_test.preflight import require_alternate_target, require_installation, require_pinned_sdk

pytestmark = pytest.mark.unit


@pytest.fixture
def installation(tmp_path):
    root = tmp_path / "with spaces"
    root.mkdir()
    for name in ("wrapper", "lean", "daemon", "plugin"):
        path = root / name
        path.touch()
        path.chmod(0o755)
    (root / "manifest.json").write_text(
        json.dumps(
            {
                "components": {
                    "targets": [{"toolchain": "fixture-sdk", "lean": "lean", "daemon": "daemon", "plugin": "plugin"}]
                }
            }
        ),
        encoding="utf-8",
    )
    return root


def test_installation_resolves_relative_to_the_invoking_directory(installation):
    root = require_installation(Path(installation.name), ["fixture-sdk"], ["wrapper"], cwd=installation.parent)
    assert root == installation.resolve()


def test_missing_installation_names_persistent_and_temporary_recovery():
    with pytest.raises(SystemExit) as error:
        require_installation(None, ["fixture-sdk"], ["wrapper"])
    assert str(error.value) == (
        "Set BEAM_TEST_INSTALLATION to a complete installation built for fixture-sdk. "
        "See docs/TESTING.md#persistent-test-installations for persistent test installations. "
        "To run the Slow workflows with a temporary installation, use `python3 scripts/beam-test.py slow`."
    )


def test_missing_installation_target_names_the_required_sdk(installation):
    with pytest.raises(SystemExit, match=r"must declare exactly one runtime for missing-sdk"):
        require_installation(installation, ["missing-sdk"], ["wrapper"])


def test_unusable_installation_target_names_its_missing_file(installation):
    (installation / "plugin").unlink()
    with pytest.raises(SystemExit, match=r"Missing plugin .* for fixture-sdk"):
        require_installation(installation, ["fixture-sdk"], ["wrapper"])


@pytest.mark.parametrize(("plugin", "missing"), [("plugin", False), ("missing-alternate-plugin", True)])
def test_wrapper_drift_selects_and_validates_the_other_manifest_runtime(installation, plugin, missing):
    manifest = installation / "manifest.json"
    record = json.loads(manifest.read_text(encoding="utf-8"))
    record["components"]["targets"].append(
        {"toolchain": "different-sdk", "lean": "lean", "daemon": "daemon", "plugin": plugin}
    )
    manifest.write_text(json.dumps(record), encoding="utf-8")
    if missing:
        with pytest.raises(SystemExit, match=r"Missing plugin .* for different-sdk"):
            require_alternate_target(installation, "fixture-sdk")
    else:
        assert require_alternate_target(installation, "fixture-sdk") == "different-sdk"


def test_wrapper_drift_requires_a_distinct_manifest_target(installation):
    with pytest.raises(SystemExit, match="lacks an alternate runtime for the wrapper drift case"):
        require_alternate_target(installation, "fixture-sdk")


def test_pinned_sdk_is_selected_from_the_store_without_path_tools(tmp_path, monkeypatch):
    marker = tmp_path / "lean-toolchain"
    marker.write_text("leanprover/lean4:v4.36.0\n", encoding="utf-8")
    sdk = tmp_path / "elan/toolchains/leanprover--lean4---v4.36.0"
    (sdk / "bin").mkdir(parents=True)
    for binary in ("lean", "lake"):
        path = sdk / "bin" / binary
        path.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        path.chmod(0o755)
    monkeypatch.setenv("ELAN_HOME", str(tmp_path / "elan"))
    monkeypatch.setenv("PATH", str(tmp_path / "no-tools"))
    assert require_pinned_sdk(marker) == sdk.resolve()


@pytest.mark.parametrize("failure", ["empty", "missing-lake", "non-executable-lean"])
def test_pinned_sdk_rejects_an_incomplete_toolchain_with_recovery(failure, tmp_path, monkeypatch):
    selector = "leanprover/lean4:v4.36.0"
    marker = tmp_path / "lean-toolchain"
    marker.write_text(selector + "\n", encoding="utf-8")
    sdk = tmp_path / "elan/toolchains/leanprover--lean4---v4.36.0"
    sdk.mkdir(parents=True)
    if failure != "empty":
        (sdk / "bin").mkdir()
        lean = sdk / "bin/lean"
        lean.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        lean.chmod(0o644 if failure == "non-executable-lean" else 0o755)
        if failure != "missing-lake":
            lake = sdk / "bin/lake"
            lake.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            lake.chmod(0o755)
    monkeypatch.setenv("ELAN_HOME", str(tmp_path / "elan"))
    with pytest.raises(SystemExit) as error:
        require_pinned_sdk(marker)
    message = str(error.value)
    assert selector in message
    assert f"elan toolchain install {selector}" in message


def test_pinned_sdk_follows_a_valid_store_link(tmp_path, monkeypatch):
    selector = "leanprover/lean4:v4.36.0"
    marker = tmp_path / "lean-toolchain"
    marker.write_text(selector, encoding="utf-8")
    store = tmp_path / "elan/toolchains"
    real_sdk = tmp_path / "sdk"
    (real_sdk / "bin").mkdir(parents=True)
    for binary in ("lean", "lake"):
        path = real_sdk / "bin" / binary
        path.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        path.chmod(0o755)
    store.mkdir(parents=True)
    (store / "leanprover--lean4---v4.36.0").symlink_to(real_sdk, target_is_directory=True)
    monkeypatch.setenv("ELAN_HOME", str(tmp_path / "elan"))
    assert require_pinned_sdk(marker) == real_sdk.resolve()


@pytest.mark.parametrize("reason", [errno.EXDEV, errno.EOPNOTSUPP])
def test_fixture_copy_falls_back_when_links_are_unavailable(tmp_path, monkeypatch, reason):
    source, destination = tmp_path / "source", tmp_path / "destination"
    source.write_bytes(b"fixture payload")

    def unavailable(*_):
        raise OSError(reason, os.strerror(reason))

    monkeypatch.setattr(os, "link", unavailable)
    link_or_copy(source, destination)
    assert destination.read_bytes() == b"fixture payload"
    assert not destination.samefile(source)
