"""The weekly model test's two halves: pick the designs, report the result
(29 Dec 2026; model_check.sh runs them on Cannon).

The designs come from the evidence on the sprint's branch at GitHub, read
without switching this copy of the repo to that branch. Only the standard
library is used, so a login node can run it.
"""
import hashlib
import io
import json
import random
import re
import subprocess
import sys
import tarfile
from collections import Counter
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent
BRANCH = "synthlab-sprint"
DESIGNS = 50
WHERE = "synthlab/evidence"
LOG = "proven_with_its_facts.log"


def sha(text):
    return hashlib.sha256(text.encode()).hexdigest()


def _git(root, *args, text=True):
    return subprocess.run(["git", *args], cwd=root, check=True,
                          stdout=subprocess.PIPE, text=text).stdout


def _files(root, names):
    """{path: text} of these files on the branch just fetched."""
    if not names:
        return {}
    raw = _git(root, "archive", "FETCH_HEAD", *names, text=False)
    with tarfile.open(fileobj=io.BytesIO(raw)) as tar:
        return {m.name: tar.extractfile(m).read().decode()
                for m in tar if m.isfile()}


def pick(root, name, n=DESIGNS):
    """`n` HARD designs drawn at random, written to runs/model_check/<name>/
    as serve_and_judge_tries.sbatch reads them."""
    root = Path(root)
    _git(root, "fetch", "-q", "origin", BRANCH)
    listed = _git(root, "ls-tree", "-r", "--name-only", "FETCH_HEAD",
                  WHERE + "/").split("\n")
    summaries = _files(root, [p for p in listed if p.endswith("/summary.json")])
    hard = sorted(p.rsplit("/", 1)[0] for p, text in summaries.items()
                  if json.loads(text).get("hard") is True)
    if not hard:
        sys.exit(f"there is no HARD design on {BRANCH} yet; nothing was sent")
    drawn = random.sample(hard, min(n, len(hard)))
    files = _files(root, [f"{d}/{f}" for d in drawn
                          for f in ("given.json", LOG)])
    rows, times = [], []
    for d in drawn:
        summary = json.loads(summaries[f"{d}/summary.json"])
        row = json.loads(files[f"{d}/given.json"])["row"]
        if sha(row["verilog"]) != summary["design_sha256"]:
            sys.exit(f"{row['id']}: its design is not the one its checks were "
                     "made on; nothing was sent")
        rows.append({**row, "made_by": summary["made_by"]["by"]})
        # our own facts were proven within this limit, so three times it is
        # enough for the model's (model_tries.py REHEARSAL_TIMES)
        limit = re.search(r"^timeout (\d+)$", files[f"{d}/{LOG}"], re.M)
        times.append({"id": row["id"], "key": _key(row["verilog"]),
                      "solved": True, "grade_wall_s": float(limit.group(1))})
    folder = root / "runs" / "model_check" / name
    folder.mkdir(parents=True)
    for file, lines in (("designs.jsonl", map(json.dumps, rows)),
                        ("times.jsonl", map(json.dumps, times)),
                        ("ids.txt", (r["id"] for r in rows))):
        (folder / file).write_text("".join(f"{x}\n" for x in lines))
    return folder


def _key(verilog):
    """As extender/all_designs.py key_of; model_tries.py compares the two."""
    return hashlib.sha1(
        re.sub(r"\s+", " ", verilog).strip().encode()).hexdigest()[:12]


def _lines(path):
    return ([json.loads(x) for x in path.read_text().splitlines() if x.strip()]
            if path.exists() else [])


def over(folder):
    ids = {r["id"] for r in _lines(Path(folder) / "designs.jsonl")}
    return ids <= {t["id"] for t in _lines(Path(folder) / "tries.jsonl")}


def report(folder):
    folder = Path(folder)
    rows = _lines(folder / "designs.jsonl")
    got = {}
    for t in _lines(folder / "tries.jsonl"):
        got.setdefault(t["id"], t)
    if not got:
        return "The test has not started: no answer is in yet."
    if not over(folder):
        return f"{len(got)} of {len(rows)} tried so far; no result yet."

    def failed(some):
        return sum(not got[r["id"]]["solved"] for r in some)
    f, n = failed(rows), len(rows)
    said = [f"The model failed {f} of {n} HARD designs ({f / n:.0%}) in one "
            f"try each; it solved {n - f}."]
    for by in sorted({r["made_by"] for r in rows}):
        some = [r for r in rows if r["made_by"] == by]
        said.append(f"  made by the {by}: failed {failed(some)} of {len(some)}")
    tiers = Counter("unread" if t["malformed"] else t["tier"]
                    for t in got.values())
    said.append(f"Among the failures: answers that could not be read: "
                f"{tiers['unread']}; the check ran out of time on "
                f"{tiers['TIMEOUT']}.")
    return "\n".join(said)


if __name__ == "__main__":
    what, name = sys.argv[1:3]
    if what == "pick":
        count = len(_lines(pick(ROOT, name) / "designs.jsonl"))
        print(f"picked {count} HARD designs at random from {BRANCH}")
    elif what == "over":
        sys.exit(0 if over(name) else 1)
    else:
        print(report(name))
