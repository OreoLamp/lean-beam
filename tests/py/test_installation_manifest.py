# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""The native manifest writer and installer validator agree with the checked-in corpus.

`tests/fixtures/installation-manifest-corpus.json` holds materialized records, so the Lean reader
(`installation.manifest.corpus`), the native writer and the native installer validator each read
one oracle and none runs another. This module owns the two native sides:

- the writer (`scripts/build-toolchain.cmake`) reproduces every corpus record, field for field
  except the per-build `buildId`, from the cases declared in `installation-manifest-contract.json`;
- the validator (`scripts/install-toolchain.cmake`, which runs `beam_validate_components` and
  `beam_manifest_path` from `scripts/toolchain-manifest.cmake`) accepts the records marked valid
  and refuses the rest before writing the destination.

Both run the real CMake scripts in script mode on a scratch checkout. No native Lean build is
needed: the writer's external tools (git, Lean, Lake, the built CLI) are replaced by a driver that
reports fixed values, and the validator's only tool is a stand-in `bin/lean --githash`.
"""

import copy
import hashlib
import json
import shutil
import subprocess
import sys
from pathlib import Path

import pytest
from beam_test.host_skips import host_skip
from beam_test.test_env import prepare_execution_environment

pytestmark = pytest.mark.component

ARTIFACT_BYTES = b"fixture artifact\n"
LICENSE_BYTES = b"fixture license\n"
REVISION = "2" * 40
SCRIPTS = ["build-toolchain.cmake", "install-toolchain.cmake", "toolchain-manifest.cmake"]


FIXTURES = Path(__file__).resolve().parents[1] / "fixtures"
CONTRACT = json.loads((FIXTURES / "installation-manifest-contract.json").read_text(encoding="utf-8"))
CORPUS = json.loads((FIXTURES / "installation-manifest-corpus.json").read_text(encoding="utf-8"))
CORPUS_BY_NAME = {case["name"]: case for case in CORPUS}


def without_build_id(record):
    """`buildId` is the only per-build field of a materialized record."""
    return {key: value for key, value in record.items() if key != "buildId"}


def test_corpus_declares_exactly_the_contract_cases():
    assert [(case["name"], case["valid"]) for case in CORPUS] == [(case["name"], case["valid"]) for case in CONTRACT]
    assert len({case["name"] for case in CONTRACT}) == len(CONTRACT), "duplicate manifest case IDs"
    assert {type(case["valid"]) for case in CONTRACT} == {bool}
    assert {case["valid"] for case in CONTRACT} == {True, False}


@pytest.fixture(scope="module")
def native_env(tmp_path_factory, pytestconfig):
    if shutil.which("cmake") is None:
        reason = "install cmake and put it on PATH"
    elif sys.platform != "linux":
        # The corpus is materialized with Linux artifact names (`libbeam_Beam_LSP.so`, no suffix).
        reason = f"the checked-in manifest corpus names Linux artifacts, not {sys.platform}"
    else:
        return prepare_execution_environment(tmp_path_factory.mktemp("native-env"))
    with pytestconfig.pluginmanager.getplugin("capturemanager").global_and_fixture_disabled():
        host_skip("installation-manifest-native", reason)
    pytest.skip(reason)


class Checkout:
    """A scratch Beam checkout holding copies of the CMake scripts and fixture artifacts."""

    def __init__(self, root, scripts_from, env):
        self.root = root / "source checkout"
        self.env = env
        (self.root / "scripts").mkdir(parents=True)
        for name in SCRIPTS:
            shutil.copy2(scripts_from / name, self.root / "scripts" / name)
        self.sdk = root / "SDK"
        (self.sdk / "bin").mkdir(parents=True)

    def place(self, relative, content):
        path = self.root / relative
        if not path.resolve().is_relative_to(self.root.resolve()):
            pytest.fail(f"manifest source {relative!r} escapes the scratch checkout")
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(content)

    def cmake(self, *arguments):
        return subprocess.run(
            ["cmake", *arguments], cwd=self.root.parent, env=self.env, capture_output=True, text=True, timeout=30
        )


# External tools of the writer, replaced by fixed answers. The Lake build itself is skipped (no
# OUTPUT_VARIABLE), because the fixture supplies the built artifacts.
WRITER_DRIVER = (
    r"""
function(execute_process)
  list(FIND ARGV OUTPUT_VARIABLE index)
  if(index EQUAL -1)
    return()
  endif()
  math(EXPR index "${index}+1")
  list(GET ARGV ${index} output)
  if(ARGV1 STREQUAL "git")
    set(value "1111111111111111111111111111111111111111")
  elseif(ARGV2 STREQUAL "--version")
    if(output STREQUAL "LAKE_VERSION")
      set(value "${FIXTURE_LAKE}")
    else()
      set(value "${FIXTURE_VERSION}")
    endif()
  elseif(ARGV2 STREQUAL "toolchain-build-info")
    set(value "{\"leanGithash\":\"${FIXTURE_REVISION}\",\"compiledLeanRevision\":\"${FIXTURE_REVISION}\","""
    r"""\"loadedLeanRevision\":\"${FIXTURE_REVISION}\",\"buildId\":\"${BEAM_BUILD_ID}\",\"sourceRevision\":\"${SOURCE_COMMIT}\"}")
  else()
    set(value "${FIXTURE_REVISION}")
  endif()
  set(${output} "${value}" PARENT_SCOPE)
endfunction()
include("${SCRIPT}")
"""
)

DIGEST_SCRIPT = r"""
include("${MANIFEST_SCRIPT}")
file(READ "${RECORD}" record)
beam_manifest_payload_hash("${record}" payload)
file(WRITE "${OUTPUT}" "${payload}")
"""


