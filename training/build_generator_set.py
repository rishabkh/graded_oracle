"""The generator's training file (14 Nov 2026, Rishab's "let's do it").

Formal Disco's first step for its open model (formal-disco/distill.py,
build_sft_records): before the open model runs as a worker it is trained
on the stronger model's own calls, every call that ended in a program the
checker passed, the question as it was asked and the answer as it was
given. build_sft.generation_records has applied those rules to our saved
calls (distill_log.py) since 8 Oct 2026, and this file uses it as it is.

What this file adds:
- Only calls whose design is labeled good or weak. Our checker cannot see
  a design that does the wrong thing, so the labels decide: 129 of the 701
  saved calls that passed made a design labeled wrong, and October's
  design-writing model, which learned from every passed call, wrote 15
  wrong designs among its own 24 that passed. A design nobody labeled is
  left out and counted: label it first.
- The facts file a solver was trained on goes in first, line for line, so
  the model keeps the skill the test scores. A call that shows one of that
  file's held-back designs is held back too.
- No idea calls: today's initiator writes the design in one step.
- `--test-kinds`: a call for a kind set aside for the generation test is
  left out, so that test stays fair. A growing step records no kind of
  its own; it is kept.
- `--hard-copies K --hardness FILE` (14 Dec 2026, decision 7 of the
  harder-starting-designs plan): a kept call whose design the hardness
  file (extender/hardness.py --out) marks hard is written K times, the
  copies right after it, as build_sft.py --engine-hard-copies does for
  solving rows. A held-back call is never repeated: a copy in training
  would leak it. Every line carries a held-back mark, so the trainer
  never splits the copies of one call across its two sides.
- `--designs-out FILE`: one row per kept call's design, {key, id: key,
  verilog, top_module, and its clock and checks when known}, so prover
  readings or the judge's tries can run on exactly those. A growing call
  saves only its design's text, so its details come from the corpus row
  with the same design (`--corpus`), with that row's prover reading.

A label file names designs by key (extender/all_designs.key_of: the design
text with its spacing squeezed) or, written LABELS=CORPUS, by the ids of
that corpus's rows, as label_designs.py --corpus writes them. A later
file's label wins.

  venv/bin/python training/build_generator_set.py \\
      --facts extender/sft_train_<the facts set>.jsonl \\
      --calls initiator/logs/distill_<run>.jsonl \\
              extender/logs/<run>/distill_extensions.jsonl \\
      --labels extender/labels_<by key>.jsonl \\
               extender/labels_<by id>.jsonl=extender/corpus_<run>.jsonl \\
      --test-kinds initiator/logs/kinds_unseen_100_even_2026-10-12.txt \\
      --out extender/sft_train_generator_<what it holds>_<date>.jsonl
"""
import argparse
import collections
import json
import re
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
sys.path.insert(0, str(HERE.parent / "initiator"))
sys.path.insert(0, str(HERE.parent / "extender"))
sys.path.insert(0, str(HERE))

import build_sft                                              # noqa: E402
import distill_log                                            # noqa: E402
from all_designs import key_of                                # noqa: E402
from distractor import Spinner                                # noqa: E402
from solver_baseline import SOLVER_PROMPT                     # noqa: E402

# the jobs a call is kept for: writing a design, mending one, growing one
JOBS = ("initiate", "generate", "implement", "repair", "extend")
KEPT_LABELS = ("good", "weak")
MAX_LEN = 16384               # train_lora.py's own limit
_DESIGN_KEY = re.compile(r"[0-9a-f]{12}")


def _rows(path):
    return [json.loads(line) for line in Path(path).read_text().splitlines()
            if line.strip()]


