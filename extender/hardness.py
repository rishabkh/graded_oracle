"""One table per design, and the decision rules (14 Dec 2026 plan, task A5).

Rishab, 14 Dec 2026: hard means a design our best model can't solve; the
prover's reading is the free early sign. This joins, for every design:
- its label: sound means good or weak (a later label file wins, so the
  16 Nov hand-check corrections go last);
- the prover's reading alone (metrics.engine_alone): proved, timed_out, or
  unmeasured (never tried, an error, or missing);
- our model's tries (initiator/model_tries.py --summary): k of n solved,
  never (k = 0), almost (1 to a quarter of the tries) or easy;
- what the initiator was asked for, from its log (joined by run and
  attempt): the rule type (the pattern's text before the first ":"),
  whether the design trait asked for an array, and the worked example
  shown. A grown design takes these from its lineage's starting design;
- its group: the kind of its lineage's starting design (an open-source
  design: the real module it came from), so siblings and both tries of a
  kind stay together. A design grown from two parents joins their groups.

The rules, written down before the data came in (plan Part 1.4):
- D1: does the prover's reading predict our model's failures? Among sound
  designs with both readings, the model-hard share of the prover-hard ones
  is at least D1_SHARE and at least D1_TIMES the share among the ones the
  prover proved alone. If so "hard" means prover-hard from here on;
  otherwise it means model-hard.
- D2: Universality's yield of sound hard starts per try is at least
  D2_TIMES the mean of the other rule types (tries counted from the log,
  failed ones included).
- D3: array tries yield at least D3_PER_DOLLAR times as many sound hard
  starts per dollar (COST_RATIO: an array try costs 0.124 against 0.072,
  8 Nov trial), and our model finds at least D3_HALF of the sound array
  starts the prover can't do alone model-hard (skipped when hard means
  model-hard: then it is already counted).
- D6: the step-6 mark is ceil(D6_MULTIPLE x r x 100) sound hard designs in
  100 starts, r being the starts' yield per try.

  venv/bin/python extender/hardness.py \\
    --corpus extender/corpus_..._with_every_prover_reading_YYYY-MM-DD.jsonl \\
    --labels extender/labels_initiator_pilot_300_and_grown_2026-11-14.jsonl=<corpus> \\
             extender/labels_pilot_hand_check_corrections_2026-11-16.jsonl=<corpus> \\
    --log initiator/logs/initiator_pilot_300_before_big_run_2026-11-14.jsonl \\
    [--tries-summary <model_tries --summary file>] [--hard-by prover|model] \\
    --out <table.jsonl> [--sound-ids-out F] [--split-out DIR] [--examples]

--out gets one row per design with a "hard" field (true, false, or null
when the chosen reading is missing). No output is ever written over.
"""
import argparse
import json
import math
import random
import re
import sys
from collections import Counter, defaultdict
from fractions import Fraction
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
for _p in (ROOT, HERE, ROOT / "training", ROOT / "initiator"):
    sys.path.insert(0, str(_p))
from all_designs import key_of                                   # noqa: E402
from build_generator_set import kind_name, kind_names, load_labels  # noqa: E402
from step_checks import identifiers, wrapper_regs                     # noqa: E402
from model_tries import model_class                              # noqa: E402
from solver_baseline import strip_comments                       # noqa: E402

KEPT = ("good", "weak")
MODEL_HARD = ("never", "almost")
UNIVERSALITY = "Universality"
PICKS = ("pattern_type", "array", "exemplar_id")

D1_SHARE = 0.6
D1_TIMES = 1.5
D2_TIMES = 1.5
D3_PER_DOLLAR = 1.25
D3_HALF = 0.5
COST_RATIO = 0.124 / 0.072
D6_MULTIPLE = 1.25

N_MAX = 100
KEPT_OUT = 30
SPLIT_SEED = 20261214
EXAMPLE_LINES = (30, 250)
TEST_KINDS = ROOT / "initiator" / "logs" / "kinds_unseen_100_even_2026-10-12.txt"
CATALOG = ROOT / "initiator" / "catalog" / "kind_categories_2026-10-09.json"


