# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Private save traces: the target Lake reads what the broker writes, and a failed write publishes nothing."""

import json
import resource
import signal
import subprocess

import pytest
from beam_test import processes
from beam_test.save_trace import check_target_lake_reads_trace


def test_repository_lake_reads_the_broker_trace(products, repo_sdk, execution_env, tmp_path):
    # The fixture's own trace-preparation rejections (unknown schema, occupied candidate, missing
    # parent, missing output) run first and must leave the trace the oracle then reads untouched.
    fixture = products("beam-lake-helper-client-fixture")
    check_target_lake_reads_trace(fixture, tmp_path / "trace", execution_env, [repo_sdk])


@pytest.mark.on("posix")
def test_failed_trace_write_is_reported_before_publication(products, execution_env, tmp_path):
    """A zero file-size limit fails the buffered write; the prior trace stays and the candidate is empty.

    The limit applies to a child process only, so this is a component case rather than a runtime one.
    """
    fixture = products("beam-lake-helper-client-fixture")
    root = tmp_path / "trace"
    prepared = processes.run([fixture, "save-trace-fixture", root], cwd=tmp_path, timeout=30, env=execution_env)
    assert prepared.returncode == 0, prepared.stderr
    prior = (root / "Saved.trace").read_bytes()
    candidate = root / "failed-trace/Saved.trace.candidate"
    candidate.parent.mkdir(mode=0o700)
    spec = json.loads((root / "spec.json").read_bytes())
    spec["tracePath"] = str(candidate)
    (root / "spec.json").write_text(json.dumps(spec), encoding="utf-8")

    def limit_file_size():
        signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
        resource.setrlimit(resource.RLIMIT_FSIZE, (0, 0))

    pipes = {"stdout": subprocess.PIPE, "stderr": subprocess.PIPE, "text": True}
    command = [fixture, "write-prepared-trace", root]
    with processes.Owned(command, cwd=tmp_path, preexec_fn=limit_file_size, env=execution_env, **pipes) as child:
        stdout, stderr = child.communicate(timeout=30)
    result = subprocess.CompletedProcess(command, child.returncode, stdout, stderr)
    assert result.returncode > 0, result
    assert candidate.is_file() and candidate.stat().st_size == 0, result
    assert (root / "Saved.trace").read_bytes() == prior
