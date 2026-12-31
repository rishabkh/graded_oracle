"""The sprint's kept designs, added to the best training set (31 Dec 2026).

Rishab: train and test on Cannon once the sprint has about 1,000 kept
designs, keeping every training rule. The designs are read from the branch
synthlab-sprint at GitHub: every scored batch, and the HARD designs of the
first three runs, which came along when the 7 days began again. This copy of
the repo stays on its own branch. A design is trained on only if:

- the labeler called it good or weak. Wrong ones hurt (30 Oct: hard 4.33 ->
  3.11, easy 10.44 -> 6.89), and one without a label is not known to be fine;
- the sprint's scorer said yes to each rule in MUST: made by GPT through the
  initiator or the extender, of a kind not set aside for tests, no tricks in
  its text, no copy. A design that is only too easy to be HARD is still used;
- its kind, asked again here, is not one of those set aside for tests. Without
  the whole list of them this tool stops and makes nothing;
- it is no copy of a design another run kept earlier. Runs that overlap can't
  see each other's designs, so the scorer's two comparisons (the whole text,
  and the logic behind each property) are made again here across runs;
- it is not on the kept-out list (kept_out_designs.py);
- its facts pass the benchmark's 1-step check (one_step.py), and the
  benchmark's checker can read them (build_sft.leave_out_unreadable). A check
  that ran out of time is no pass; run this again to ask those once more.

Of the designs that are left, 30 to 40% are memory designs, and 30 to 40% of
the HARD ones (31 Dec 2026, Rishab). A design is one only when its property
rests most directly on stored entries or a queue's pointers and counts, which
GPT was asked (synthlab/done/leans_on.py). Where there are too many of one sort, those
taken are of as many kinds as there are, and the rest are kept aside in a file
of their own. The best set's own designs are not counted.

The best set's file comes first, line for line, with its own held-back lines.
Every added design is asked with the benchmark's question, its facts as the
answer, and all of them are trained on (add_designs_to_set.add).

From the repo's folder:
  hwtools
  venv/bin/python training/sprint_training_set.py --count     # how many so far
  caffeinate -i venv/bin/python training/sprint_training_set.py
"""
import argparse
import hashlib
import json
import shutil
import sys
import threading
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from datetime import date
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
for _p in (HERE, ROOT, ROOT / "initiator", ROOT / "extender",
           ROOT / "synthlab" / "done"):
    sys.path.insert(0, str(_p))

import add_designs_to_set                                     # noqa: E402
import build_sft                                              # noqa: E402
import checks                                                 # noqa: E402
import kept_out_designs                                       # noqa: E402
import leans_on                                               # noqa: E402
import model_check                                            # noqa: E402
import one_step                                               # noqa: E402
import score                                                  # noqa: E402
from likeness import jaccard, windows                         # noqa: E402
from log_lines import read_log, start_on_a_fresh_line         # noqa: E402
from run import Spinner                                       # noqa: E402

BASE = ("extender/sft_train_good_weak_open_source_unlabeled_not_wrong_"
        "remaining_good_weak_2026-11-05.jsonl")
LOG = "extender/logs/one_step_synthlab_sprint_designs.jsonl"
MUST = ("made_by_gpt", "kind_allowed", "short_enough", "not_a_copy",
        "no_tricks", "input_rules", "new_logic")
HELD_OUT = "synthlab/done/held_out_kinds_as_codes.txt"
LEAST_KINDS = 100               # so many are set aside; fewer is half a list
TOO_ALIKE = 0.8                 # as synthlab/done/checks.py
# memory designs, of the designs added and of the HARD ones
LEAST_MEMORY, MOST_MEMORY = 0.3, 0.4
ANSWERED = ("INDUCTIVE", "NOT_INDUCTIVE")


def _rows(text):
    return [json.loads(line) for line in text.splitlines() if line.strip()]


# --- the kinds set aside for tests ------------------------------------------

def set_aside_kinds(root=ROOT):
    """Their codes, read by the filter that all designs go through (checks.py,
    catalog_kinds.py). Without the whole list nothing may be made: a design
    of such a kind could then be trained on."""
    codes = checks.held_out_codes(root / HELD_OUT) \
        if (root / HELD_OUT).is_file() else None
    if len(codes or ()) < LEAST_KINDS:
        sys.exit(f"the list of kinds set aside for tests ({HELD_OUT}) is "
                 f"missing or not whole: {len(codes or ())} of at least "
                 f"{LEAST_KINDS}. A design of such a kind could not be kept "
                 "out, so nothing was made")
    return codes | (checks.held_out_codes(root / "initiator" / "logs")
                    or set())