def _exact(x):
    return Fraction(str(x))


def prover_word(row):
    word = (row.get("metrics") or {}).get("engine_alone")
    return word if word in ("proved", "timed_out") else "unmeasured"


def log_pick(log_row, field):
    """A log row's value for one pick: its rule type, whether its trait
    asked for an array, or the worked example it showed."""
    if field == "pattern_type":
        pattern = log_row.get("pattern")
        return pattern.split(":")[0].strip() if pattern else None
    if field == "array":
        return "array" in (log_row.get("trait") or "").lower()
    if field == "exemplar_id":
        return log_row.get("exemplar_id")
    raise ValueError(f"no pick called {field!r}")


def _id(row):
    return row.get("id") or key_of(row["verilog"])


def _roots(by_id):
    """{id: the id of its lineage's starting design}, following parent."""
    roots = {}
    for rid in by_id:
        seen, cur = [], rid
        while True:
            seen.append(cur)
            parent = by_id[cur].get("parent")
            if not parent or parent not in by_id or parent in seen:
                break
            cur = parent
        roots[rid] = cur
    return roots


def _base_group(row, rid):
    if row.get("construct"):
        return "kind: " + kind_name(row["construct"])
    seed = (row.get("open_source") or {}).get("seed")
    if seed:
        return "module: " + seed
    return "design: " + rid


def _groups(by_id, roots):
    """{id: group}. A design grown from two parents (parent2) joins the
    groups of both lineages, so none can sit on two sides of a split."""
    up = {}

    def find(g):
        up.setdefault(g, g)
        while up[g] != g:
            up[g] = up[up[g]]
            g = up[g]
        return g

    def join(a, b):
        a, b = find(a), find(b)
        if a != b:
            up[max(a, b)] = min(a, b)

    base = {rid: _base_group(by_id[roots[rid]], roots[rid]) for rid in by_id}
    for g in base.values():
        find(g)
    for rid, row in by_id.items():
        other = row.get("parent2")
        if other and other in by_id:
            join(base[rid], base[other])
    return {rid: find(g) for rid, g in base.items()}


def design_table(rows, labels, tries_summary, log_rows, kind_areas=None):
    """One dict per design, in the rows' order: id, key, generation,
    parent, root, group, kind, area, label, sound, prover, tries, solved,
    model_class, pattern_type, array, exemplar_id, lines (without
    comments), facts."""
    by_id = {}
    for row in rows:
        rid = _id(row)
        if rid in by_id:
            raise ValueError(f"id {rid} appears twice in the corpora")
        by_id[rid] = row
    roots = _roots(by_id)
    groups = _groups(by_id, roots)
    by_attempt = {(l.get("run_id"), l.get("attempt")): l for l in log_rows}
    tries_by_key = {s["key"]: s for s in tries_summary}
    table = []
    for rid, row in by_id.items():
        key = key_of(row["verilog"])
        root = by_id[roots[rid]]
        asked = by_attempt.get((root.get("source_run_id"),
                                root.get("source_attempt")))
        kind = kind_name(root["construct"]) if root.get("construct") else None
        label = labels.get(key)
        s = tries_by_key.get(key)
        tries = s["tries"] if s else None
        solved = s["solved"] if s else None
        table.append({
            "id": rid, "key": key, "generation": row.get("generation", 0),
            "parent": row.get("parent"), "root": roots[rid],
            "group": groups[rid], "kind": kind,
            "area": (kind_areas or {}).get(kind) if kind else None,
            "label": label, "sound": label in KEPT,
            "prover": prover_word(row),
            "tries": tries, "solved": solved,
            "model_class": model_class(solved, tries) if tries else None,
            **{f: (log_pick(asked, f) if asked else None) for f in PICKS},
            "lines": len(strip_comments(row["verilog"]).splitlines()),
            "facts": len(row.get("invariants") or []),
        })
    return table


