"""Every training answer re-checked with the scoring rule, and trimmed to
the facts that rule needs (18 Dec 2026).

From the training-data review he pasted on 18 Dec ("do this"): "re-check
every training answer with the 1-step check" and "drop each planted fact
in turn, re-check, and train on the smallest set that still proves the
property". Under our one-try rule one bad fact sinks a whole answer, so a
fact the proof does not need only adds risk.

The benchmark judges an answer by one 1-step check of all its facts plus
the property; training/one_step.py makes that check (with the clock-edge
fix it agreed with EBMC on 5,044 checks). Our checker accepted each answer
at 20 steps. For each pair of a training file this tool:
  1. checks the whole answer at 1 step;
  2. if it passes, tries dropping its facts one at a time, longest first,
     and keeps a drop only when the rest still pass; then goes round again
     until a round drops nothing (a fact needed only to carry another can
     go once that other has gone). The last fact always stays.
Only the induction step runs (one_step.prove): every set tried is part of
an answer already proven true from reset, so the first state cannot
break it.

An answer that fails step 1 is left out of --out and named. One whose
check ran out of time or broke is kept as it is (the scorer allows 300 s,
this check 120 s), and a drop whose check ran out of time is not made.
--out holds the other rows in the same order, with the trimmed answers
and the same holdout marks. --log gets one line per pair, only ever
appended to (a rerun skips the pairs in it): what went, what stayed, and
`only_copies` - every kept fact only says two registers always match (the
review's duplicate-counter flag, for a lower weight later).

--check-only makes the 1-step check alone: passing answers keep every
fact. That is for the judge's own answers (training/
extra_answers_from_judge_tries.py), which the review asked to keep as the
judge wrote them.

  cd ~/Desktop/HarvardResearch/graded_oracle
  hwtools
  caffeinate -i venv/bin/python training/trim_answers.py \\
    --pairs extender/sft_train_<set>.jsonl \\
    --out extender/sft_train_<set>_trimmed_to_needed_facts_YYYY-MM-DD.jsonl \\
    --log extender/logs/trim_answers_<set>_YYYY-MM-DD.jsonl --workers 6

Each design's top module comes from the corpus files (--corpus; by default
every extender/**/corpus*.jsonl), found by the design's text. A pair whose
design is in none of them stops the run before anything is checked.
"""
import argparse
import json
import re
import sys
import threading
from collections import Counter
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
for _p in (ROOT, HERE, ROOT / "initiator", ROOT / "extender"):
    sys.path.insert(0, str(_p))
from all_designs import key_of                                   # noqa: E402
from run import Spinner                                          # noqa: E402
from hardness import registers                                   # noqa: E402
from log_lines import (read_log, start_on_a_fresh_line,          # noqa: E402
                       unreadable_note)
from one_step import prove                                       # noqa: E402
from solver_baseline import SOLVER_PROMPT                        # noqa: E402

_BEFORE, _AFTER = (part.replace("{{", "{").replace("}}", "}")
                   for part in SOLVER_PROMPT.split("{verilog}"))


def design_of(prompt):
    """The design text inside a solving question (SOLVER_PROMPT)."""
    if not (isinstance(prompt, str) and prompt.startswith(_BEFORE)
            and prompt.endswith(_AFTER)):
        raise ValueError("not a solving question (SOLVER_PROMPT)")
    return prompt[len(_BEFORE):len(prompt) - len(_AFTER)]