def kinds_of(row, rows):
    """The kinds asked for: a start's own, or those of every start a grown
    design comes from. None for one that is not known."""
    parents = [p for p in (row.get("parent"), row.get("parent2")) if p]
    if not parents:
        return [row.get("construct")]
    return [k for p in parents for k in (
        kinds_of(rows[p], rows) if p in rows else [None])]


# --- reading the sprint's branch -------------------------------------------

def collect(root=ROOT):
    """Every kept design, in the order the batches were scored: {run, row,
    label, kinds, answers: {rule: yes?}, shapes: the logic behind each
    property, hard, leans_on: "memory", "other" or None}."""
    git = model_check._git
    git(root, "fetch", "-q", "origin", model_check.BRANCH)
    names = git(root, "ls-tree", "-r", "--name-only", "FETCH_HEAD",
                "synthlab/batches/", "synthlab/evidence/",
                leans_on.EARLIER).splitlines()
    files = model_check._files(root, [
        n for n in names if n.startswith("synthlab/batches/")
        and n.endswith(("/designs.jsonl", "/labels.jsonl", "/logic.jsonl",
                        "/scores.json", "/leans_on.jsonl"))
        or n == leans_on.EARLIER])
    lean = leans_on.read(root / leans_on.EARLIER)
    lean.update(leans_on.answers(
        r for n, text in files.items()
        if n == leans_on.EARLIER or n.endswith("/leans_on.jsonl")
        for r in _rows(text)))
    files.pop(leans_on.EARLIER, None)
    runs = {n.split("/")[2]: json.loads(t) for n, t in files.items()
            if n.endswith("/scores.json")}
    out = _hard_from_before(root, names, {n.split("/")[2] for n in files})
    for run in sorted(runs, key=lambda r: (runs[r]["scored"], r)):
        def of(name):
            return _rows(files.get(f"synthlab/batches/{run}/{name}", ""))
        labels = {r["key"]: r.get("label") for r in of("labels.jsonl")}
        shapes = {r["id"]: [frozenset(s) for s in r["shapes"]]
                  for r in of("logic.jsonl")}
        rows = {r["id"]: r for r in of("designs.jsonl")}
        for i, row in rows.items():
            out.append({"run": run, "row": row, "label": labels.get(i),
                        "kinds": kinds_of(row, rows),
                        "answers": runs[run]["designs"].get(i, {}).get(
                            "answers", {}),
                        "shapes": shapes.get(i, []),
                        "hard": runs[run]["designs"].get(i, {}).get(
                            "hard") is True})
    return [{**d, "leans_on": lean.get(d["row"]["id"])} for d in out]


def _hard_from_before(root, names, runs):
    """The HARD designs whose run has no batch on the branch: the evidence
    says yes to every rule. Every later design was compared with them."""
    folders = sorted({n.rsplit("/", 1)[0] for n in names
                      if n.startswith("synthlab/evidence/") and not any(
                          n.split("/")[2].startswith(f"{r}_") for r in runs)})
    files = model_check._files(root, [f"{f}/{n}" for f in folders for n in
                                      ("given.json", "summary.json")])
    out = []
    for f in folders:
        if json.loads(files[f"{f}/summary.json"]).get("hard") is not True:
            continue
        given = json.loads(files[f"{f}/given.json"])
        row = given["row"]
        out.append({"run": row["id"].rsplit("_d", 1)[0], "row": row,
                    "label": (given.get("label") or {}).get("label"),
                    "kinds": given.get("kinds") or [],
                    "answers": dict.fromkeys(MUST, True), "shapes": [],
                    "hard": True})
    return out


# --- which of them may be trained on ---------------------------------------

def _alike(a, b):
    return len(a & b) / len(a | b) if a and b else 0.0


def _copy_of(d, earlier):
    """The id of a design of another run that `d` copies, or None: the whole
    text, or the logic behind every one of its properties."""
    others = [e for e in earlier if e["run"] != d["run"]]
    near = next((e for e in others if jaccard(d["windows"], e["windows"])
                 >= TOO_ALIKE), None)
    if near is None and d["shapes"]:
        found = [next((e for e in others if any(
            _alike(mine, theirs) >= TOO_ALIKE for theirs in e["shapes"])),
            None) for mine in d["shapes"]]
        near = found[0] if all(found) else None
    return near and near["row"]["id"]