def pick_table(table, log_rows, field):
    """Per value of one pick, for the starting designs: tries (from the
    log, failed ones included), passed, sound, and the sound ones the
    prover could not do alone, did not try, proved alone, and that our
    model found hard (of those it tried)."""
    tries = Counter(log_pick(l, field) for l in log_rows)
    starts = [d for d in table if d["generation"] == 0]
    values = {v for v in tries if v is not None}
    values |= {d[field] for d in starts if d[field] is not None}
    out = []
    for v in sorted(values, key=lambda v: (-tries.get(v, 0), str(v))):
        mine = [d for d in starts if d[field] == v]
        sound = [d for d in mine if d["sound"]]
        out.append({
            "field": field, "value": v, "tries": tries.get(v, 0),
            "passed": len(mine), "sound": len(sound),
            "sound_prover_hard": sum(d["prover"] == "timed_out"
                                     for d in sound),
            "sound_unmeasured": sum(d["prover"] == "unmeasured"
                                    for d in sound),
            "sound_proved": sum(d["prover"] == "proved" for d in sound),
            "sound_tried": sum(d["model_class"] is not None for d in sound),
            "sound_model_hard": sum(d["model_class"] in MODEL_HARD
                                    for d in sound)})
    return out


def is_hard(d, hard_by):
    if hard_by == "prover":
        return d["prover"] == "timed_out"
    if hard_by == "model":
        return d["model_class"] in MODEL_HARD
    raise ValueError(f"hard_by is prover or model, not {hard_by!r}")


def _sound_hard_starts(table, hard_by, where=lambda d: True):
    return sum(1 for d in table if d["generation"] == 0 and d["sound"]
               and is_hard(d, hard_by) and where(d))


def _f(x):
    return None if x is None else float(x)


def prover_predicts(table):
    """D1."""
    both = [d for d in table if d["sound"] and d["model_class"] is not None
            and d["prover"] in ("proved", "timed_out")]
    a = [d for d in both if d["prover"] == "timed_out"]
    b = [d for d in both if d["prover"] == "proved"]
    a_hard = sum(d["model_class"] in MODEL_HARD for d in a)
    b_hard = sum(d["model_class"] in MODEL_HARD for d in b)
    share_a = Fraction(a_hard, len(a)) if a else None
    share_b = Fraction(b_hard, len(b)) if b else None
    holds = bool(a and b) and share_a >= _exact(D1_SHARE) \
        and share_a >= _exact(D1_TIMES) * share_b
    return {"holds": holds, "hard_by": "prover" if holds else "model",
            "a": len(a), "a_model_hard": a_hard, "share_a": _f(share_a),
            "b": len(b), "b_model_hard": b_hard, "share_b": _f(share_b)}


def universality_rule(table, log_rows, hard_by):
    """D2."""
    tries = Counter(log_pick(l, "pattern_type") for l in log_rows)
    per = {}
    for ptype, n in tries.items():
        if ptype is None or not n:
            continue
        hard = _sound_hard_starts(table, hard_by,
                                  lambda d: d["pattern_type"] == ptype)
        per[ptype] = {"tries": n, "sound_hard": hard,
                      "yield": Fraction(hard, n)}
    mine = per.get(UNIVERSALITY)
    others = [v["yield"] for k, v in per.items() if k != UNIVERSALITY]
    if mine is None or not others:
        return {"holds": False, "universality": None, "others_mean": None,
                "ratio": None, "per_type": per}
    mean = sum(others) / len(others)
    holds = mine["yield"] > 0 and mine["yield"] >= _exact(D2_TIMES) * mean
    return {"holds": holds, "universality": float(mine["yield"]),
            "others_mean": float(mean),
            "ratio": float(mine["yield"] / mean) if mean else None,
            "per_type": per}