def build_with_native_writer(checkout):
    """Run the real writer and return the record it published."""
    # Version strings the writer must encode: quotes, backslashes, semicolons, non-ASCII, and every
    # ASCII control character 1..31 (a CMake list or JSON escape mistake changes the record).
    version = 'Lean fixture "quoted" \\stage; λ'
    lake = "Lake \\cache; " + "".join(chr(i) for i in range(1, 32)) + " end"
    for name in ["beam-cli", "beam-daemon", "lean-beam-mcp"]:
        checkout.place(f".lake/toolchain-build/bin/{name}", ARTIFACT_BYTES)
    checkout.place(".lake/toolchain-build/lib/libbeam_Beam_LSP.so", ARTIFACT_BYTES)
    checkout.place("LICENSE", LICENSE_BYTES)
    checkout.place("lakefile.lean", b"-- fixture\n")
    root = checkout.root.parent
    (root / "fixture.json").write_text(
        json.dumps({"version": version, "lake": lake, "revision": REVISION}), encoding="utf-8"
    )
    (root / "writer-driver.cmake").write_text(
        'file(READ "${FIXTURE}" fixture)\n'
        'string(JSON FIXTURE_VERSION GET "${fixture}" version)\n'
        'string(JSON FIXTURE_LAKE GET "${fixture}" lake)\n'
        'string(JSON FIXTURE_REVISION GET "${fixture}" revision)\n' + WRITER_DRIVER,
        encoding="utf-8",
    )
    result = checkout.cmake(
        f"-DLEAN_PREFIX={checkout.sdk}",
        f"-DFIXTURE={root / 'fixture.json'}",
        f"-DSCRIPT={checkout.root / 'scripts/build-toolchain.cmake'}",
        "-P",
        str(root / "writer-driver.cmake"),
    )
    assert result.returncode == 0, result.stdout + result.stderr
    return json.loads((checkout.root / ".lake/toolchain-build.json").read_text(encoding="utf-8"))


def payload_hash(checkout, record):
    """The production digest of a record's artifacts and components."""
    root = checkout.root.parent
    (root / "record.json").write_text(json.dumps(record), encoding="utf-8")
    (root / "digest.cmake").write_text(DIGEST_SCRIPT, encoding="utf-8")
    result = checkout.cmake(
        f"-DMANIFEST_SCRIPT={checkout.root / 'scripts/toolchain-manifest.cmake'}",
        f"-DRECORD={root / 'record.json'}",
        f"-DOUTPUT={root / 'digest.txt'}",
        "-P",
        str(root / "digest.cmake"),
    )
    assert result.returncode == 0, result.stdout + result.stderr
    return (root / "digest.txt").read_text(encoding="utf-8")


@pytest.fixture(scope="module")
def writer_record(tmp_path_factory, pytestconfig, native_env):
    """The production writer's record; every contract case derives from this one build."""
    checkout = Checkout(tmp_path_factory.mktemp("writer"), pytestconfig.rootpath / "scripts", native_env)
    return build_with_native_writer(checkout)


@pytest.mark.parametrize("case", CONTRACT, ids=lambda case: case["name"])
def test_native_writer_reproduces_the_corpus_record(case, tmp_path, pytestconfig, native_env, writer_record):
    checkout = Checkout(tmp_path, pytestconfig.rootpath / "scripts", native_env)
    record = copy.deepcopy(writer_record)
    # The contract case rewrites one artifact and its daemon reference; the digest then binds them.
    if "destination" in case:
        record["artifacts"][1]["destination"] = case["destination"].replace("@EXE@", "")
    if "source" in case:
        record["artifacts"][1]["source"] = case["source"].replace("@EXE@", "")
    if "reference" in case:
        record["components"]["targets"][0]["daemon"] = case["reference"].replace("@EXE@", "")
    record["payloadHash"] = payload_hash(checkout, record)

    assert without_build_id(record) == without_build_id(CORPUS_BY_NAME[case["name"]]["record"])


@pytest.mark.parametrize("case", CORPUS, ids=lambda case: case["name"])
def test_native_validator_accepts_and_refuses_the_corpus_records(case, tmp_path, pytestconfig, native_env):
    checkout = Checkout(tmp_path, pytestconfig.rootpath / "scripts", native_env)
    record = case["record"]
    contents = {hashlib.sha256(data).hexdigest(): data for data in (ARTIFACT_BYTES, LICENSE_BYTES)}
    # Every declared source exists with its declared hash, so only the record's own structure can
    # make the validator refuse it.
    for artifact in record["artifacts"]:
        if artifact["hash"] not in contents:
            pytest.fail(f"corpus artifact {artifact['source']!r} has a hash the fixture cannot reproduce")
        checkout.place(artifact["source"], contents[artifact["hash"]])
    checkout.place(".lake/toolchain-build.json", json.dumps(record).encode("utf-8"))
    lean = checkout.sdk / "bin/lean"
    lean.write_text(f"#!/bin/sh\nprintf '%s\\n' {REVISION}\n", encoding="utf-8")
    lean.chmod(0o755)
    destination = tmp_path / "installed toolchain"

    result = checkout.cmake(
        f"-DLEAN_PREFIX={checkout.sdk}",
        f"-DPREFIX={destination}",
        "-P",
        str(checkout.root / "scripts/install-toolchain.cmake"),
    )

    assert (result.returncode == 0) is case["valid"], result.stdout + result.stderr
    if case["valid"]:
        assert (destination / record["components"]["targets"][0]["daemon"]).is_file()
    else:
        assert not destination.exists()
