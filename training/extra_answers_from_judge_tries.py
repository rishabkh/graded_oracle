"""The judge's solved tries kept as extra training answers (18 Dec 2026).

From the training-data review he pasted on 18 Dec ("do this"): "run the
judge's tries 8 times per design ... and keep every successful try as an
extra answer". A design the judge solved in several different ways then
teaches several right answers, not only the one planted with it.

Reads the tries log of initiator/model_tries.py and writes one training
pair per different solved answer of each design:
  - solved means the checker proved the property with the judge's facts
    (tier PROVEN, the acceptance settings);
  - two answers with the same facts (order and spaces aside) count once,
    and an answer equal to the design's planted one is not added again;
  - a try made on another version of the design (its fingerprint differs
    from the corpus row's) is left out and counted;
  - every pair is trained on (holdout false), like every added line in
    training/add_designs_to_set.py; "id" and "try" say where it came from
    (the trainer reads only prompt, completion and holdout).
--ids-file keeps only the chosen designs; --max-per-design caps the extra
answers per design (lowest try numbers first), so a design solved 8 times
does not outweigh one solved twice.

These answers passed our checker, not yet the 1-step scoring rule; check
them with training/trim_answers.py (--check-only keeps them as the judge
wrote them) before adding them to a training file.

  cd ~/Desktop/HarvardResearch/graded_oracle
  venv/bin/python training/extra_answers_from_judge_tries.py \\
    --tries extender/logs/judge_tries_8_on_sound_pilot_254_YYYY-MM-DD.jsonl \\
    --corpus extender/corpus_initiator_pilot_300_and_grown_with_every_prover_reading_2026-12-14.jsonl \\
    --out extender/extra_answers_from_judge_tries_on_sound_pilot_254_YYYY-MM-DD.jsonl
"""
import argparse
import json
import re
import sys
from collections import Counter
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
for _p in (ROOT, HERE, ROOT / "initiator", ROOT / "extender"):
    sys.path.insert(0, str(_p))
from add_designs_to_set import read_ids                          # noqa: E402
from all_designs import key_of                                   # noqa: E402
from log_lines import read_log, unreadable_note                  # noqa: E402
from solver_baseline import SOLVER_PROMPT                        # noqa: E402


def same_facts(facts):
    """An answer's facts, order and spaces aside."""
    return frozenset(re.sub(r"\s+", "", f) for f in facts)


def extra_answers(tries, designs, cap=None):
    """{design id: [(try, facts)]} - the different solved answers, lowest
    try first - and a count of what was left out and why."""
    left = Counter()
    seen = {i: {same_facts(d.get("invariants") or [])}
            for i, d in designs.items()}
    out = {i: [] for i in designs}
    for t in sorted(tries, key=lambda r: (str(r["id"]), r["try"])):
        i = t["id"]
        if i not in designs or not t.get("solved"):
            continue
        if t.get("key") != key_of(designs[i]["verilog"]):
            left["another version of the design"] += 1
            continue
        facts = t.get("solver_invariants") or []
        if same_facts(facts) in seen[i]:
            left["the same facts as an answer already kept"] += 1
            continue
        if cap is not None and len(out[i]) >= cap:
            left["over the cap per design"] += 1
            continue
        seen[i].add(same_facts(facts))
        out[i].append((t["try"], facts))
    return out, left


def main(argv=None):
    p = argparse.ArgumentParser(
        description="One training pair per different solved answer of the "
                    "judge's tries.")
    p.add_argument("--tries", nargs="+", required=True,
                   help="tries logs of initiator/model_tries.py")
    p.add_argument("--corpus", required=True,
                   help="the designs the tries were made on")
    p.add_argument("--ids-file", default=None,
                   help="keep only these designs (one id per line)")
    p.add_argument("--max-per-design", type=int, default=None,
                   help="at most this many extra answers per design")
    p.add_argument("--out", required=True, help="new file; never written over")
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
    designs = {i: corpus[i] for i in dict.fromkeys(ids) if i in corpus}
    kept, left = extra_answers(tries, designs, args.max_per_design)

    lines = []
    for i in designs:
        for t, facts in kept[i]:
            lines.append(json.dumps({
                "prompt": SOLVER_PROMPT.format(verilog=designs[i]["verilog"]),
                "completion": json.dumps({"invariants": facts}),
                "holdout": False, "id": i, "try": t}) + "\n")
    with open(out, "x") as fh:
        fh.write("".join(lines))
    per = Counter(len(v) for v in kept.values())
    print(f"{len(lines)} extra answers from {sum(1 for v in kept.values() if v)} "
          f"of {len(designs)} designs -> {out}")
    print("extra answers per design: " + ", ".join(
        f"{n}: {per[n]} designs" for n in sorted(per)))
    for why, n in sorted(left.items()):
        print(f"left out {n} solved tries: {why}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