def load_labels(specs):
    """{design key: label} from label files, a later file winning. A spec
    is a label file whose keys are design keys, or LABELS=CORPUS for one
    whose keys are the ids of that corpus's rows. A row with no label says
    nothing. A file of ids given without its corpus, or an id its corpus
    does not have, stops the run: a label that silently matched no design
    would only show up as a design "nobody labeled"."""
    labels = {}
    for spec in specs:
        path, _, corpus = str(spec).partition("=")
        by_id = ({str(r.get("id")): key_of(r["verilog"])
                  for r in _rows(corpus) if r.get("verilog")}
                 if corpus else None)
        unknown = []
        for row in _rows(path):
            if not row.get("label"):
                continue
            key = str(row.get("key"))
            if by_id is None:
                if not _DESIGN_KEY.fullmatch(key):
                    sys.exit(f"{path} names designs by id (such as {key}), "
                             f"not by design key: write it as "
                             f"{path}=<its corpus file>; nothing was written")
            elif key in by_id:
                key = by_id[key]
            else:
                unknown.append(key)
                continue
            labels[key] = row["label"]
        if unknown:
            sys.exit(f"{path}: {corpus} has no row for "
                     f"{', '.join(unknown)}; nothing was written")
    return labels


def design_of_call(example):
    """The design a call made: the answer's own, or for a growing step,
    whose answer is a patch, the grown design saved beside it."""
    if example.get("prompt") == "extend":
        return (example.get("metadata") or {}).get("child_verilog") or None
    return build_sft.design_of(example.get("response"))


def kind_name(line):
    """A kind's name: a kinds list writes `Name: what it does.`"""
    return str(line).split(":")[0].strip().lower()


def kind_names(path):
    return {kind_name(line) for line in Path(path).read_text().splitlines()
            if line.strip()}


def _attempt(example):
    meta = example.get("metadata") or {}
    return meta.get("run_id"), meta.get("attempt")


def _tally(calls, labels):
    return {"kept": collections.Counter(c.get("prompt") for c in calls),
            "labels": collections.Counter(
                labels.get(key_of(design_of_call(c))) for c in calls),
            "writers": collections.Counter(
                str((c.get("metadata") or {}).get("model")) for c in calls)}


def choose_calls(examples, labels, test_kinds=frozenset()):
    """The calls worth learning from, in input order, and a report: how
    many were kept by job, by their design's label and by the model that
    wrote them, and how many were left out and why. A two-step design's
    kind is on its idea call, the one with the same run and attempt."""
    idea_kind = {_attempt(e): e["arguments"]["construct"] for e in examples
                 if e.get("prompt") == "idea" and _attempt(e)[0] is not None
                 and (e.get("arguments") or {}).get("construct")}
    kept, left_out = [], collections.Counter()
    for e in examples:
        job = e.get("prompt")
        if job == "idea":
            left_out["idea"] += 1
        elif job not in JOBS:
            left_out["another job"] += 1
        elif e.get("outcome") != "success":
            left_out["failed"] += 1
        elif not design_of_call(e):
            left_out["no design"] += 1
        else:
            kind = ((e.get("arguments") or {}).get("construct")
                    or idea_kind.get(_attempt(e)))
            label = labels.get(key_of(design_of_call(e)))
            if kind and kind_name(kind) in test_kinds:
                left_out["test kind"] += 1
            elif label in KEPT_LABELS:
                kept.append(e)
            elif label is None:
                left_out["no label"] += 1
            else:
                left_out[str(label)] += 1
    return kept, dict(_tally(kept, labels), left_out=left_out)


def held_designs(facts_lines):
    """The designs the facts file holds back, read out of its held-back
    questions (the solver's question with the design filled in)."""
    rows = [json.loads(line) for line in facts_lines]
    if not all("holdout" in r for r in rows):
        sys.exit("the facts file needs a held-back mark on every line: the "
                 "trainer wants a mark on every line or on none, and every "
                 "call carries one; nothing was written")
    before, after = SOLVER_PROMPT.format(verilog="\0").split("\0")
    designs = set()
    for n, row in enumerate(rows, 1):
        if not row["holdout"]:
            continue
        q = row.get("prompt")
        if not (isinstance(q, str) and q.startswith(before)
                and q.endswith(after) and len(q) > len(before) + len(after)):
            sys.exit(f"line {n} of the facts file is held back but is not "
                     "a solver question, so the design it holds back cannot "
                     "be read; nothing was written")
        designs.add(q[len(before):len(q) - len(after)])
    return designs