def array_rule(table, log_rows, hard_by, cost_ratio=COST_RATIO):
    """D3."""
    tries = Counter(log_pick(l, "array") for l in log_rows)
    arr_t, non_t = tries.get(True, 0), tries.get(False, 0)
    arr_h = _sound_hard_starts(table, hard_by, lambda d: d["array"] is True)
    non_h = _sound_hard_starts(table, hard_by, lambda d: d["array"] is False)
    cost = Fraction(cost_ratio).limit_denominator(10 ** 6)
    needed = _exact(D3_PER_DOLLAR) * cost
    per_try = None
    if arr_t and non_t and non_h:
        per_try = Fraction(arr_h, arr_t) / Fraction(non_h, non_t)
    first = per_try is not None and per_try >= needed
    if arr_t and non_t and not non_h and arr_h:
        first = True                    # arrays yield, the rest do not
    second, tried, model_hard = None, 0, 0
    if hard_by != "model":
        tried_rows = [d for d in table if d["generation"] == 0
                      and d["sound"] and d["array"] is True
                      and d["prover"] == "timed_out"
                      and d["model_class"] is not None]
        tried = len(tried_rows)
        model_hard = sum(d["model_class"] in MODEL_HARD for d in tried_rows)
        second = bool(tried) and \
            Fraction(model_hard, tried) >= _exact(D3_HALF)
    return {"holds": first and second is not False, "i": first,
            "ii": second, "per_try_ratio": _f(per_try),
            "needed": float(needed),
            "per_dollar_ratio": _f(per_try / cost if per_try else None),
            "array_tries": arr_t, "non_array_tries": non_t,
            "array_sound_hard": arr_h, "non_array_sound_hard": non_h,
            "array_prover_hard_tried": tried,
            "array_prover_hard_model_hard": model_hard}


def hard_mark(table, log_rows, hard_by, multiple=D6_MULTIPLE, tries=100):
    """D6."""
    r = Fraction(_sound_hard_starts(table, hard_by), len(log_rows))
    return math.ceil(_exact(multiple) * r * tries)


def split_for_training(table, n_max=N_MAX, kept_out=KEPT_OUT,
                       seed=SPLIT_SEED):
    """Step 4's three id lists, from sound designs our model tried.
    kept_out: whole groups made only of model-hard designs, drawn at
    random, never past `kept_out` designs. hard_arm: model-hard designs,
    almost first (more solved first), then never, up to `n_max`. easy_arm:
    easy designs by solved, most first, as many as the hard arm. A group
    holding hard and easy designs goes to the hard side, so no group is
    ever in two lists."""
    rng = random.Random(seed)
    usable = sorted((d for d in table
                     if d["sound"] and d["model_class"] is not None),
                    key=lambda d: d["id"])
    tiebreak = {d["id"]: rng.random() for d in usable}
    groups = defaultdict(list)
    for d in usable:
        groups[d["group"]].append(d)
    only_hard = sorted(g for g, ds in groups.items()
                       if all(d["model_class"] in MODEL_HARD for d in ds))
    rng.shuffle(only_hard)
    kept, kept_groups = [], set()
    for g in only_hard:
        if len(kept) >= kept_out:
            break
        if len(kept) + len(groups[g]) <= kept_out:
            kept_groups.add(g)
            kept.extend(groups[g])
    rest = {g: ds for g, ds in groups.items() if g not in kept_groups}
    hard_side = {g for g, ds in rest.items()
                 if any(d["model_class"] in MODEL_HARD for d in ds)}
    hard = [d for g in hard_side for d in rest[g]
            if d["model_class"] in MODEL_HARD]
    easy = [d for g, ds in rest.items() if g not in hard_side for d in ds]
    hard.sort(key=lambda d: (d["model_class"] != "almost", -d["solved"],
                             tiebreak[d["id"]]))
    easy.sort(key=lambda d: (-d["solved"], tiebreak[d["id"]]))
    hard = hard[:n_max]
    size = min(len(hard), len(easy))
    return {"hard_arm": [d["id"] for d in hard[:size]],
            "easy_arm": [d["id"] for d in easy[:size]],
            "kept_out": sorted(d["id"] for d in kept)}


# a register: declared `reg`, or written with <= as a statement
_WRITTEN = re.compile(
    r"(?:^|[;):]|\bbegin\b|\belse\b)\s*([A-Za-z_]\w*)\s*(?:\[[^\]]*\]\s*)*<=",
    re.M)