def usable(designs, set_aside):
    """(the designs that may be trained on, {id: why not} of the others).
    `set_aside`: the codes of the kinds set aside for tests."""
    kept, out, earlier = [], {}, []
    for d in designs:
        d = dict(d, windows=windows(d["row"]["verilog"]))
        i, copied = d["row"]["id"], _copy_of(d, earlier)
        earlier.append(d)
        failed = next((r for r in MUST if d["answers"].get(r) is not True),
                      None)
        allowed = score.kinds_allowed(d["kinds"], set_aside).ok
        if allowed is not True:
            out[i] = "its kind is not known" if allowed is None \
                else "its kind is set aside for tests"
        elif d["label"] not in ("good", "weak"):
            out[i] = "labeled wrong" if d["label"] == "wrong" else "no label"
        elif failed:
            out[i] = f"the sprint's rule {failed}"
        elif copied:
            out[i] = f"a copy of {copied}"
        elif not kept_out_designs.leave_out([d["row"]]):
            out[i] = "on the kept-out list"
        else:
            kept.append(d)
    return kept, out


# --- 30 to 40% memory designs ----------------------------------------------

def _many_kinds_first(designs):
    """One of each kind, then a second of each, and so on."""
    seen, turn = Counter(), []
    for n, d in enumerate(designs):
        kind = (d["kinds"] or [None])[0]
        turn.append((seen[kind], n, d))
        seen[kind] += 1
    return [d for _, _, d in sorted(turn, key=lambda x: x[:2])]


def hold_the_mix(designs, least=LEAST_MEMORY, most=MOST_MEMORY):
    """(the designs to train on, those kept aside): `least` to `most` of all,
    and of the HARD ones, are memory designs. Without any memory design the
    others all stay: 30% of nothing would leave no file."""
    def sort(memory, hard):
        return _many_kinds_first([
            d for d in designs if (d["leans_on"] == "memory") is memory
            and d["hard"] is hard])

    def fit(memory, others, had=(0, 0)):
        """How many of each may be taken, `had` being among them already."""
        memory = max(had[0], min(memory, int(
            others * most / (1 - most) + 1e-9)))
        if memory:
            others = max(had[1], min(others, int(
                memory * (1 - least) / least + 1e-9)))
        return memory, others
    m_hard, o_hard = sort(True, True), sort(False, True)
    m_rest, o_rest = sort(True, False), sort(False, False)
    had = fit(len(m_hard), len(o_hard))
    m_hard, o_hard = m_hard[:had[0]], o_hard[:had[1]]
    m, o = fit(had[0] + len(m_rest), had[1] + len(o_rest), had)
    taken = {d["row"]["id"] for d in [*m_hard, *o_hard, *m_rest[:m - had[0]],
                                      *o_rest[:o - had[1]]]}
    return ([d for d in designs if d["row"]["id"] in taken],
            [d for d in designs if d["row"]["id"] not in taken])


def say_mix(words, designs):
    for what, of in (("kept", designs),
                     ("HARD", [d for d in designs if d["hard"]])):
        n = sum(d["leans_on"] == "memory" for d in of)
        asked = sum(d["leans_on"] is not None for d in of)
        if asked < len(of):
            print(f"{words}: {len(of) - asked} of {len(of)} {what} ones have "
                  "no answer yet on what their proof leans on")
        elif of:
            print(f"{words}: memory designs are {n} of {len(of)} "
                  f"({n / len(of):.0%}) {what} ones" + (
                      "" if LEAST_MEMORY <= round(n / len(of), 9)
                      <= MOST_MEMORY else ", not 30 to 40%"))


# --- the 1-step check ------------------------------------------------------

def _key(row):
    return hashlib.sha256(json.dumps(
        [row["verilog"], row["top_module"], row["invariants"]]
    ).encode()).hexdigest()


def one_step_answers(rows, log, workers, prove=None):
    """{id: what the 1-step check of its whole answer said}. Answers are
    added to `log`; a rerun asks only what has no yes or no there."""
    prove, log = prove or one_step.prove, Path(log)
    log.parent.mkdir(parents=True, exist_ok=True)
    have = {r["key"]: r["tier"] for r in read_log(log)[0]}
    todo = [r for r in rows if have.get(_key(r)) not in ANSWERED]
    start_on_a_fresh_line(log)
    work = log.parent / f"{log.stem}_proofs"
    work.mkdir(exist_ok=True)
    lock, done = threading.Lock(), [0]

    def one(row):
        try:
            got = prove(row, row["invariants"], work, depth=1, name=row["id"])
        except Exception as e:                  # a crash is not a verdict
            got = {"tier": "CRASH", "error": f"{type(e).__name__}: {e}"[:300]}
        line = {"id": row["id"], "key": _key(row), "dropped": -2,
                "n_clauses": len(row["invariants"]), "clause": None,
                "clock_edge_fix": True, **got}
        with lock:
            with log.open("a") as f:
                f.write(json.dumps(line) + "\n")
            have[line["key"]] = line["tier"]
            done[0] += 1
    with Spinner(lambda: f"1-step check: {done[0]} of {len(todo)}"), \
            ThreadPoolExecutor(workers) as ex:
        list(ex.map(one, todo))
    return {r["id"]: have[_key(r)] for r in rows}


