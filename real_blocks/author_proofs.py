"""Proof setups run exactly as shipped (24 Dec 2026, step 1b of the AFRA
lessons plan): the 20 Dec spike behind
extender/logs/author_proofs_wb2axip_as_shipped_2026-12-20.jsonl, made a tool
for any repo laid out like ZipCPU's (a setup's checker files beside its
.sby, its own files elsewhere).

For each setup, its first full-proof task (mode prove) is run as shipped
under a time limit and the verdict kept. Only a setup that passes as shipped
can become a stuck proof (stuck_proofs.py reads this log). Each block counts
once (the review of 23 Dec 2026), so a setup's other tasks are not run.

The setups: those the strict test rule keeps apart from every block
training may use (kept_apart.py), all for the test pool (his rule, 23 Dec
2026: the five ZipCPU repos are test only).

Run (free, on the laptop, after hwtools):
  caffeinate -i venv/bin/python real_blocks/author_proofs.py
then the stuck versions of the setups that passed:
  caffeinate -i venv/bin/python real_blocks/stuck_proofs.py --proofs <this log> \\
      --out extender/logs/stuck_proofs_from_zipcpu_test_pool_helpers_off_2026-12-24.jsonl \\
      --work runs/zipcpu_test_pool_stuck_proofs_2026-12-24
"""
from __future__ import annotations

import argparse
import json
import os
import re
import signal
import subprocess
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
for _p in (ROOT, ROOT / "initiator", ROOT / "training", HERE):
    if str(_p) not in sys.path:
        sys.path.insert(0, str(_p))
import kept_apart                                               # noqa: E402

KEPT = kept_apart.OUT
POOL = kept_apart.POOL
OUT = ROOT / "extender" / "logs" / "author_proofs_zipcpu_test_pool_as_shipped_2026-12-24.jsonl"
WORK = ROOT / "runs" / "zipcpu_test_pool_author_proofs_2026-12-24"
TIMEOUT_S = 1800                        # the wb2axip run's limit (20 Dec 2026)
SOURCE = "ZipCPU repos downloaded 23 Dec 2026 (open_source_rtl_zipcpu_test_pool_2026-12-23)"


def _sby(args, timeout=120):
    return subprocess.run(["sby", *args], capture_output=True, text=True,
                          timeout=timeout).stdout


def prove_tasks(sby):
    """[(task, depth)] of the setup's full-proof tasks, in its own order;
    task "" for a setup with no [tasks]."""
    out = []
    for task in _sby(["--dumptasks", str(sby)]).split() or [""]:
        cfg = _sby(["--dumpcfg", str(sby)] + ([task] if task else []))
        mode = re.search(r"^mode\s+(\w+)", cfg, re.M)
        depth = re.search(r"^depth\s+(\d+)", cfg, re.M)
        if mode and mode.group(1) == "prove":
            out.append((task, int(depth.group(1)) if depth else None))
    return out


def run_setup(block, sby, task, work, timeout):
    """One full-proof task run as shipped, in `work`: its record."""
    sby, work = Path(sby), Path(work)
    work.parent.mkdir(parents=True, exist_ok=True)
    depth = dict(prove_tasks(sby)).get(task)
    t0 = time.monotonic()
    p = subprocess.Popen(["sby", "-f", "-d", str(work), str(sby)] + ([task] if task else []),
                         stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                         start_new_session=True, cwd=sby.parent)
    try:
        log, _ = p.communicate(timeout=timeout)
        late = False
    except subprocess.TimeoutExpired:
        os.killpg(p.pid, signal.SIGKILL)
        log, _ = p.communicate()
        late = True
    status_file = work / "status"
    status = status_file.read_text().strip() if status_file.exists() else ""
    verdict = ("OUR_TIME_LIMIT" if late else
               status.split()[0] if status else f"rc{p.returncode}")
    return {"block": block, "task": task, "depth": depth, "verdict": verdict,
            "rc": p.returncode, "seconds": round(time.monotonic() - t0, 1),
            "status": status[:200], "sby": str(sby),
            "tail": [] if verdict == "PASS" else (log or "").strip().splitlines()[-8:],
            "time_limit_s": timeout}


def kept_setups(log, pool):
    """[(repo, sby path)] of the setups the strict test rule kept apart."""
    out = []
    for line in open(log):
        x = json.loads(line)
        if x.get("apart") is True:
            out.append((x["repo"], Path(pool) / x["setup"]))
    return out


def run_all(setups, out, work, workers, timeout, say=print):
    """run_setup for each (repo, sby path) not yet in `out`, one line each
    as it finishes. A setup with no full-proof task is recorded, not run."""
    out, work = Path(out), Path(work)
    done = set()
    if out.exists():
        done = {(r.get("repo"), r["block"]) for r in map(json.loads, open(out))}
    todo = [(repo, Path(sby)) for repo, sby in setups if (repo, Path(sby).stem) not in done]
    out.parent.mkdir(parents=True, exist_ok=True)
    lock = threading.Lock()

    def one(item):
        repo, sby = item
        tasks = prove_tasks(sby)
        if not tasks:
            rec = {"block": sby.stem, "task": None, "depth": None,
                   "verdict": "NO_FULL_PROOF", "seconds": 0.0, "sby": str(sby), "tail": []}
        else:
            task = tasks[0][0]
            rec = run_setup(sby.stem, sby, task, work / f"{repo}__{sby.stem}__{task or 'default'}",
                            timeout)
        rec.update(repo=repo, pool="test", source=SOURCE)
        with lock:
            with open(out, "a") as fh:
                fh.write(json.dumps(rec) + "\n")
        return rec

    recs = []
    with ThreadPoolExecutor(max(1, workers)) as ex:
        futures = [ex.submit(one, item) for item in todo]
        for k, f in enumerate(as_completed(futures), 1):
            rec = f.result()
            recs.append(rec)
            say(f"[{k}/{len(todo)}] {rec['repo']}/{rec['block']} {rec['task'] or ''}: "
                f"{rec['verdict']} ({rec['seconds']} s)")
    return recs


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--kept", default=str(KEPT), help="the kept-apart check's log")
    ap.add_argument("--pool", default=str(POOL))
    ap.add_argument("--out", default=str(OUT))
    ap.add_argument("--work", default=str(WORK))
    ap.add_argument("--workers", type=int, default=4)
    ap.add_argument("--timeout", type=int, default=TIMEOUT_S)
    args = ap.parse_args(argv)
    from run import Spinner                                     # noqa: E402
    setups = kept_setups(args.kept, args.pool)
    print(f"{len(setups)} setups kept apart; each one's first full proof runs as "
          f"shipped (up to {args.timeout} s)", flush=True)
    state = {"n": 0}

    with Spinner(lambda: f"{state['n']}/{len(setups)} setups run") as spin:
        def say(text):
            state["n"] += 1
            spin.say(text)
        recs = run_all(setups, args.out, args.work, args.workers, args.timeout, say=say)
    passed = sum(r["verdict"] == "PASS" for r in recs)
    print(f"{passed} of {len(recs)} passed as shipped; results in {args.out}", flush=True)


if __name__ == "__main__":
    main()