def registers(verilog):
    text = strip_comments(verilog)
    return wrapper_regs(text) | set(_WRITTEN.findall(text))


def example_candidates(table, rows, test_kinds=frozenset()):
    """Candidates for the new worked examples (task C3), best first:
    sound starting designs (an open-source design without a label counts,
    since it passed the checker) with no i_ce, 30-250 lines without
    comments, not a held-out kind, and at least one fact naming two or more
    registers. Ranked prover-hard first, then unmeasured, then proved
    alone; then model-hard first; then by facts naming two registers."""
    rows_by = {_id(r): r for r in rows}
    out = []
    for d in table:
        row = rows_by[d["id"]]
        open_source = bool(row.get("open_source"))
        if open_source:
            if d["label"] not in (None,) + KEPT:
                continue
        elif not (d["sound"] and d["generation"] == 0):
            continue
        if re.search(r"\bi_ce\b", row["verilog"]):
            continue
        if not EXAMPLE_LINES[0] <= d["lines"] <= EXAMPLE_LINES[1]:
            continue
        if d["kind"] and d["kind"] in test_kinds:
            continue
        regs = registers(row["verilog"])
        multi = [f for f in row.get("invariants") or []
                 if len(identifiers(f) & regs) >= 2]
        if not multi:
            continue
        out.append({"id": d["id"],
                    "source": "open-source" if open_source else "pilot",
                    "group": d["group"], "area": d["area"],
                    "lines": d["lines"], "facts": d["facts"],
                    "multi_register_facts": len(multi),
                    "prover": d["prover"], "model_class": d["model_class"]})
    rank = {"timed_out": 0, "unmeasured": 1, "proved": 2}
    out.sort(key=lambda c: (rank[c["prover"]],
                            c["model_class"] not in MODEL_HARD,
                            -c["multi_register_facts"], c["id"]))
    return out


def kind_areas(path=CATALOG):
    """{kind name: its area id} from the kinds catalog."""
    path = Path(path)
    if not path.exists():
        return {}
    catalog = json.loads(path.read_text())
    return {kind_name(k["name"]): k.get("category")
            for k in catalog.get("kinds", [])}


def _rows(path):
    return [json.loads(l) for l in Path(path).read_text().splitlines()
            if l.strip()]


def _ratio(n, d):
    return f"{n}/{d} ({n / d:.2f})" if d else f"{n}/0"


def _print_picks(table, log_rows):
    print("\nper try, starting designs (tries from the log, failed ones "
          "included):")
    print(f"  {'pick':34s} {'tries':>5} {'passed':>6} {'sound':>5} "
          f"{'prover-hard':>11} {'unmeasured':>10} {'proved':>6} "
          f"{'model-hard':>10}")
    for field in PICKS:
        for r in pick_table(table, log_rows, field):
            name = (("array trait" if r["value"] else "no array trait")
                    if field == "array" else str(r["value"]))
            model = (f"{r['sound_model_hard']}/{r['sound_tried']}"
                     if r["sound_tried"] else "-")
            print(f"  {name[:34]:34s} {r['tries']:>5} {r['passed']:>6} "
                  f"{r['sound']:>5} {r['sound_prover_hard']:>11} "
                  f"{r['sound_unmeasured']:>10} {r['sound_proved']:>6} "
                  f"{model:>10}")


def _write_lines(path, lines):
    path.parent.mkdir(parents=True, exist_ok=True)
    with open(path, "x") as fh:
        for line in lines:
            fh.write(line + "\n")


