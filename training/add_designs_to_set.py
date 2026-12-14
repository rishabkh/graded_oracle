"""Chosen designs added to a solving model's training file (14 Dec 2026,
task A12 of graded_oracle/harder_starting_designs_plan_2026-12-14.md).

Step 4 of that plan asks whether hard designs teach our solving model more
than easy ones: the best set's file, byte for byte, plus the hard arm's
designs, against the same file plus the easy arm's (the arms come from
extender/hardness.py --split-out). Each chosen design becomes one solver
question with its own facts as the answer, under the rule
build_sft.py --clean applies:
- its facts pass the 1-step check (training/one_step.py; run it on the
  chosen ids first, into the shared log); a design that fails is left out
  and named;
- the scoring checker reads every fact (build_sft.leave_out_unreadable).
Every added line is trained on (holdout false); the base keeps its own
held-back lines.

A design the base already holds (the same text, spaces aside), a design
the 1-step log has no results for, or one whose 1-step results are for
other facts (the log names designs by id only) stops the run with nothing
written. The report gives the answer text added against the base's: on
the storage set, the added answers were 79% of all answer text.

  venv/bin/python training/add_designs_to_set.py \\
      --base extender/sft_train_good_weak_open_source_unlabeled_not_wrong_remaining_good_weak_2026-11-05.jsonl \\
      --corpus extender/corpus_initiator_pilot_300_and_grown_2026-11-14.jsonl \\
      --ids-file <hard_arm_ids.txt from hardness.py --split-out> \\
      --one-step extender/logs/one_step_training_cases_2026-10-28.jsonl \\
      --out extender/sft_train_best_set_plus_model_hard_pilot_designs_<date>.jsonl
"""
import argparse
import json
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
sys.path.insert(0, str(HERE.parent / "extender"))
sys.path.insert(0, str(HERE))

import build_sft                                              # noqa: E402
import one_step                                               # noqa: E402
from all_designs import key_of                                # noqa: E402
from distractor import Spinner                                # noqa: E402
from solver_baseline import SOLVER_PROMPT                     # noqa: E402


def read_ids(path):
    """An ids file: one id per line; blank lines and # lines are skipped."""
    return [line.strip() for line in Path(path).read_text().splitlines()
            if line.strip() and not line.lstrip().startswith("#")]


def _rows(path):
    return [json.loads(line) for line in Path(path).read_text().splitlines()
            if line.strip()]


def base_designs(lines):
    """(questions, design keys) of the base file's solver questions."""
    before, after = SOLVER_PROMPT.format(verilog="\0").split("\0")
    questions, keys = set(), set()
    for line in lines:
        q = json.loads(line).get("prompt")
        if not isinstance(q, str):
            continue
        questions.add(q)
        if q.startswith(before) and q.endswith(after) \
                and len(q) > len(before) + len(after):
            keys.add(key_of(q[len(before):len(q) - len(after)]))
    return questions, keys


def one_step_problems(rows, results):
    """(ids with no 1-step results, ids whose results are for other facts):
    every result line must count this design's facts, and a line that
    drops a fact must name this design's fact at that place."""
    missing, other = [], []
    for r in rows:
        got = results.get(r["id"])
        if not got:
            missing.append(r["id"])
            continue
        facts = r.get("invariants") or []
        for dropped, line in got.items():
            if line.get("n_clauses") not in (None, len(facts)) or (
                    dropped >= 0 and (dropped >= len(facts)
                                      or line.get("clause") != facts[dropped])):
                other.append(r["id"])
                break
    return missing, other


def answer_chars(lines):
    """The characters of the answers of training-file lines."""
    total = 0
    for line in lines:
        answer = json.loads(line).get("completion")
        total += len(answer if isinstance(answer, str)
                     else json.dumps(answer))
    return total


