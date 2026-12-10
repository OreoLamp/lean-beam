# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Admission of pinned SDKs and staged installations, from explicit host stores."""

import json

import pytest
from beam_test.scratch import write_placeholder_executable
from beam_test.sdk import admit_installation, admit_pinned_sdk, exe

SELECTOR = "leanprover/lean4:v4.36.0"


@pytest.fixture
def installation(tmp_path):
    root = tmp_path / "with spaces"
    root.mkdir()
    for name in ("wrapper", "lean", "daemon", "plugin"):
        write_placeholder_executable(root / name)
    target = {"toolchain": "fixture-sdk", "lean": "lean", "daemon": "daemon", "plugin": "plugin"}
    (root / "manifest.json").write_text(json.dumps({"components": {"targets": [target]}}), encoding="utf-8")
    return root


def test_installation_admits_each_requested_runtime(installation):
    assert admit_installation(installation, ["fixture-sdk"], ["wrapper"])["fixture-sdk"]["lean"] == "lean"


def test_missing_installation_target_names_the_required_sdk(installation):
    with pytest.raises(SystemExit, match=r"must declare exactly one runtime for missing-sdk"):
        admit_installation(installation, ["missing-sdk"], ["wrapper"])


def test_unusable_installation_target_names_its_missing_file(installation):
    (installation / "plugin").unlink()
    with pytest.raises(SystemExit, match=r"Missing plugin .* for fixture-sdk"):
        admit_installation(installation, ["fixture-sdk"], ["wrapper"])


def test_pinned_sdk_is_selected_from_the_store_without_path_tools(tmp_path):
    sdk = tmp_path / "elan/toolchains/leanprover--lean4---v4.36.0"
    for binary in ("lean", "lake"):
        write_placeholder_executable(sdk / "bin" / exe(binary))
    assert (
        admit_pinned_sdk(SELECTOR, {"ELAN_HOME": str(tmp_path / "elan"), "PATH": str(tmp_path / "no-tools")})
        == sdk.resolve()
    )


@pytest.mark.parametrize(
    "failure", ["empty", "missing-lake", pytest.param("non-executable-lean", marks=pytest.mark.on("posix"))]
)
def test_pinned_sdk_rejects_an_incomplete_toolchain_with_recovery(failure, tmp_path):
    sdk = tmp_path / "elan/toolchains/leanprover--lean4---v4.36.0"
    sdk.mkdir(parents=True)
    if failure != "empty":
        lean = write_placeholder_executable(sdk / "bin" / exe("lean"))
        if failure == "non-executable-lean":
            lean.chmod(0o644)
        if failure != "missing-lake":
            write_placeholder_executable(sdk / "bin" / exe("lake"))
    with pytest.raises(SystemExit) as error:
        admit_pinned_sdk(SELECTOR, {"ELAN_HOME": str(tmp_path / "elan")})
    assert SELECTOR in str(error.value)
    assert f"elan toolchain install {SELECTOR}" in str(error.value)


def test_pinned_sdk_follows_a_valid_store_link(tmp_path, symlinks):
    store = tmp_path / "elan/toolchains"
    real_sdk = tmp_path / "sdk"
    for binary in ("lean", "lake"):
        write_placeholder_executable(real_sdk / "bin" / exe(binary))
    store.mkdir(parents=True)
    (store / "leanprover--lean4---v4.36.0").symlink_to(real_sdk, target_is_directory=True)
    assert admit_pinned_sdk(SELECTOR, {"ELAN_HOME": str(tmp_path / "elan")}) == real_sdk.resolve()