def main(argv=None):
    p = argparse.ArgumentParser(
        description="One table per design (labels, the prover's reading, "
                    "our model's tries, the initiator's picks) and the "
                    "plan's decision rules D1, D2, D3 and D6.")
    p.add_argument("--corpus", nargs="+", required=True)
    p.add_argument("--labels", nargs="+", required=True,
                   help="label files, a later one winning; FILE=CORPUS for "
                        "a file keyed by that corpus's ids")
    p.add_argument("--tries-summary", nargs="*", default=[],
                   help="initiator/model_tries.py --summary files")
    p.add_argument("--log", nargs="*", default=[],
                   help="initiator logs (the picks and the tries per pick)")
    p.add_argument("--hard-by", choices=("prover", "model"), default=None,
                   help="what 'hard' means in --out (default: D1's answer "
                        "when tries are given, else prover)")
    p.add_argument("--out", required=True, help="the table, with 'hard'")
    p.add_argument("--sound-ids-out", default=None,
                   help="ids of the sound designs, one per line")
    p.add_argument("--split-out", default=None,
                   help="folder for step 4's hard_arm_ids.txt, "
                        "easy_arm_ids.txt and kept_out_ids.txt")
    p.add_argument("--n-max", type=int, default=N_MAX,
                   help=f"most designs per arm (default {N_MAX})")
    p.add_argument("--kept-out", type=int, default=KEPT_OUT,
                   help=f"designs kept out (default {KEPT_OUT})")
    p.add_argument("--seed", type=int, default=SPLIT_SEED)
    p.add_argument("--examples", action="store_true",
                   help="rank candidates for the new worked examples")
    p.add_argument("--test-kinds", default=str(TEST_KINDS))
    args = p.parse_args(argv)

    out = Path(args.out)
    targets = [out]
    if args.sound_ids_out:
        targets.append(Path(args.sound_ids_out))
    split_dir = Path(args.split_out) if args.split_out else None
    if split_dir:
        targets += [split_dir / f"{n}_ids.txt"
                    for n in ("hard_arm", "easy_arm", "kept_out")]
    existing = [str(t) for t in targets if t.exists()]
    if existing:
        print(f"{existing[0]} already exists and is never written over; "
              "nothing was written", file=sys.stderr)
        return 2
    if split_dir and not args.tries_summary:
        print("--split-out needs --tries-summary (the split is by our "
              "model's tries); nothing was written", file=sys.stderr)
        return 2
    if args.examples and not Path(args.test_kinds).exists():
        # without it a held-out kind could become a worked example
        print(f"--examples needs the held-out kinds file {args.test_kinds}; "
              "nothing was written", file=sys.stderr)
        return 2

    rows = [r for path in args.corpus for r in _rows(path)]
    labels = load_labels(args.labels)
    summaries = [s for path in args.tries_summary for s in _rows(path)]
    # one model's tries only: step 4 serves four models in turn through the
    # same port (a trailing slash names the same model)
    models = sorted({str(s.get("served_model") or "").rstrip("/")
                     for s in summaries})
    if len(models) > 1:
        print("the tries summaries hold more than one model's tries ("
              + ", ".join(m or "a model not named" for m in models)
              + "); give one model's; nothing was written", file=sys.stderr)
        return 2
    log_rows = [l for path in args.log for l in _rows(path)]
    table = design_table(rows, labels, summaries, log_rows, kind_areas())

    starts = [d for d in table if d["generation"] == 0]
    grown = [d for d in table if d["generation"] > 0]
    print(f"designs: {len(table)} ({len(starts)} starts, {len(grown)} "
          f"grown); sound {sum(d['sound'] for d in table)} "
          f"({sum(d['sound'] for d in starts)} starts, "
          f"{sum(d['sound'] for d in grown)} grown)")
    for name, part in (("starts", starts), ("grown", grown)):
        c = Counter(d["prover"] for d in part if d["sound"])
        print(f"prover alone, sound {name}: proved {c['proved']}, "
              f"timed_out {c['timed_out']}, unmeasured {c['unmeasured']}")
    tried = [d for d in table if d["sound"] and d["model_class"]]
    if summaries:
        print("our model's tries were made by "
              + (models[0] or "a model the summary does not name"))
    if tried:
        c = Counter(d["model_class"] for d in tried)
        print(f"our model's tries, sound designs: {len(tried)} tried; never "
              f"{c['never']}, almost {c['almost']}, easy {c['easy']}")
    if log_rows:
        _print_picks(table, log_rows)

    print()
    d1 = prover_predicts(table) if tried else None
    if d1:
        print(f"D1: of {d1['a']} prover-hard sound designs our model found "
              f"{d1['a_model_hard']} hard ({d1['share_a'] or 0:.2f}); of "
              f"{d1['b']} proved alone, {d1['b_model_hard']} "
              f"({d1['share_b'] or 0:.2f}). Needs at least {D1_SHARE} and "
              f"{D1_TIMES} times: {'holds' if d1['holds'] else 'fails'} -> "
              f"hard means {d1['hard_by']}-hard")
    else:
        print("D1: no tries given (our model's tries come in step 3c)")
    hard_by = args.hard_by or (d1["hard_by"] if d1 else "prover")
    print(f"'hard' below and in --out means {hard_by}-hard")
    if log_rows:
        d2 = universality_rule(table, log_rows, hard_by)
        if d2["universality"] is not None:
            print(f"D2: Universality {d2['universality']:.3f} sound hard "
                  f"starts per try, the others {d2['others_mean']:.3f} on "
                  f"average (needs {D2_TIMES} times): "
                  f"{'holds' if d2['holds'] else 'fails'}")
        d3 = array_rule(table, log_rows, hard_by)
        print(f"D3: array tries "
              f"{_ratio(d3['array_sound_hard'], d3['array_tries'])}, "
              f"others {_ratio(d3['non_array_sound_hard'], d3['non_array_tries'])}"
              f"; per try {d3['per_try_ratio'] or 0:.2f} times, needs "
              f"{d3['needed']:.2f} (per dollar {D3_PER_DOLLAR}): "
              f"(i) {'holds' if d3['i'] else 'fails'}; (ii) "
              + ("skipped" if d3["ii"] is None else
                 "not known yet: our model has tried none of them"
                 if not d3["array_prover_hard_tried"] else
                 f"{d3['array_prover_hard_model_hard']} of "
                 f"{d3['array_prover_hard_tried']} prover-hard array "
                 f"starts model-hard: {'holds' if d3['ii'] else 'fails'}")
              + f" -> {'holds' if d3['holds'] else 'fails'}")
        n_hard = _sound_hard_starts(table, hard_by)
        print(f"D6: {n_hard} sound hard starts in {len(log_rows)} tries; "
              f"the step-6 mark is {hard_mark(table, log_rows, hard_by)} "
              "in 100 starts")

    split = None
    if split_dir:
        split = split_for_training(table, args.n_max, args.kept_out,
                                   args.seed)
        print(f"step 4: hard arm {len(split['hard_arm'])}, easy arm "
              f"{len(split['easy_arm'])}, kept out {len(split['kept_out'])}")
    if args.examples:
        test_kinds = kind_names(args.test_kinds)
        cands = example_candidates(table, rows, test_kinds)
        print(f"\nexample candidates: {len(cands)}")
        for c in cands:
            print(f"  {c['id']:10s} {c['source']:11s} area {c['area'] or '-':5s}"
                  f" {c['lines']:>4} lines, {c['facts']} facts "
                  f"({c['multi_register_facts']} name two registers), "
                  f"prover {c['prover']}, model {c['model_class'] or '-'}")

    def hard_of(d):
        if hard_by == "prover":
            return None if d["prover"] == "unmeasured" else \
                d["prover"] == "timed_out"
        return None if d["model_class"] is None else \
            d["model_class"] in MODEL_HARD

    _write_lines(out, (json.dumps(dict(d, hard=hard_of(d))) for d in table))
    print(f"\nwrote {len(table)} rows -> {out}")
    if args.sound_ids_out:
        ids = [d["id"] for d in table if d["sound"]]
        _write_lines(Path(args.sound_ids_out), ids)
        print(f"wrote {len(ids)} sound ids -> {args.sound_ids_out}")
    if split:
        for name in ("hard_arm", "easy_arm", "kept_out"):
            _write_lines(split_dir / f"{name}_ids.txt", split[name])
        print(f"wrote the three id lists -> {split_dir}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