def trim(row, facts, work, check=None, check_only=False):
    """The 1-step check of `facts` on `row`, then the trim (not with
    check_only). Returns {"status": passes | fails | undecided, "full":
    the whole answer's tier, "kept", "dropped", "checks"}; kept keeps the
    answer's order."""
    check = check or prove
    n = {"checks": 0}

    def tier(subset):
        n["checks"] += 1
        return check(row, list(subset), work, depth=1,
                     name=f"t{n['checks']}")["tier"]

    full = tier(facts)
    out = {"full": full, "kept": list(facts), "dropped": [],
           "undecided_drops": 0}
    if full != "INDUCTIVE":
        return dict(out, status="fails" if full == "NOT_INDUCTIVE"
                    else "undecided", checks=n["checks"])
    if check_only:
        return dict(out, status="passes", checks=n["checks"])
    # each fact goes by its place in the answer, so a fact written twice
    # loses one copy at a time
    kept = list(enumerate(facts))
    changed = True
    while changed and len(kept) > 1:
        changed = False
        order = sorted(kept, key=lambda p: (-len(p[1]), -p[0]))
        for place, fact in order:
            if len(kept) == 1:
                break
            rest = [p for p in kept if p[0] != place]
            got = tier([f for _, f in rest])
            if got == "INDUCTIVE":
                kept = rest
                out["dropped"].append(fact)
                changed = True
            elif got != "NOT_INDUCTIVE":
                out["undecided_drops"] += 1     # ran out of time or broke
    return dict(out, status="passes", kept=[f for _, f in kept],
                checks=n["checks"])


_REF = r"[~!]?\s*[A-Za-z_]\w*(?:\s*\[[^\]]*\])*"
_COPY = re.compile(rf"^\(?\s*({_REF})\s*==\s*({_REF})\s*\)?$")


def copy_fact(fact, regs):
    """Does this fact only say two registers always match (one may be a
    slice, or inverted)?"""
    m = _COPY.match(fact.strip())
    if not m:
        return False
    names = [re.match(r"[~!]?\s*([A-Za-z_]\w*)", side).group(1)
             for side in m.groups()]
    return all(name in regs for name in names) and names[0] != names[1]


def only_copies(facts, verilog):
    regs = registers(verilog)
    return bool(facts) and all(copy_fact(f, regs) for f in facts)


def corpus_files():
    return sorted(set((ROOT / "extender").glob("corpus*.jsonl"))
                  | set((ROOT / "extender").glob("**/corpus*.jsonl")))


def tops_by_design(paths):
    tops = {}
    for path in paths:
        for line in Path(path).read_text().splitlines():
            if line.strip():
                r = json.loads(line)
                if r.get("verilog") and r.get("top_module"):
                    tops.setdefault(key_of(r["verilog"]), r["top_module"])
    return tops


