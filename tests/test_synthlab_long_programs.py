"""env.sh's in_pieces: a program of hours, run from a cloud session that ends
every command after 10 minutes (29 Dec 2026)."""
import os
import shutil
import signal
import subprocess
import time
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent


@pytest.fixture
def call(tmp_path):
    repo = tmp_path / "repo"
    (repo / "synthlab" / "done").mkdir(parents=True)
    shutil.copy(ROOT / "synthlab/done/env.sh", repo / "synthlab/done/env.sh")
    subprocess.run(["git", "init", "-q", str(repo)], check=True)
    (repo / "venv" / "bin").mkdir(parents=True)
    (repo / "venv" / "bin" / "python").symlink_to(shutil.which("python3"))
    stubs = tmp_path / "stubs"
    stubs.mkdir()
    (stubs / "yosys").write_text("#!/bin/sh\necho 'Yosys (sha1 b88b73a99'\n")
    (stubs / "yosys").chmod(0o755)

    def run(program, wait=60):
        return subprocess.run(
            ["bash", "-c", '. synthlab/done/env.sh; in_pieces job bash -c "$0"',
             program], cwd=repo, capture_output=True, text=True, timeout=60,
            env={**os.environ, "SYNTH_WAIT_S": str(wait),
                 "PATH": f"{stubs}:{os.environ['PATH']}"})
    run.repo = repo
    return run


def test_a_short_program_ends_with_its_own_words_and_code(call):
    r = call("echo done; exit 0")
    assert r.returncode == 0 and "done" in r.stdout
    r = call("echo two things are missing; exit 2")
    assert r.returncode == 2 and "missing" in r.stdout


def test_a_long_one_is_waited_for_again_and_started_once(call):
    program = "echo x >> started; for i in 1 2 3 4 5 6 7 8 9 10 11 12; do echo $i; " \
              "sleep 1; done; echo over"
    began = time.monotonic()
    r = call(program, wait=3)
    assert time.monotonic() - began < 8         # not the program's 12 s
    assert r.returncode == 3 and "STILL GOING" in r.stdout
    assert len(r.stdout.splitlines()) <= 3      # few words while it runs
    r = call(program)
    assert r.returncode == 0 and "over" in r.stdout
    assert (call.repo / "started").read_text() == "x\n"


def test_one_stopped_from_outside_says_so_and_can_be_started_again(call):
    program = "echo x >> started; sleep 25; echo over"
    assert call(program, wait=3).returncode == 3
    pid = int((call.repo / "runs/synthlab/pieces/job.pid").read_text())
    out = subprocess.run(["pgrep", "-P", str(pid)], capture_output=True,
                         text=True).stdout.split()
    for p in [pid, *map(int, out)]:
        os.kill(p, signal.SIGKILL)
    time.sleep(1)
    r = call("echo x >> started; echo over", wait=30)
    assert r.returncode == 0 and "over" in r.stdout
    assert (call.repo / "started").read_text() == "x\nx\n"
