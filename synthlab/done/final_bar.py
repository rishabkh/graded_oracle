#!/usr/bin/env python3
"""The final hard set: which HARD designs also stand when pdr gets 10
minutes instead of 60 seconds (rule 3 of DEFINITION.md).

It asks pdr about every claim in synthlab/evidence/ and writes, for each, the
full log and a summary.json into synthlab/final_hard_set/<design>/. The
evidence itself stays as it is. Run it again after a stop: only designs with no
answer yet are asked. About 20 minutes a design (10, and 3 more tries of a
third of that), as many at once as the machine has cores.
"""
import argparse
import json
import os
import platform
import sys
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import checks                                                    # noqa: E402
import score                                                     # noqa: E402
from run import Spinner                                          # noqa: E402


def saved(folder, design):
    """The answer already there for this very design, or None."""
    try:
        s = json.loads((folder / "summary.json").read_text())
    except (OSError, ValueError):
        return None
    return s["passes"] if s["design_sha256"] == design else None


def one(claim, out, work):
    """True: it stands. False: pdr solves it. None: no answer."""
    if score.evidence_problems(claim):
        return None
    summary, given = score._load(claim)
    folder, design = out / claim.name, summary["design_sha256"]
    said = saved(folder, design)
    if said is not None:
        return said
    got = checks.too_hard_for_pdr(given["row"], work, score.FINAL_S)
    if got.ok is None:
        print(f"{claim.name}: {got.why}", file=sys.stderr)
        return None
    folder.mkdir(parents=True, exist_ok=True)
    for old in folder.iterdir():
        old.unlink()
    for name, text in got.logs.items():
        (folder / f"{name}.log").write_text(text)
    (folder / "summary.json").write_text(json.dumps({
        "id": claim.name, "passes": got.ok, "why": got.why,
        "bar": score.bar(score.FINAL_S), "design_sha256": design,
        "pdr": got.numbers,
        "logs": {f"{n}.log": score._sha(t) for n, t in got.logs.items()},
        "checker": score.checker(), "tools": score.tools(),
        "machine": {"system": platform.platform(), "cpu": score.cpu(),
                    "cores": os.cpu_count(),
                    "checks_at_once_at_most": score.cores()},
        "saved": datetime.now(timezone.utc).isoformat(timespec="seconds"),
    }, indent=1) + "\n")
    return got.ok


def run(evidence, out, work, workers=None):
    claims = sorted(p.parent for p in Path(evidence).glob("*/summary.json"))
    got, at = {"pass": [], "solved": [], "no answer": []}, {"done": 0}
    Path(work).mkdir(parents=True, exist_ok=True)

    def ask(claim):
        said = one(claim, Path(out), Path(work))
        at["done"] += 1
        return said
    with Spinner(lambda: f"pdr, 10 minutes and 3 tries more: {at['done']} of "
                         f"{len(claims)}"), \
            ThreadPoolExecutor(score.workers(workers)) as ex:
        for claim, said in zip(claims, ex.map(ask, claims)):
            got[{True: "pass", False: "solved", None: "no answer"}[
                said]].append(claim.name)
    return got


def main():
    p = argparse.ArgumentParser(
        prog="bash synthlab/done/final_bar.sh",
        description="Ask pdr for 10 minutes about every HARD design.")
    p.add_argument("--evidence", default="synthlab/evidence")
    p.add_argument("--out", default="synthlab/final_hard_set")
    p.add_argument("--work", default="runs/synthlab/final_bar")
    a = p.parse_args()
    got = run(a.evidence, a.out, a.work)
    print(f"{len(got['pass'])} HARD designs pass the final 10-minute bar; pdr "
          f"solves {len(got['solved'])} with more time; no answer for "
          f"{len(got['no answer'])}")
    for word in ("solved", "no answer"):
        if got[word]:
            print(f"{word}: {' '.join(got[word])}")


if __name__ == "__main__":
    main()
