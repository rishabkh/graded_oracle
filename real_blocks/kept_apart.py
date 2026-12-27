"""Is a test setup kept apart from the training problems? (step 1 of the
AFRA lessons plan, 24 Dec 2026)

AFRA's rule: a test design shares no module with a training problem, and no
test file is 80% or more alike to a training file, counting runs of 5
words. His decision 2 (24 Dec 2026): strict, except that the bus checkers
(the formal-only files next to a proof setup) count as part of the
question, not as shared modules: most setups are proven against other
versions of the same checkers. Callers pass a setup's own files only.

My calls (24 Dec 2026):
  - a module is shared by its name, or by its code under another name
    (comments, spaces and its own name left out; only for a module of 20
    words or more: tiny ones, such as an empty module, match by chance)
  - how alike two files are: the share of the smaller one's runs of 5 words
    (comments left out) found in the other, so a test file holding a whole
    training file counts too
  - a file with fewer than 20 runs of 5 words is judged by its modules
    alone: one that small matches a big file by chance

Used by stuck_proofs.py (the wb2axip split) and, run on its own, on the
ZipCPU test pool against every block training may use (wb2axip and
verilog-axi, step 4a of the plan).

Run (free, after hwtools):
  venv/bin/python real_blocks/kept_apart.py
"""
from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
from collections import defaultdict
from datetime import datetime, timezone
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
for _p in (ROOT, ROOT / "initiator", ROOT / "training", HERE):
    if str(_p) not in sys.path:
        sys.path.insert(0, str(_p))
import stuck_proofs as sp                                       # noqa: E402

MOST_ALIKE = 0.8
FEWEST_RUNS = 20
RUN = 5

SOURCES = ROOT.parent / "open_source_rtl_2026-10-28"
TRAINING_SOURCES = (SOURCES / "wb2axip" / "rtl", SOURCES / "verilog-axi" / "rtl")
POOL = ROOT.parent / "open_source_rtl_zipcpu_test_pool_2026-12-23"
OUT = ROOT / "extender" / "logs" / "zipcpu_test_pool_kept_apart_from_wb2axip_and_verilog_axi_2026-12-24.jsonl"

_MODULE = re.compile(r"\b(?:macro)?module\s+(?:automatic\s+|static\s+)?([A-Za-z_][\w$]*)")
_ENDMODULE = re.compile(r"\bendmodule\b")
_WORD = re.compile(r"[A-Za-z_][\w$]*|\d[\w']*|'[sS]?[bodhBODH][\w?]+|\S")


def module_codes(files):
    """{module: its code} over the files ({name: text}), comments dropped
    and spaces squeezed."""
    out = {}
    for text in files.values():
        masked, pos = sp._mask(text), 0
        while True:
            m = _MODULE.search(masked, pos)
            if not m:
                break
            e = _ENDMODULE.search(masked, m.end())
            if not e:
                break
            out.setdefault(m.group(1), " ".join(masked[m.start():e.end()].split()))
            pos = e.end()
    return out


def _nameless(code, name):
    """The module's code with its own name left out, or None for a module
    too small to compare by code."""
    if len(_WORD.findall(code)) < FEWEST_RUNS:
        return None
    return re.sub(r"\b(?:macro)?module\s+" + re.escape(name) + r"\b", "module _", code, count=1)


def runs(text):
    """The file's runs of RUN words, comments left out."""
    words = _WORD.findall(sp._mask(text))
    return {tuple(words[k:k + RUN]) for k in range(len(words) - RUN + 1)}


def index(training):
    """What apart() compares against, from [(label, {name: text})]: each
    training problem's own files."""
    names, codes, files = defaultdict(set), defaultdict(set), []
    for label, fs in training:
        for m, code in module_codes(fs).items():
            names[m].add(label)
            if _nameless(code, m) is not None:
                codes[_nameless(code, m)].add(label)
        for n, t in fs.items():
            r = runs(t)
            if len(r) >= FEWEST_RUNS:
                files.append((label, n, r))
    return {"names": names, "codes": codes, "files": files}


