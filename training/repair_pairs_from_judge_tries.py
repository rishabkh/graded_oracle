"""The judge's refused tries turned into repair examples (18 Dec 2026).

From the training-data review he pasted on 18 Dec ("do this"): "turn
repair-loop runs into training examples (wrong facts + counterexample ->
fixed facts)". Our repair-loop runs so far are on the benchmark's own
designs, which are never trained on, and the loop speaks the benchmark
authors' feedback words, so this tool builds the same lesson from our own
designs, in our own words: the judge's tries (initiator/model_tries.py)
on a design hold its wrong answers, and the design has a right one.

Each example is a question in the repairs file's form (build_sft.
REPAIR_PROMPT): the solving question, a refused answer, what the checker
found and its counterexample; the answer is a right answer:
  - what the checker found comes from two checks (one_step.prove_true):
    a 20-step run from reset finds a false fact; for facts true that
    long, the 1-step scoring rule finds a state holding every fact and
    the property that breaks a fact or the property one step later. A
    refused try the scoring rule passes, cannot read
    (BAD_FACT) or cannot judge (TIMEOUT, ERROR) teaches nothing here and
    is left out; tries that were unreadable answers (MALFORMED) or whose
    check ran out of time or broke are never looked at;
  - the right answer is the judge's own first solved try that passes the
    1-step check (one_step.prove), else the design's planted answer if it
    passes; a design with neither gives no example;
  - the same wrong facts (order and spaces aside) count once per design,
    and a try made on another version of the design is left out;
  - every example is trained on (holdout false); "id", "try" and
    "fix_from" say where it came from.
--max-per-design caps the examples per design, lowest try first.

  cd ~/Desktop/HarvardResearch/graded_oracle
  hwtools
  caffeinate -i venv/bin/python training/repair_pairs_from_judge_tries.py \\
    --tries extender/logs/judge_tries_8_on_sound_pilot_254_YYYY-MM-DD.jsonl \\
    --corpus extender/corpus_initiator_pilot_300_and_grown_with_every_prover_reading_2026-12-14.jsonl \\
    --out extender/repair_pairs_from_judge_tries_on_sound_pilot_254_YYYY-MM-DD.jsonl \\
    --workers 6
"""
import argparse
import json
import sys
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
for _p in (ROOT, HERE, ROOT / "initiator", ROOT / "extender"):
    sys.path.insert(0, str(_p))
from add_designs_to_set import read_ids                          # noqa: E402
from all_designs import key_of                                   # noqa: E402
from build_sft import REPAIR_PROMPT                              # noqa: E402
from run import Spinner                                          # noqa: E402
from extra_answers_from_judge_tries import same_facts            # noqa: E402
from log_lines import read_log, unreadable_note                  # noqa: E402
from one_step import prove, prove_true                           # noqa: E402
from solver_baseline import SOLVER_PROMPT                        # noqa: E402

NOT_LOOKED_AT = ("MALFORMED", "TIMEOUT", "ERROR")
# a run from reset this long finds false facts; the 1-step check looks
# only at the first state from reset, so a fact that turns false on the
# second step would read as "breaks one step later" there (seen on the
# real checker, 18 Dec). 20 is the acceptance checker's depth.
FROM_RESET_STEPS = 20


def diagnose(row, facts, work, name=None):
    """(what the checker found, its counterexample) for facts the scoring
    rule refuses, or None when it passes them or cannot judge them: first
    a run of FROM_RESET_STEPS from reset (a false fact), then the 1-step
    rule (true for that long, but not enough)."""
    name = name or "facts"
    r = prove_true(row, list(facts), work, depth=FROM_RESET_STEPS,
                   name=f"{name}_from_reset")
    if r["tier"] == "FALSE":
        what = f"`{r['fact']}`" if r.get("fact") else "the property"
        return (f"{what} is false: a run from reset breaks it",
                r.get("trace") or "(none recorded)")
    if r["tier"] not in ("PROVEN", "NOT_INDUCTIVE"):
        return None
    r = prove_true(row, list(facts), work, depth=1, name=f"{name}_one_step")
    if r["tier"] != "NOT_INDUCTIVE":
        return None
    what = f"`{r['fact']}`" if r.get("fact") else "the property"
    return (f"a state where every fact and the property hold breaks {what} "
            "one step later", r.get("trace") or "(none recorded)")


def fix_for(row, design, solved, work):
    """(right answer, where it came from) or None: the judge's first
    solved try that passes the 1-step check, else the planted answer."""
    for t, facts in solved:
        if prove(row, list(facts), work, depth=1,
                 name=f"fix_try{t}")["tier"] == "INDUCTIVE":
            return list(facts), f"judge try {t}"
    planted = design.get("invariants") or []
    if planted and prove(row, list(planted), work, depth=1,
                         name="fix_planted")["tier"] == "INDUCTIVE":
        return list(planted), "planted"
    return None