def build(facts_lines, examples, labels, test_kinds=frozenset(),
          hard=frozenset(), copies=1):
    """The file's lines - the facts lines as they are, then one line for
    each kept call under Formal Disco's rules, `copies` lines for a kept
    call whose design key is in `hard` unless it is held back - and the
    report, which also holds the kept calls ("calls")."""
    held = held_designs(facts_lines)
    chosen, report = choose_calls(examples, labels, test_kinds)
    fact_report = {}
    records, counts = build_sft.generation_records(chosen, held,
                                                   fact_report=fact_report)
    # generation_records leaves out an answer with a fact the scoring
    # checker cannot read, or a call saved without its question. Each
    # record's question is its call's own message list, so the calls that
    # made it through are found again by walking both lists in order.
    made_it, left = [], iter(records)
    record = next(left, None)
    for call in chosen:
        if record is not None and record["prompt"] is (
                call.get("metadata") or {}).get("messages"):
            made_it.append(call)
            record = next(left, None)
    if record is not None or len(made_it) != len(records):
        raise RuntimeError("a kept record matched no chosen call")
    unreadable = len(fact_report["left_out"])
    skipped = sum(c["skipped"] for c in counts.values())
    left_out = report["left_out"]
    if unreadable:
        left_out["unreadable fact"] += unreadable
    if skipped - unreadable:
        left_out["no saved question"] += skipped - unreadable
    lines, hard_calls, repeated, hard_held = [], 0, 0, 0
    for record, c in zip(records, made_it):
        lines.append(json.dumps(record))
        if key_of(design_of_call(c)) not in hard:
            continue
        hard_calls += 1
        if record["holdout"]:
            hard_held += 1
        elif copies > 1:
            lines += [lines[-1]] * (copies - 1)
            repeated += 1
    report = dict(_tally(made_it, labels), left_out=left_out,
                  held_back=sum(r["holdout"] for r in records),
                  hard_calls=hard_calls, hard_repeated=repeated,
                  hard_held=hard_held, calls=made_it)
    return list(facts_lines) + lines, report


def load_hardness(path):
    """The design keys hardness.py --out marks hard (hard: true; false and
    null are not hard)."""
    rows = _rows(path)
    if not all("key" in r and "hard" in r for r in rows):
        sys.exit(f"{path} is not a hardness.py --out file (every row needs "
                 "key and hard); nothing was written")
    return {r["key"] for r in rows if r["hard"] is True}


# a design's details beside its text, for a reading or a try on it
DESIGN_FIELDS = ("top_module", "clock", "antecedents", "sanity_covers")


def kept_designs(calls, corpora=()):
    """One row per kept call's design, first seen first: {key, id: key,
    verilog, top_module, clock, antecedents, sanity_covers as known}. The
    details come from a corpus row with the same design key, with its
    prover reading (metrics engine_alone) so a reading is filled only where
    one is missing, else from the call's own answer. Raises ValueError
    when a design has no module name from either."""
    by_key = {}
    for path in corpora:
        for r in _rows(path):
            if r.get("verilog"):
                by_key.setdefault(key_of(r["verilog"]), r)
    out, missing = {}, []
    for c in calls:
        verilog = design_of_call(c)
        key = key_of(verilog)
        if key in out:
            continue
        source = by_key.get(key)
        if source is None:
            try:
                source = json.loads(c.get("response") or "")
            except ValueError:
                source = None
            source = source if isinstance(source, dict) else {}
        row = {"key": key, "id": key, "verilog": verilog}
        row.update({f: source[f] for f in DESIGN_FIELDS
                    if source.get(f) is not None})
        reading = (source.get("metrics") or {}).get("engine_alone")
        if reading is not None:
            row["metrics"] = {"engine_alone": reading}
        if not row.get("top_module"):
            missing.append(key)
        out[key] = row
    if missing:
        raise ValueError(f"{len(missing)} kept design(s) have no module "
                         f"name (such as {missing[0]}): give the corpus "
                         "files that hold them with --corpus")
    return list(out.values())


def _counts(counter):
    return ", ".join(f"{k} {n}" for k, n in counter.most_common()) or "none"