def add(base_lines, rows, results, passing):
    """The lines to append and a report. Stops the run (SystemExit, nothing
    written) on a design the base holds or one without matching 1-step
    results."""
    questions, keys = base_designs(base_lines)
    dup = [r["id"] for r in rows
           if SOLVER_PROMPT.format(verilog=r["verilog"]) in questions
           or key_of(r["verilog"]) in keys]
    if dup:
        sys.exit(f"{len(dup)} chosen design(s) are already in the base file: "
                 f"{', '.join(dup)}; nothing was written")
    missing, other = one_step_problems(rows, results)
    if missing:
        sys.exit(f"{len(missing)} chosen design(s) have no 1-step results: "
                 f"{', '.join(missing)}. Run training/one_step.py on them "
                 "first (the shared log, appended to); nothing was written")
    if other:
        sys.exit(f"the 1-step results for {', '.join(other)} are for other "
                 "facts than the corpus row's (the log names designs by id "
                 "only): run training/one_step.py on these designs; nothing "
                 "was written")
    pairs = build_sft.build_pairs(rows)
    failed = [p["id"] for p in pairs if p["id"] not in passing]
    pairs = [p for p in pairs if p["id"] in passing]
    pairs, unreadable = build_sft.leave_out_unreadable(pairs)
    lines = [json.dumps({"prompt": p["prompt"], "completion": p["completion"],
                         "holdout": False}) for p in pairs]
    return lines, {"failed": failed, "unreadable": unreadable,
                   "chosen": len(rows), "added": len(lines)}


def main(argv=None):
    p = argparse.ArgumentParser(
        description="A training file plus chosen designs: the base file "
                    "byte for byte, then one trained solver question per "
                    "chosen design that passes the 1-step rule.")
    p.add_argument("--base", required=True,
                   help="the training file to start from, copied as it is")
    p.add_argument("--corpus", required=True,
                   help="designs (jsonl) holding the chosen ids")
    p.add_argument("--ids-file", required=True,
                   help="the chosen designs: one id per line")
    p.add_argument("--one-step", required=True,
                   help="the 1-step check's log (training/one_step.py)")
    p.add_argument("--out", required=True, help="new file; never written over")
    args = p.parse_args(argv)
    out = Path(args.out)
    if out.exists():
        sys.exit(f"{out} exists; nothing was written")
    with Spinner("adding the chosen designs to the training file",
                 always=True):
        base_text = Path(args.base).read_text()
        base_lines = [line for line in base_text.splitlines() if line.strip()]
        ids = read_ids(args.ids_file)
        by_id = {str(r.get("id")): r for r in _rows(args.corpus)}
        unknown = [i for i in ids if i not in by_id]
        if unknown:
            sys.exit(f"{len(unknown)} id(s) in {args.ids_file} are not in "
                     f"{args.corpus}: {', '.join(unknown[:5])}; nothing was "
                     "written")
        rows = [by_id[i] for i in dict.fromkeys(ids)]
        s = one_step.summary(args.one_step)
        lines, report = add(base_lines, rows, s["rows"], s["passes_one_step"])
    print(f"base file: {len(base_lines)} lines, copied as they are")
    print(f"chosen: {report['chosen']} designs; added {report['added']} "
          "designs, every one trained on")
    if report["failed"]:
        print(f"  left out {len(report['failed'])} that fail the 1-step "
              f"rule: {', '.join(report['failed'])}")
    build_sft.say_left_out("chosen designs", report["unreadable"])
    if one_step.before_fix_warning(s):
        print("  " + one_step.before_fix_warning(s))
    base_chars, added_chars = answer_chars(base_lines), answer_chars(lines)
    share = round(100 * added_chars / max(1, base_chars + added_chars))
    print(f"answer characters: {added_chars} added to the base's "
          f"{base_chars}, {share}% of the new file's answer text")
    text = base_text if base_text.endswith("\n") or not base_text \
        else base_text + "\n"
    out.write_text(text + "".join(line + "\n" for line in lines))
    print(f"{len(base_lines) + len(lines)} lines -> {out}")


if __name__ == "__main__":
    main()