def lessons(design, tries, work, cap=None):
    """The repair examples of one design, and a count of what happened to
    its refused tries."""
    row = {"verilog": design["verilog"], "top_module": design["top_module"]}
    key = key_of(design["verilog"])
    seen, solved, refused, count = set(), [], [], Counter()
    for t in sorted(tries, key=lambda r: r["try"]):
        if t.get("key") != key:
            count["made on another version of the design"] += 1
        elif t.get("solved"):
            solved.append((t["try"], t.get("solver_invariants") or []))
        elif t.get("tier") in NOT_LOOKED_AT:
            continue
        elif same_facts(t.get("solver_invariants") or []) in seen:
            count["the same wrong facts as an earlier try"] += 1
        else:
            seen.add(same_facts(t.get("solver_invariants") or []))
            refused.append((t["try"], t.get("solver_invariants") or []))
    if not refused:
        return [], count
    work.mkdir(parents=True, exist_ok=True)
    fix = fix_for(row, design, solved, work)
    if fix is None:
        count["no right answer passes the 1-step check"] += len(refused)
        return [], count
    out = []
    for t, facts in refused:
        if cap is not None and len(out) >= cap:
            count["over the cap per design"] += 1
            continue
        got = diagnose(row, facts, work, name=f"try{t}")
        if got is None:
            count["passed, unreadable or not judged by the 1-step rule"] += 1
            continue
        found, cti = got
        out.append({
            "prompt": REPAIR_PROMPT.format(
                base=SOLVER_PROMPT.format(verilog=design["verilog"]),
                attempt=json.dumps({"invariants": facts}),
                diagnosis=found, cti=cti),
            "completion": json.dumps({"invariants": fix[0]}),
            "holdout": False, "id": design["id"], "try": t,
            "fix_from": fix[1]})
    return out, count


def main(argv=None):
    p = argparse.ArgumentParser(
        description="Repair examples from the judge's refused tries: wrong "
                    "facts and their counterexample, then a right answer.")
    p.add_argument("--tries", nargs="+", required=True,
                   help="tries logs of initiator/model_tries.py")
    p.add_argument("--corpus", required=True,
                   help="the designs the tries were made on")
    p.add_argument("--ids-file", default=None,
                   help="keep only these designs (one id per line)")
    p.add_argument("--max-per-design", type=int, default=None)
    p.add_argument("--out", required=True, help="new file; never written over")
    p.add_argument("--work", default=None,
                   help="proof folders (default: next to --out)")
    p.add_argument("--workers", type=int, default=6)
    args = p.parse_args(argv)

    out = Path(args.out)
    if out.exists():
        print(f"{out} already exists and is never written over; nothing "
              "was written", file=sys.stderr)
        return 2
    corpus = {}
    for line in Path(args.corpus).read_text().splitlines():
        if line.strip():
            r = json.loads(line)
            corpus.setdefault(str(r["id"]), r)
    tries = []
    for path in args.tries:
        rows, unreadable = read_log(Path(path))
        if unreadable:
            print(unreadable_note(Path(path), unreadable))
        tries += rows
    unknown = sorted({str(t["id"]) for t in tries} - set(corpus))
    if unknown:
        print(f"{len(unknown)} design(s) in the tries are not in "
              f"{args.corpus} (e.g. {unknown[0]}): is it the corpus the "
              "tries were made on? Nothing was written", file=sys.stderr)
        return 2
    ids = read_ids(args.ids_file) if args.ids_file else list(corpus)
    designs = [corpus[i] for i in dict.fromkeys(ids) if i in corpus]
    by_design = {}
    for t in tries:
        by_design.setdefault(str(t["id"]), []).append(t)
    work = Path(args.work) if args.work else \
        out.parent / f"{out.stem}_proofs"
    state = {"done": 0}

    def one(d):
        got = lessons(d, by_design.get(str(d["id"]), []),
                      work / str(d["id"]), args.max_per_design)
        state["done"] += 1
        return got

    with Spinner(lambda: f"repair examples: {state['done']}/"
                         f"{len(designs)} designs"), \
            ThreadPoolExecutor(max_workers=max(1, args.workers)) as ex:
        results = list(ex.map(one, designs))
    pairs = [pair for got, _ in results for pair in got]
    count = sum((c for _, c in results), Counter())
    with open(out, "x") as fh:
        fh.write("".join(json.dumps(pair) + "\n" for pair in pairs))
    fixes = Counter(pair["fix_from"] == "planted" for pair in pairs)
    print(f"{len(pairs)} repair examples from "
          f"{len({pair['id'] for pair in pairs})} of {len(designs)} designs "
          f"-> {out}")
    print(f"right answers: {fixes[False]} from the judge's own solved "
          f"tries, {fixes[True]} planted")
    for why, n in sorted(count.items()):
        print(f"left out {n} tries: {why}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