def main(argv=None):
    p = argparse.ArgumentParser(
        description="Re-check each training answer with the 1-step rule "
                    "and trim it to the facts that rule needs.")
    p.add_argument("--pairs", required=True, help="a training file")
    p.add_argument("--out", required=True,
                   help="the trimmed training file; never written over")
    p.add_argument("--log", required=True,
                   help="one line per pair, appended to; a rerun skips "
                        "the pairs in it")
    p.add_argument("--corpus", nargs="*", default=None,
                   help="corpus files that give each design's top module "
                        "(default: every extender/**/corpus*.jsonl)")
    p.add_argument("--workers", type=int, default=6)
    p.add_argument("--check-only", action="store_true",
                   help="only the 1-step check: passing answers keep every "
                        "fact (for the judge's answers)")
    args = p.parse_args(argv)

    out, log = Path(args.out), Path(args.log)
    if out.exists():
        print(f"{out} already exists and is never written over; nothing "
              "was checked", file=sys.stderr)
        return 2
    pairs = [json.loads(l) for l in Path(args.pairs).read_text().splitlines()
             if l.strip()]
    tops = tops_by_design(args.corpus if args.corpus is not None
                          else corpus_files())
    jobs = []
    for i, pair in enumerate(pairs):
        verilog = design_of(pair["prompt"])
        jobs.append((i, {"verilog": verilog,
                         "top_module": tops.get(key_of(verilog))},
                     json.loads(pair["completion"])["invariants"]))
    lost = [i for i, row, _ in jobs if not row["top_module"]]
    if lost:
        print(f"{len(lost)} pair(s) hold a design found in no corpus file "
              f"(e.g. pair {lost[0]}); give --corpus; nothing was checked",
              file=sys.stderr)
        return 2

    earlier, unreadable = read_log(log)
    if unreadable:
        print(unreadable_note(log, unreadable))
    # an answer whose whole check broke (the tools, not the answer) is
    # checked again, and so is one logged in the other mode (trim or not)
    mode = [r for r in earlier
            if r.get("check_only", False) == args.check_only]
    done = {(r["index"], r["key"]) for r in mode if r["full"] != "ERROR"}
    todo = [(i, row, facts) for i, row, facts in jobs
            if (i, key_of(row["verilog"])) not in done]
    print(f"{len(pairs)} answers; {len(pairs) - len(todo)} already in "
          f"{log.name}; {len(todo)} to check")
    work = log.parent / f"{log.stem}_proofs"
    work.mkdir(parents=True, exist_ok=True)
    log.parent.mkdir(parents=True, exist_ok=True)
    start_on_a_fresh_line(log)
    lock, state = threading.Lock(), {"done": 0}
    spinner = Spinner(lambda: f"trimming answers: {state['done']}/"
                              f"{len(todo)}")

    def one(i, row, facts):
        folder = work / f"pair{i}"
        folder.mkdir(parents=True, exist_ok=True)
        got = trim(row, facts, folder, prove, check_only=args.check_only)
        rec = {"index": i, "key": key_of(row["verilog"]),
               "check_only": args.check_only,
               "top_module": row["top_module"], "facts_before": len(facts),
               "facts_after": len(got["kept"]),
               "only_copies": only_copies(got["kept"], row["verilog"]),
               **got}
        with lock:
            with log.open("a") as fh:
                fh.write(json.dumps(rec) + "\n")
            state["done"] += 1
        return rec

    with spinner, ThreadPoolExecutor(max_workers=max(1, args.workers)) as ex:
        futures = [ex.submit(one, *job) for job in todo]
        for fut in as_completed(futures):
            fut.result()

    results = {r["index"]: r for r in read_log(log)[0]
               if r.get("check_only", False) == args.check_only}
    status = Counter(results[i]["status"] for i, _, _ in jobs)
    fails = [i for i, _, _ in jobs if results[i]["status"] == "fails"]
    kept_rows = []
    for i, pair in enumerate(pairs):
        r = results[i]
        if r["status"] == "fails":
            continue
        kept_rows.append(dict(pair, completion=json.dumps(
            {"invariants": r["kept"]})))
    before = sum(len(f) for _, _, f in jobs)
    after = sum(results[i]["facts_after"] for i, _, _ in jobs
                if results[i]["status"] != "fails")
    shorter = sum(bool(results[i]["dropped"]) for i, _, _ in jobs)
    full = Counter(results[i]["full"] for i, _, _ in jobs)
    print(f"1-step check: {status['passes']} pass, {status['fails']} fail, "
          f"{status['undecided']} undecided and kept as they are "
          f"({full['TIMEOUT']} ran out of time, {full['ERROR']} broke)")
    if full["ERROR"]:
        print(f"the checker broke on {full['ERROR']} answer(s); delete "
              f"{out.name} and run the same command again to check them "
              "again")
    if fails:
        print(f"{len(fails)} fail the 1-step check and are left out: pairs "
              + ", ".join(map(str, fails)))
    print(f"facts: {before} before, {after} after; {shorter} answers lost "
          f"at least one fact")
    stuck = sum(results[i].get("undecided_drops", 0) for i, _, _ in jobs)
    print(f"{stuck} drop tries ran out of time or broke; those facts were "
          "kept")
    print(f"answers whose kept facts only say two registers match: "
          f"{sum(results[i]['only_copies'] for i, _, _ in jobs)}")
    with open(out, "x") as fh:
        for row in kept_rows:
            fh.write(json.dumps(row) + "\n")
    print(f"wrote {len(kept_rows)} pairs -> {out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