def main(argv=None):
    p = argparse.ArgumentParser(
        description="The generator's training file: a facts file, line for "
                    "line, plus the saved calls whose design passed the "
                    "checker and is labeled good or weak.")
    p.add_argument("--facts", required=True,
                   help="the facts file a solver was trained on")
    p.add_argument("--calls", nargs="+", required=True,
                   help="saved calls (distill_*.jsonl) of the initiator and "
                        "the extender")
    p.add_argument("--labels", nargs="+", required=True,
                   help="label files, by design key, or LABELS=CORPUS for "
                        "one that names designs by that corpus's ids; a "
                        "later file wins")
    p.add_argument("--test-kinds", default=None,
                   help="kinds list set aside for the generation test; "
                        "calls for these kinds are left out")
    p.add_argument("--out", required=True)
    p.add_argument("--max-len", type=int, default=MAX_LEN,
                   help="the trainer's length limit, for the warning")
    p.add_argument("--hard-copies", type=int, default=1, metavar="K",
                   help="write each kept call whose design --hardness marks "
                        "hard K times; held-back calls never repeat. 1 (the "
                        "default) changes nothing")
    p.add_argument("--hardness", default=None,
                   help="extender/hardness.py --out file: which designs are "
                        "hard")
    p.add_argument("--designs-out", default=None,
                   help="new file listing the kept calls' designs, one row "
                        "each, for readings or tries; never written over")
    p.add_argument("--corpus", nargs="+", default=[],
                   help="with --designs-out: corpus files that hold the "
                        "kept designs, for their details (a growing call "
                        "saves only the design's text)")
    args = p.parse_args(argv)
    out = Path(args.out)
    if out.exists():
        sys.exit(f"{out} exists; nothing was written")
    if args.hard_copies < 1:
        sys.exit("--hard-copies must be 1 or more; nothing was written")
    if args.hard_copies > 1 and not args.hardness:
        sys.exit("--hard-copies needs --hardness, the file that says which "
                 "designs are hard; nothing was written")
    listed = Path(args.designs_out) if args.designs_out else None
    if listed is not None and listed.exists():
        sys.exit(f"{listed} exists; nothing was written")
    with Spinner("building the generator's training file", always=True):
        facts = [line for line in Path(args.facts).read_text().splitlines()
                 if line.strip()]
        examples = [e for f in args.calls for e in distill_log.read(f)]
        labels = load_labels(args.labels)
        kinds = kind_names(args.test_kinds) if args.test_kinds else frozenset()
        hard = load_hardness(args.hardness) if args.hardness else frozenset()
        lines, report = build(facts, examples, labels, kinds, hard,
                              args.hard_copies)
        designs = None
        if listed is not None:
            try:
                designs = kept_designs(report["calls"], args.corpus)
            except ValueError as exc:
                sys.exit(f"{exc}; nothing was written")
    held = sum(json.loads(line)["holdout"] for line in facts)
    kept = sum(report["kept"].values())
    print(f"facts file: {len(facts)} lines kept as they are ({held} held back)")
    print(f"{len(examples)} saved calls in {len(args.calls)} file(s):")
    print(f"  kept {kept}: {_counts(report['kept'])}")
    print(f"  their designs: {_counts(report['labels'])}")
    print(f"  written by: {_counts(report['writers'])}")
    print(f"  left out: {_counts(report['left_out'])}")
    print(f"  {report['held_back']} kept call(s) held back, because they "
          "show a design the facts file holds back")
    if args.hardness:
        print(f"  {report['hard_calls']} kept call(s) with a hard design: "
              f"{report['hard_repeated']} written {args.hard_copies} times, "
              f"{report['hard_held']} held back and written once")
    build_sft.report_lengths([json.loads(line) for line in lines],
                             args.max_len)
    out.write_text("".join(line + "\n" for line in lines))
    print(f"{len(lines)} lines -> {out}")
    if designs is not None:
        listed.write_text("".join(json.dumps(r) + "\n" for r in designs))
        print(f"{len(designs)} kept designs -> {listed}")


if __name__ == "__main__":
    main()
