"""One sby invocation. Never uses the GNU `timeout` binary (absent on
macOS; relying on it once turned every verification into a silent crash
masquerading as a verdict). Timeout layering: sby-native `timeout`
option (rc=8) is primary; a Python subprocess timeout is the outer guard
for a hung sby itself, reported as rc=None.
"""
from __future__ import annotations

import shutil
import subprocess
import time
import uuid
from dataclasses import dataclass, field
from pathlib import Path

DEFAULT_ENGINE = "smtbmc yices"
# ABC's IC3/PDR: unbounded proofs, no depth parameter, synthesizes its
# own inductive invariant. Used for the vacuity soundness check and the
# rc=4 second opinion.
PDR_ENGINE = "abc pdr"
OUTER_GUARD_FACTOR = 1.5
OUTER_GUARD_GRACE_S = 10


@dataclass
class SbyOutcome:
    rc: int | None
    duration_s: float
    workdir: Path
    log_text: str
    trace_paths: list[Path] = field(default_factory=list)
    engine: str = DEFAULT_ENGINE
    # the whole sby log on disk (None when sby never wrote one)
    log_path: Path | None = None


def sby_available() -> bool:
    return shutil.which("sby") is not None


# 26 Oct 2026, Rishab approved (change 3): extra [options] lines; the
# nothing-lost search turns traces off ("vcd off"), because abc found each
# loss in 0.01 s but rebuilding its trace ran past the 120 s limit on the
# real designs. The default writes exactly the text it wrote before.
# 14 Dec 2026 plan (task A1): extra [script] lines right after "prep". abc
# refuses a design with undefined bits; the prover reading tool reruns it
# with "setundef -anyseq". No extra lines writes the text it wrote before.
def make_sby_text(sv_name: str, top_module: str, mode: str, depth: int,
                  timeout_s: int, engine: str = DEFAULT_ENGINE,
                  options: tuple[str, ...] = (),
                  script_extra: tuple[str, ...] = ()) -> str:
    return "\n".join([
        "[options]",
        f"mode {mode}",
        f"depth {depth}",
        f"timeout {timeout_s}",
        *options,
        "",
        "[engines]",
        engine,
        "",
        "[script]",
        f"read -formal {sv_name}",
        f"prep -top {top_module}",
        *script_extra,
        "",
        "[files]",
        sv_name,
        "",
    ])


def run_sby(name: str, sv_path: Path, top_module: str, mode: str, depth: int,
            timeout_s: int, workdir_root: Path,
            engine: str = DEFAULT_ENGINE,
            options: tuple[str, ...] = (),
            script_extra: tuple[str, ...] = ()) -> SbyOutcome:
    rundir = Path(workdir_root) / f"{name}_{mode}_{uuid.uuid4().hex[:8]}"
    rundir.mkdir(parents=True)
    shutil.copy(sv_path, rundir / sv_path.name)
    sby_file = rundir / "job.sby"
    sby_file.write_text(
        make_sby_text(sv_path.name, top_module, mode, depth, timeout_s, engine,
                      options, script_extra))
    workdir = rundir / "job"

    start = time.monotonic()
    stdout = stderr = ""
    try:
        # cwd=rundir: sby resolves [files] entries relative to the process
        # CWD, not the .sby location.
        proc = subprocess.run(
            ["sby", "-f", "job.sby"],
            cwd=rundir,
            capture_output=True, text=True,
            timeout=OUTER_GUARD_FACTOR * timeout_s + OUTER_GUARD_GRACE_S)
        rc: int | None = proc.returncode
        stdout, stderr = proc.stdout or "", proc.stderr or ""
    except subprocess.TimeoutExpired as exc:
        rc = None
        stdout, stderr = _text(exc.stdout), _text(exc.stderr)
    duration = time.monotonic() - start
    # keep everything (8 Oct 2026): sby's own screen and error output were
    # never saved, and the error text is what tells a tool crash from a
    # verdict
    (rundir / "sby_stdout.txt").write_text(stdout)
    (rundir / "sby_stderr.txt").write_text(stderr)

    logfile = workdir / "logfile.txt"
    if logfile.exists():
        log_text = logfile.read_text()
    else:
        log_text = stderr
    traces = sorted(workdir.rglob("*.vcd")) if workdir.exists() else []
    return SbyOutcome(rc=rc, duration_s=duration, workdir=workdir,
                      log_text=log_text, trace_paths=traces, engine=engine,
                      log_path=logfile if logfile.exists() else None)


def _text(out) -> str:
    if out is None:
        return ""
    return out.decode(errors="replace") if isinstance(out, bytes) else out