def tools_ready():
    if shutil.which("sby") is None:
        sys.exit("sby is not on PATH: run `hwtools` first; nothing was made")
    if not one_step.fix_takes_effect():
        sys.exit("this yosys reads clocked assertions one step late "
                 "(one_step.py); nothing was made")


# --- the file --------------------------------------------------------------

def main(argv=None, root=ROOT, prove=None):
    p = argparse.ArgumentParser(description="The best training set plus the "
                                            "sprint's designs.")
    p.add_argument("--base", default=str(ROOT / BASE))
    p.add_argument("--out", default=str(
        ROOT / "extender" / "sft_train_best_set_plus_synthlab_sprint_designs_"
        f"{date.today()}.jsonl"))
    p.add_argument("--log", default=str(ROOT / LOG))
    p.add_argument("--workers", type=int, default=6)
    p.add_argument("--count", action="store_true",
                   help="say how many there are; check and write nothing")
    args = p.parse_args(argv)
    out = Path(args.out)
    if out.exists() and not args.count:
        sys.exit(f"{out} exists; nothing was written")
    set_aside = set_aside_kinds(root)

    with Spinner("reading the sprint's designs"):
        designs = collect(root)
        kept, left = usable(designs, set_aside)
    runs = len({d["run"] for d in designs})
    print(f"the sprint has {len(designs)} kept designs, from {runs} runs")
    for why, n in Counter(w.split(" of ")[0] for w in left.values()).items():
        print(f"  left out, {why}: {n}")
    print(f"{len(kept)} may be trained on, if their facts pass the 1-step "
          "check")
    say_mix("of these", kept)
    if args.count:
        return
    no_answer = sum(d["leans_on"] is None for d in kept)
    if no_answer:
        sys.exit(f"{no_answer} of {len(kept)} designs have no answer on what "
                 "their proof leans on, so 30 to 40% cannot be kept to: run "
                 "`venv/bin/python synthlab/done/leans_on.py --check` first "
                 "(about a cent a design); nothing was made")
    if prove is None:
        tools_ready()

    rows = [d["row"] for d in kept]
    tiers = one_step_answers(rows, args.log, args.workers, prove)
    text = Path(args.base).read_text()
    base = [line for line in text.splitlines() if line.strip()]
    results = {r["id"]: {-2: {"n_clauses": len(r["invariants"])}}
               for r in rows}
    passing = {i for i, tier in tiers.items() if tier == "INDUCTIVE"}
    _, report = add_designs_to_set.add(base, rows, results, passing)
    for i in report["failed"]:
        print(f"  left out, the 1-step check said {tiers[i]}: {i}")
    build_sft.say_left_out("designs", report["unreadable"])
    # last, so that what the checks left out is not counted
    gone = {*report["failed"], *(i for i, _ in report["unreadable"])}
    chosen, spare = hold_the_mix(
        [d for d in kept if d["row"]["id"] not in gone])
    added, _ = add_designs_to_set.add(base, [d["row"] for d in chosen],
                                      results, passing)
    aside = out.with_name(out.stem + "_kept_aside_for_the_mix.jsonl")
    if spare:
        aside.write_text("".join(json.dumps(d["row"]) + "\n" for d in spare))
        n = sum(d["leans_on"] == "memory" for d in spare)
        print(f"{len(spare)} designs are kept aside for the mix ({n} memory, "
              f"{len(spare) - n} other): {aside}")
    say_mix("in the file", chosen)
    out.write_text(text + ("" if text.endswith("\n") else "\n")
                   + "".join(line + "\n" for line in added))
    old, new = (add_designs_to_set.answer_chars(x) for x in (base, added))
    print(f"added {len(added)} designs to the best set's {len(base)}: "
          f"{len(added) / (len(base) + len(added)):.0%} of the examples, "
          f"{new / (old + new):.0%} of the answer text")
    print(f"-> {out}")


if __name__ == "__main__":
    main()