def apart(test_files, training, skip=None, most_alike=MOST_ALIKE):
    """What a test setup's own files ({name: text}) share with the training
    problems (an index()): {"apart": bool, "shared_modules": [{module, how:
    "name" or "code", training: [labels]}], "alike_files": [{file, training,
    training_file, likeness}]}, the most alike training file for each test
    file at or over most_alike. `skip`: a label never compared (itself)."""
    shared = []
    for m, code in sorted(module_codes(test_files).items()):
        by_name = sorted(training["names"].get(m, set()) - {skip})
        by_code = sorted(training["codes"].get(_nameless(code, m), set()) - {skip})
        if by_name:
            shared.append({"module": m, "how": "name", "training": by_name})
        elif by_code:
            shared.append({"module": m, "how": "code", "training": by_code})
    alike = []
    for n, t in sorted(test_files.items()):
        r = runs(t)
        if len(r) < FEWEST_RUNS:
            continue
        best = None
        for label, tn, tr in training["files"]:
            if label == skip:
                continue
            share = len(r & tr) / min(len(r), len(tr))
            if share >= most_alike and (best is None or share > best["likeness"]):
                best = {"file": n, "training": label, "training_file": tn,
                        "likeness": round(share, 3)}
        if best:
            alike.append(best)
    return {"apart": not shared and not alike, "shared_modules": shared, "alike_files": alike}


def reasons(got):
    """apart()'s findings in plain words."""
    out = []
    for s in got["shared_modules"]:
        where = ", ".join(s["training"])
        out.append(f"module {s['module']} is also in {where}" if s["how"] == "name"
                   else f"module {s['module']} has the same code as one in {where}")
    for a in got["alike_files"]:
        out.append(f"{a['file']} is {round(100 * a['likeness'])}% alike to "
                   f"{a['training_file']} ({a['training']})")
    return out


# ---------------------------------------------------------------- the ZipCPU pool

def source_files(folders):
    """[(label, {name: text})]: each Verilog file in these folders (and
    below) as its own training problem, labelled repo/file."""
    out = []
    for folder in folders:
        folder = Path(folder)
        for p in sorted(folder.rglob("*")):
            if p.suffix in (".v", ".sv") and p.is_file():
                out.append((f"{folder.parent.name}/{p.relative_to(folder)}",
                            {p.name: p.read_text(errors="replace")}))
    return out


def pool_setups(pool):
    """[(repo, sby path, first task or "")] for every proof setup in the pool."""
    out = []
    for sby in sorted(Path(pool).rglob("*.sby")):
        tasks = subprocess.run(["sby", "--dumptasks", str(sby)], capture_output=True,
                               text=True, timeout=120).stdout.split()
        out.append((sby.relative_to(pool).parts[0], sby, tasks[0] if tasks else ""))
    return out


def check_pool(pool, training, out, say=print):
    """apart() for each setup in the pool; one line each in `out`."""
    idx = index(training)
    Path(out).parent.mkdir(parents=True, exist_ok=True)
    lines = []
    for repo, sby, task in pool_setups(pool):
        line = {"repo": repo, "setup": str(Path(sby).relative_to(pool)), "task": task,
                "checked": datetime.now(timezone.utc).isoformat()}
        try:
            s = sp._setup(sby, task)
        except Exception as exc:               # a setup our reader cannot read
            line.update(apart=None, problem=f"{type(exc).__name__}: {exc}")
        else:
            got = apart(s["texts"], idx)
            line.update(own_files=[n for n, _ in s["own"]],
                        checker_files=[n for n, _ in s["checker"]],
                        reasons=reasons(got), **got)
        lines.append(line)
        with open(out, "a") as fh:
            fh.write(json.dumps(line) + "\n")
        say(f"{line['setup']}: " + ("kept apart" if line["apart"] else
                                     "could not be read: " + line["problem"]
                                     if line["apart"] is None else
                                     "; ".join(line["reasons"])))
    return lines


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--pool", default=str(POOL))
    ap.add_argument("--training", nargs="*", default=[str(p) for p in TRAINING_SOURCES],
                    help="folders of every block training may use")
    ap.add_argument("--out", default=str(OUT))
    args = ap.parse_args(argv)
    training = source_files(args.training)
    print(f"{len(training)} files training may use, from {', '.join(args.training)}")
    lines = check_pool(args.pool, training, args.out)
    kept = [x for x in lines if x["apart"]]
    print(f"\n{len(kept)} of {len(lines)} setups kept apart; results in {args.out}")


if __name__ == "__main__":
    main()
