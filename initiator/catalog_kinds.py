"""Choose new hardware kinds for the generator mechanically, so the
choice is not ours.

Why: we built a map of what the evaluation set contains (7 Oct 2026).
Having seen it, any kinds we picked by hand could be steered by it, and
training data shaped like the test makes the scores untrustworthy. So
the kinds come from one call to a fresh model, with no system prompt and
no other context, asking for a broad catalog of digital hardware. The
prompt names neither the test set nor any variety from the map (pinned
by tests/test_catalog_kinds.py); it lists our existing 32 kinds only so
the model leaves them out. Repeated names are dropped, then a draw fixed
by a seed written down beforehand picks the kinds used.

Everything needed to repeat or audit the choice is saved in one record:
model, effort, time, the exact prompt, the raw reply, the parsed list,
the seed, the rule and the picked kinds. The picked kinds are written as
generator seed lines, one per line, in the format of constructs.txt.

  venv/bin/python initiator/catalog_kinds.py --dry       # no call
  venv/bin/python initiator/catalog_kinds.py             # one paid call

--use-all RECORD (7 Oct 2026: 150 were drawn, then all 250 wanted) writes
every kind in a saved record as generator lines, the seeded draw first
and the rest in reply order. No call, and still no hand choice, since
every kind returned is used.

  venv/bin/python initiator/catalog_kinds.py --use-all initiator/catalog/kinds_<run>.json
"""
import argparse
import json
import os
import random
import re
import sys
from datetime import date, datetime, timezone
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(HERE.parent / "extender"))

import llm_client                                             # noqa: E402

MODEL = "claude-opus-5-5"
EFFORT = "medium"
MAX_TOKENS = 32000
ASK = 250
PICK = 150
SEED = 20261007          # the day the choice was made, fixed beforehand
RULE = ("drop repeated names (case-insensitive, first kept), then "
        "random.Random(seed).sample(kinds, pick)")
OUT_DIR = HERE / "catalog"
OURS = HERE / "constructs.txt"

SCHEMA = {
    "type": "object",
    "properties": {"kinds": {"type": "array", "items": {
        "type": "object",
        "properties": {"name": {"type": "string"},
                       "description": {"type": "string"}},
        "required": ["name", "description"],
        "additionalProperties": False}}},
    "required": ["kinds"],
    "additionalProperties": False,
}

PROMPT = """\
List {n} distinct kinds of digital hardware building blocks. Together they
should form a broad, representative catalog of what digital designers
build: the kind of blocks found across digital design textbooks and
open-source hardware libraries.

For each kind give:
- name: a short name for the block;
- description: one sentence saying what the block does and what state it
  keeps (its registers or memories).

Rules:
- Every entry is a different kind of block, not a size or parameter
  variant of another entry.
- Describe the block only. Do not state any correctness property, rule or
  relationship that its state must satisfy.
- Leave out these kinds, which are already covered:
{ours}
"""


CATEGORY_SCHEMA = {
    "type": "object",
    "properties": {"categories": {"type": "array", "items": {
        "type": "object",
        "properties": {"name": {"type": "string"},
                       "description": {"type": "string"}},
        "required": ["name", "description"],
        "additionalProperties": False}}},
    "required": ["categories"],
    "additionalProperties": False,
}

CATEGORY_PROMPT = """\
List {n} distinct categories of digital hardware building blocks. Together
they should cover, broadly and representatively, what digital designers
build: the kinds of blocks found across digital design textbooks and
open-source hardware libraries.

For each category give:
- name: a short name;
- description: one sentence saying what the blocks in it do.

Every category must be clearly different from the others.
"""

KINDS_IN_CATEGORY_PROMPT = """\
List {k} distinct kinds of digital hardware building blocks in the
category "{category}": {description}

For each kind give:
- name: a short name for the block;
- description: one sentence saying what the block does and what state it
  keeps (its registers or memories).

Rules:
- Every entry is a different kind of block, not a size or parameter
  variant of another entry.
- Describe the block only. Do not state any correctness property, rule or
  relationship that its state must satisfy.
- Leave out these kinds, which are already covered:
{known}
"""


def build_category_prompt(n):
    return CATEGORY_PROMPT.format(n=n)


def build_kinds_prompt(k, category, known):
    return KINDS_IN_CATEGORY_PROMPT.format(
        k=k, category=category["name"], description=category["description"],
        known="\n".join(f"  - {x}" for x in known))


def parse_categories(text):
    obj = None
    if text:
        try:
            obj = json.loads(text)
        except json.JSONDecodeError:
            obj = llm_client.extract_json(text)
    items = obj.get("categories") if isinstance(obj, dict) else None
    out, seen = [], set()
    for c in items or []:
        if isinstance(c, dict) and str(c.get("name", "")).strip() and \
                str(c.get("description", "")).strip() and \
                c["name"].strip().lower() not in seen:
            seen.add(c["name"].strip().lower())
            out.append({"name": c["name"].strip(),
                        "description": c["description"].strip()})
    return out


def _call(prompt, schema):
    return llm_client.call_claude(model=MODEL, max_tokens=MAX_TOKENS,
                                  user=prompt, schema=schema, effort=EFFORT)


def by_category(n_categories, per_category, known, call=None, workers=4,
                progress=None):
    """One call for the categories, then one per category, in parallel.
    Kinds whose name repeats one we have, or an earlier one, are dropped
    and listed; near repeats are judged later and applied by --finish."""
    from concurrent.futures import ThreadPoolExecutor
    import threading
    call = call or _call
    lock = threading.Lock()
    state = {"done": 0, "total": 1 + n_categories, "input": 0, "output": 0}

    def counted(prompt, schema):
        out = call(prompt, schema)
        with lock:
            state["done"] += 1
            state["input"] += out[1].get("input", 0)
            state["output"] += out[1].get("output", 0)
            if progress:
                progress(state["done"], state["total"],
                         {"input": state["input"], "output": state["output"]})
        return out
    cat_prompt = build_category_prompt(n_categories)
    cat_text, usage, _ = counted(cat_prompt, CATEGORY_SCHEMA)
    categories = parse_categories(cat_text)
    state["total"] = 1 + len(categories)
    prompts = [build_kinds_prompt(per_category, c, known) for c in categories]
    with ThreadPoolExecutor(max_workers=workers) as ex:
        answers = list(ex.map(lambda q: counted(q, SCHEMA), prompts))
    total = {"input": usage.get("input", 0), "output": usage.get("output", 0)}
    seen = {k.strip().lower() for k in known}
    candidates, dropped = [], []
    for cat, (text, u, _) in zip(categories, answers):
        total["input"] += u.get("input", 0)
        total["output"] += u.get("output", 0)
        for k in parse(text) or []:
            key = k["name"].strip().lower()
            if key in seen:
                dropped.append(k["name"])
                continue
            seen.add(key)
            candidates.append(dict(k, category=cat["name"]))
    return {"timestamp": datetime.now(timezone.utc).isoformat(),
            "model": llm_client.model_label(MODEL), "effort": EFFORT,
            "max_tokens": MAX_TOKENS, "system_prompt": None,
            "prompts": {"categories": cat_prompt,
                        "kinds": {c["name"]: q for c, q in zip(categories, prompts)}},
            "replies": [cat_text] + [a[0] for a in answers],
            "usage": total, "categories": categories,
            "candidates": candidates, "dropped_repeats": dropped,
            "known_count": len(known)}


def known_kinds(out_dir, ours_file):
    """Every kind we already have: our original lines, and every kind any
    earlier picker run returned (drawn or not)."""
    known = [l.strip() for l in Path(ours_file).read_text().splitlines()
             if l.strip()]
    for rec in sorted(Path(out_dir).glob("kinds_*.json")):
        data = json.loads(rec.read_text())
        for key in ("kinds", "candidates"):
            for k in data.get(key) or []:
                known.append(k["name"])
    return list(dict.fromkeys(known))


def finish(record_path, verdicts_path, k, seed, out_dir):
    """Drop the candidates two judges found to repeat a kind we have or an
    earlier candidate, then draw `k` with the seed."""
    record_path = Path(record_path)
    rec = json.loads(record_path.read_text())
    verdicts = json.loads(Path(verdicts_path).read_text())
    cands = rec["candidates"]
    missing = [c["name"] for c in cands if c["name"] not in verdicts]
    if missing:
        sys.exit(f"no verdict for {len(missing)} candidates, e.g. "
                 f"{missing[:3]}; nothing was written")
    repeats = [c["name"] for c in cands if verdicts[c["name"]].get("repeat_of")]
    kept = [c for c in cands if not verdicts[c["name"]].get("repeat_of")]
    if len(kept) < k:
        sys.exit(f"only {len(kept)} kinds left after removing repeats, fewer "
                 f"than the {k} to keep; nothing was written")
    chosen = pick(kept, k, seed)
    out = Path(out_dir)
    lines = out / f"constructs_{rec['run_id']}_bycat.txt"
    lines.write_text("".join(construct_line(c) + "\n" for c in chosen))
    (out / f"kinds_{rec['run_id']}_bycat_finish.json").write_text(json.dumps({
        "from_record": record_path.name, "verdicts": Path(verdicts_path).name,
        "repeats_dropped": repeats, "kept": len(kept), "picked": k,
        "seed": seed, "chosen": chosen,
        "rule": ("drop candidates judged a repeat of a kind we have or of an "
                 "earlier candidate, then random.Random(seed).sample(kept, pick)"),
        "timestamp": datetime.now(timezone.utc).isoformat()}, indent=1))
    print(f"{len(cands)} candidates, {len(repeats)} repeats dropped, {k} drawn "
          f"with seed {seed} -> {lines}")
    return lines


def build_prompt(n, ours):
    return PROMPT.format(n=n, ours="\n".join(f"  - {k}" for k in ours))


def parse(text):
    """The kinds in reply order, repeated names dropped; None when the
    reply is missing, malformed or empty."""
    if not text:
        return None
    try:
        obj = json.loads(text)
    except json.JSONDecodeError:
        obj = llm_client.extract_json(text)
    items = obj.get("kinds") if isinstance(obj, dict) else None
    if not isinstance(items, list):
        return None
    out, seen = [], set()
    for k in items:
        if not (isinstance(k, dict) and isinstance(k.get("name"), str)
                and isinstance(k.get("description"), str)
                and k["name"].strip() and k["description"].strip()):
            continue
        key = k["name"].strip().lower()
        if key in seen:
            continue
        seen.add(key)
        out.append({"name": k["name"].strip(),
                    "description": k["description"].strip()})
    return out or None


def pick(kinds, k, seed):
    return random.Random(seed).sample(kinds, k)


def even_draw(items, k, seed):
    """`items` are (category, kind) pairs. Take one kind from every
    category, then a second from every category that still has one, and so
    on, until `k` are taken. The categories, and the kinds within each, are
    first put in a random order fixed by `seed` (kinds sorted by name
    before shuffling, so the input order does not matter). Returns the
    (category, kind) pairs in draw order. 9 Oct 2026: a plain draw followed
    our lists' lean towards textbook arithmetic."""
    if k > len(items):
        raise ValueError(f"cannot draw {k} from {len(items)}")
    rng = random.Random(seed)
    by = {}
    for cat, kind in items:
        by.setdefault(cat, []).append(kind)
    cats = sorted(by)
    rng.shuffle(cats)
    for c in cats:
        by[c].sort(key=lambda kind: kind["name"])
        rng.shuffle(by[c])
    out, depth = [], 0
    while len(out) < k:
        for c in cats:
            if depth < len(by[c]) and len(out) < k:
                out.append((c, by[c][depth]))
        depth += 1
    return out


def balanced_split(items, family, seed):
    """Split (category, kind) pairs into two halves with the same mix, so
    the two ways of making designs can be compared fairly (9 Oct 2026). A
    category with two kinds puts one in each half; categories with one
    kind are dealt to the halves in turn, family by family (`family` maps a
    category to its family), so every family's count differs by at most
    one and the halves differ in size by at most one. The order within each
    category and family is fixed by `seed`; the input order does not
    matter. Returns (first half, second half)."""
    rng = random.Random(seed)
    by = {}
    for cat, kind in items:
        by.setdefault(cat, []).append(kind)
    halves, singles = ([], []), []
    for cat in sorted(by):
        kinds = sorted(by[cat], key=lambda kind: kind["name"])
        if len(kinds) == 1:
            singles.append((cat, kinds[0]))
            continue
        rng.shuffle(kinds)
        for n, kind in enumerate(kinds):
            halves[n % 2].append((cat, kind))
    by_family = {}
    for cat, kind in singles:
        by_family.setdefault(family[cat], []).append((cat, kind))
    turn = 0
    for fam in sorted(by_family):
        group = by_family[fam]
        rng.shuffle(group)
        for pair in group:
            halves[turn % 2].append(pair)
            turn += 1
    return halves


def construct_line(kind):
    """One generator seed line, in the format of constructs.txt."""
    return " ".join(f"{kind['name']}: {kind['description']}".split())


def use_all(record_path, out_dir):
    """Every kind in a saved record, the seeded draw first, then the rest
    in reply order; a small note records how the list was made."""
    record_path = Path(record_path)
    rec = json.loads(record_path.read_text())
    picked = rec["picked"]
    rest = [k for k in rec["kinds"] if k not in picked]
    kinds = picked + rest
    out = Path(out_dir)
    out.mkdir(parents=True, exist_ok=True)
    lines = out / f"constructs_{rec['run_id']}_all.txt"
    lines.write_text("".join(construct_line(k) + "\n" for k in kinds))
    note = {"from_record": record_path.name, "count": len(kinds),
            "timestamp": datetime.now(timezone.utc).isoformat(),
            "rule": (f"every kind in the record: the {len(picked)} drawn with "
                     f"seed {rec['seed']} first, then the other {len(rest)} "
                     "in reply order; no new call")}
    (out / f"kinds_{rec['run_id']}_all.json").write_text(json.dumps(note, indent=1))
    print(f"{len(kinds)} kinds ({len(picked)} drawn + {len(rest)} more) -> {lines}")
    return lines


# --- drawing kinds nothing has used (8 Nov 2026) ------------------------------
# The rule of the 25 and 26 Oct 2026 draws (their notes:
# logs/kinds_unused_40_even_2026-10-2*_note.json), drawn then by one-off
# scripts, as code, so a draw can be repeated and checked.
CATEGORIES = OUT_DIR / "kind_categories_2026-10-09.json"
# the 9 Oct 2026 choice (catalog/constructs_150_even_2026-10-09_note.json):
# "the same job (a + b) with a different speed trick, or a trivial piece,
# holding no state; our designs are about relations between stored values"
STATELESS_ADDERS = ("Ripple-carry adder", "Carry-select adder",
                    "Kogge-Stone prefix adder", "Sparse-tree adder",
                    "Carry-increment adder", "Full subtractor",
                    "Borrow-propagate subtractor", "Incrementer",
                    "Absolute-value unit", "Signed-digit redundant adder")
# the 300 kinds of 9 Oct 2026 (the onestep/twostep files split them)
USED_LISTS = (OUT_DIR / "constructs_150_even_2026-10-09.txt",
              OUT_DIR / "constructs_150_even_2026-10-09_round2.txt")
LOGS = HERE / "logs"
DESIGNS = HERE.parent / "extender"


def _names(lines):
    return {l.split(":", 1)[0].strip() for l in lines
            if ":" in l and not l.lstrip().startswith("#")}


def used_names(lists, logs):
    """Kind names in the kinds lists `lists`, and in the "construct" of
    every record of every .jsonl file in the folders `logs`."""
    names = set()
    for path in lists:
        names |= _names(Path(path).read_text().splitlines())
    for folder in logs:
        for path in sorted(Path(folder).glob("*.jsonl")):
            with open(path, errors="replace") as fh:
                for line in fh:
                    if '"construct"' not in line:
                        continue
                    try:
                        c = json.loads(line).get("construct")
                    except ValueError:
                        continue
                    if isinstance(c, str):
                        names |= _names([c])
    return names


def unused_kinds(catalog=CATEGORIES, lists=None, logs=None):
    """(category, kind) pairs no design, training file or test has used:
    the newer checked kinds (not the original 32 the September designs
    used), minus the 10 adders with no state of their own, minus the kinds
    the two judges put in different areas, minus every kind in the 9 Oct
    lists or a kinds list in logs/, minus any construct in a generator log
    or an extender design file."""
    if lists is None:
        lists = list(USED_LISTS) + sorted(LOGS.glob("kinds_*.txt"))
    used = used_names(lists, [LOGS, DESIGNS] if logs is None else logs)
    out = []
    for k in json.loads(Path(catalog).read_text())["kinds"]:
        if k["source"] == "original_32" or k["name"] in STATELESS_ADDERS \
                or k["name"] in used:
            continue
        if (k.get("judge1") or {}).get("primary") != \
                (k.get("judge2") or {}).get("primary"):
            continue
        out.append((k["category"], k))
    return out


def draw_unused(n, seed, name, out_dir=LOGS, catalog=CATEGORIES, lists=None,
                logs=None):
    """even_draw(unused_kinds(), n, seed) written as generator lines to
    out_dir/<name>.txt, with a note of the pool, the rule and the seed
    beside it, as the earlier draws were. Returns the list's path."""
    left = unused_kinds(catalog, lists, logs)
    drawn = even_draw(left, n, seed)
    out = Path(out_dir) / f"{name}.txt"
    out.write_text("".join(construct_line(k) + "\n" for _, k in drawn))
    note = {"timestamp": datetime.now(timezone.utc).isoformat(),
            "what": f"{n} kinds none of which any design, training file or "
                    "test has used",
            "pool": "the newer checked kinds, minus the 10 adders with no "
                    "state, minus the kinds the judges disagreed on, minus "
                    "the 300 used on 9 Oct and every kinds list in "
                    "initiator/logs, minus any construct in a generator log "
                    "or an extender design file (catalog_kinds.unused_kinds)",
            "left": len(left), "rule": f"catalog_kinds.even_draw(left, {n}, seed)",
            "seed": seed,
            "categories_covered": len({c for c, _ in drawn})}
    (Path(out_dir) / f"{name}_note.json").write_text(json.dumps(note, indent=1)
                                                    + "\n")
    return out


# --- kinds a big run may use again (16 Nov 2026) --------------------------------
# Rishab: "alright let's do it". Every draw so far took kinds nothing had
# used, and 324 were left after the 15 Nov pilot; a run of thousands of
# starting designs has to come back to kinds that already have designs (its
# size and design-trait seeds still differ from try to try). The one thing
# that must not happen is a kind held out for a test turning up in training
# designs, so the held-out lists are read every time and, with none to
# read, nothing is drawn.
def held_out_lists(logs=LOGS):
    """The kinds lists held out for a test: logs/kinds_unseen_*.txt (the
    generation test's 100 kinds of 12 Oct 2026 are the first)."""
    return sorted(Path(logs).glob("kinds_unseen_*.txt"))


def reusable_kinds(catalog=CATEGORIES, keep_out=None, leave_out=()):
    """(category, kind) pairs a run may use whether or not designs of that
    kind exist: every checked kind of the catalog, the original 32 too,
    minus the 10 adders with no state of their own, minus the kinds the two
    judges put in different areas, minus every kind a held-out list names
    (`keep_out`, by default held_out_lists()), minus the kind names in
    `leave_out` (14 Dec 2026: the drops Rishab approves, read with
    read_leave_out). Raises ValueError when there is no held-out list to
    read."""
    lists = held_out_lists() if keep_out is None else list(keep_out)
    if not lists:
        raise ValueError("no held-out kinds list to keep out "
                         "(initiator/logs/kinds_unseen_*.txt); nothing was "
                         "drawn")
    held = set()
    for path in lists:
        held |= _names(Path(path).read_text().splitlines())
    out = []
    for k in json.loads(Path(catalog).read_text())["kinds"]:
        if k["name"] in STATELESS_ADDERS or k["name"] in held \
                or k["name"] in leave_out:
            continue
        if (k.get("judge1") or {}).get("primary") != \
                (k.get("judge2") or {}).get("primary"):
            continue
        out.append((k["category"], k))
    return out


def draw_reusable(n, seed, name, out_dir=OUT_DIR, catalog=CATEGORIES,
                  keep_out=None, leave_out=None):
    """even_draw(reusable_kinds(), n, seed) written as generator lines to
    out_dir/<name>.txt, with a note of the pool, the held-out lists, the
    rule and the seed beside it. `n` None takes every reusable kind.
    `leave_out`, leave-out files (read_leave_out), takes their kinds out
    of the pool first: the cleaned list (14 Dec 2026). Returns the list's
    path; an existing list is never written over. The list goes to the
    catalog folder, which is kept in git, so it reaches the cluster with
    the code; initiator/logs, where the held-out lists are, is not, so a
    draw is made on the laptop."""
    lists, gone, pool = _cleaned_pool(catalog, keep_out, leave_out)
    n = len(pool) if n is None else n
    if n > len(pool):
        raise ValueError(f"only {len(pool)} kinds can be reused; nothing "
                         "was drawn")
    out = _new_list_path(out_dir, name)
    drawn = even_draw(pool, n, seed)
    out.write_text("".join(construct_line(k) + "\n" for _, k in drawn))
    note = {"timestamp": datetime.now(timezone.utc).isoformat(),
            "what": f"{n} kinds for a run that may use a kind again: they "
                    "may already have designs, and none is held out for a "
                    "test",
            "pool": "every checked kind of the catalog, minus the 10 adders "
                    "with no state, minus the kinds the judges disagreed "
                    "on, minus every kind in a held-out list "
                    "(catalog_kinds.reusable_kinds)"
                    + (", minus every kind in a leave-out list" if gone
                       else ""),
            "left": len(pool),
            "held_out": _held_out_counts(lists),
            "rule": f"catalog_kinds.even_draw(reusable, {n}, seed)",
            "seed": seed,
            "categories_covered": len({c for c, _ in drawn})}
    if gone:
        note["left_out"] = {Path(p).name: len(names) for p, names in gone}
    (Path(out_dir) / f"{name}_note.json").write_text(json.dumps(note, indent=1)
                                                    + "\n")
    return out


# --- the cleaned pool and the 100-kind test list (14 Dec 2026) ----------------
# graded_oracle/harder_starting_designs_plan_2026-12-14.md, task A8. The
# 6 Dec check found at least 36 of the 911 reusable kinds say in their own
# text that they hold no state (the prover alone solved all 28 of their
# designs), and 31 old hand-written kinds (source original_32) that spell
# out the rule a design should hide; they already have 220 designs. Rishab
# reads the candidates and decides the drops; a drop list is a file of kind
# names given with --leave-out.

# Words with which a kind's own text says it holds no state. The 6 Dec
# count also caught "with no stored state", "no clocked registers" and
# "purely combinationally", which a first pattern missed.
STATELESS_WORDS = (
    r"\bstateless\b",
    r"\bno (?:\w+ ){0,2}state\b",
    r"\bno (?:\w+ ){0,2}(?:registers?|flip-?flops?)\b",
    r"\bno memory\b",
    r"\bwithout (?:\w+ ){0,2}(?:state|registers?)\b",
    r"\b(?:purely|pure|entirely|fully|strictly) combinational(?:ly)?\b",
)
# A weaker sign: a decoder "works combinationally", but so does the read
# port of a RAM that keeps its words.
WEAK_STATELESS_WORDS = (r"\bcombinational(?:ly)?\b",)


def _found(patterns, text):
    """The phrases the patterns find, as written, in the text's order."""
    hits = sorted((m.start(), m.group(0)) for pat in patterns
                  for m in re.finditer(pat, text, re.I))
    out = []
    for _, words in hits:
        if words not in out:
            out.append(words)
    return out


def stateless_candidates(catalog=CATEGORIES, keep_out=None):
    """[(kind, words, strong)] for the kinds of the reusable pool whose own
    text says they hold no state: `words` are the phrases as written,
    `strong` False when the only sign is "combinational". Strong ones
    first, each group by area, then name. Candidates for Rishab to read,
    never dropped by this."""
    rows = []
    for _, k in reusable_kinds(catalog, keep_out):
        text = f"{k['name']}: {k['description']}"
        strong = _found(STATELESS_WORDS, text)
        words = strong or _found(WEAK_STATELESS_WORDS, text)
        if words:
            rows.append((k, words, bool(strong)))
    rows.sort(key=lambda r: (not r[2], r[0]["category"], r[0]["name"]))
    return rows


def write_stateless_candidates(out, catalog=CATEGORIES, keep_out=None):
    """The candidates as a file to read: one line per kind, its name, the
    words that flagged it, then its area and text, apart by tabs. With
    only the lines of the kinds to drop kept, the same file serves as a
    leave-out list. Never writes over a file. Returns (path, kinds,
    strong)."""
    out = Path(out)
    if out.exists():
        raise FileExistsError(f"{out} exists; nothing was written")
    rows = stateless_candidates(catalog, keep_out)
    strong = sum(s for _, _, s in rows)
    head = [f"# Kinds of the reusable pool whose own text says they hold no "
            f"state ({date.today().isoformat()}).",
            "# Each line: the kind's name, the words that flagged it, then "
            "its area and text, apart by tabs.",
            f"# The first {strong} say it outright; the last "
            f"{len(rows) - strong} only say 'combinational': read those "
            "with care.",
            "# To drop kinds: keep their lines, delete the rest, save it as "
            "a new file and give it to --leave-out.",
            "# Made by: initiator/catalog_kinds.py --stateless-candidates"]
    out.write_text("\n".join(head + [
        f"{k['name']}\t{', '.join(words)}\t{k['category']}: "
        f"{k['description']}" for k, words, _ in rows]) + "\n")
    return out, len(rows), strong


def old_kinds_in_pool(catalog=CATEGORIES, keep_out=None):
    """The old hand-written kinds (source original_32) still in the reusable
    pool: 31 of the 32 on 14 Dec 2026."""
    return [k for _, k in reusable_kinds(catalog, keep_out)
            if k["source"] == "original_32"]


def write_old_kinds_leave_out(out_dir=OUT_DIR, catalog=CATEGORIES,
                              keep_out=None, day=None):
    """The old kinds as a leave-out list,
    out_dir/kinds_leave_out_original_<n>_<day>.txt, names one per line.
    Never writes over a file. Returns its path."""
    kinds = old_kinds_in_pool(catalog, keep_out)
    out = Path(out_dir) / (f"kinds_leave_out_original_{len(kinds)}_"
                           f"{day or date.today().isoformat()}.txt")
    if out.exists():
        raise FileExistsError(f"{out} exists; nothing was written")
    out.write_text(
        "# The old hand-written kinds (source original_32 in "
        "kind_categories_2026-10-09.json) still in the reusable pool.\n"
        "# The 6 Dec 2026 check found they spell out the rule a design "
        "should hide; they already have designs.\n"
        "# Made by: initiator/catalog_kinds.py --old-kinds-leave-out\n"
        + "".join(k["name"] + "\n" for k in kinds))
    return out


def read_leave_out(paths, catalog=CATEGORIES):
    """{path as given: set of kind names} from leave-out files: one kind
    name per line; text after a tab is a note; blank lines and lines
    starting with # are skipped. Every name must be a kind of the catalog:
    an unknown name raises ValueError naming it, so a misspelt name never
    leaves its kind in the pool unnoticed."""
    known = {k["name"] for k in json.loads(Path(catalog).read_text())["kinds"]}
    out, unknown = {}, []
    for path in paths:
        names = set()
        for line in Path(path).read_text().splitlines():
            if not line.strip() or line.lstrip().startswith("#"):
                continue
            name = line.split("\t", 1)[0].strip()
            if name in known:
                names.add(name)
            else:
                unknown.append(f"{name!r} ({Path(path).name})")
        out[str(path)] = names
    if unknown:
        raise ValueError(f"{len(unknown)} name(s) in the leave-out lists are "
                         f"not kinds of the catalog: {', '.join(unknown[:5])}"
                         "; nothing was drawn")
    return out


def _cleaned_pool(catalog, keep_out, leave_out):
    """(held-out lists, [(leave-out path, names)], pool)."""
    lists = held_out_lists() if keep_out is None else list(keep_out)
    gone = list(read_leave_out(leave_out or [], catalog).items())
    names = set().union(*(n for _, n in gone)) if gone else set()
    return lists, gone, reusable_kinds(catalog, lists, leave_out=names)


def _held_out_counts(lists):
    return {Path(p).name: len(_names(Path(p).read_text().splitlines()))
            for p in lists}


def _new_list_path(out_dir, name):
    out = Path(out_dir) / f"{name}.txt"
    for path in (out, Path(out_dir) / f"{name}_note.json"):
        if path.exists():
            raise FileExistsError(f"{path} exists; nothing was drawn")
    return out


def one_per_area(n, seed, name, out_dir=OUT_DIR, catalog=CATEGORIES,
                 keep_out=None, leave_out=None):
    """One kind from each of `n` areas of the cleaned pool (reusable kinds
    minus the `leave_out` files' kinds), never a held-out kind: even_draw
    takes one kind per area in an order fixed by `seed`, so with `n` no
    more than the areas left, no area gives two. Written as generator lines
    to out_dir/<name>.txt with a note; never over a file. Returns the
    list's path."""
    lists, gone, pool = _cleaned_pool(catalog, keep_out, leave_out)
    areas = len({c for c, _ in pool})
    if n > areas:
        raise ValueError(f"only {areas} areas have a kind left; nothing was "
                         "drawn")
    out = _new_list_path(out_dir, name)
    drawn = even_draw(pool, n, seed)
    assert len({c for c, _ in drawn}) == n, "an area gave two kinds"
    out.write_text("".join(construct_line(k) + "\n" for _, k in drawn))
    note = {"timestamp": datetime.now(timezone.utc).isoformat(),
            "what": f"{n} kinds, one from each of {n} areas, for a test of "
                    "starting designs; none is held out for a test",
            "pool": "the cleaned pool: every reusable kind "
                    "(catalog_kinds.reusable_kinds) minus every kind in a "
                    "leave-out list",
            "left": len(pool), "areas": areas, "areas_drawn": n,
            "held_out": _held_out_counts(lists),
            "left_out": {Path(p).name: len(names) for p, names in gone},
            "rule": f"catalog_kinds.even_draw(cleaned, {n}, seed): one kind "
                    "from each area, areas in an order fixed by the seed",
            "seed": seed}
    (Path(out_dir) / f"{name}_note.json").write_text(json.dumps(note, indent=1)
                                                    + "\n")
    return out


def main(argv=None):
    p = argparse.ArgumentParser(
        description="Choose new hardware kinds with one call to a fresh model.")
    p.add_argument("--ask", type=int, default=ASK, help="kinds to ask for")
    p.add_argument("--pick", type=int, default=PICK, help="kinds to keep")
    p.add_argument("--seed", type=int, default=SEED)
    p.add_argument("--ours", default=str(OURS),
                   help="our existing kinds, one per line, to leave out")
    p.add_argument("--out-dir", default=str(OUT_DIR))
    p.add_argument("--dry", action="store_true",
                   help="print the prompt; no call")
    p.add_argument("--use-all", default=None, metavar="RECORD",
                   help="write every kind in a saved record; no call")
    p.add_argument("--by-category", action="store_true",
                   help="categories first, then kinds per category (paid)")
    p.add_argument("--categories", type=int, default=40)
    p.add_argument("--per-category", type=int, default=25)
    p.add_argument("--finish", default=None, metavar="RECORD",
                   help="apply near-repeat verdicts to a by-category record "
                        "and draw --pick kinds; no call")
    p.add_argument("--verdicts", default=None)
    p.add_argument("--draw-unused", type=int, default=None, metavar="N",
                   help="draw N kinds nothing has used, with --seed, into "
                        "logs/<--name>.txt and its note; no call")
    p.add_argument("--draw-reusable", type=int, default=None, metavar="N",
                   help="draw N kinds for a big run, with --seed, into "
                        "catalog/<--name>.txt and its note: a kind may already "
                        "have designs, but never one held out for a test "
                        "(logs/kinds_unseen_*.txt); 0 takes every such "
                        "kind; no call")
    p.add_argument("--name", default=None,
                   help="with --draw-unused, --draw-reusable or "
                        "--one-per-area: the list's name, e.g. "
                        "kinds_unused_20_even_2026-11-08")
    p.add_argument("--leave-out", action="append", default=None,
                   metavar="FILE",
                   help="with --draw-reusable or --one-per-area: kind names "
                        "to take out of the pool, one per line (text after "
                        "a tab is a note); an unknown name stops the draw; "
                        "may be given more than once")
    p.add_argument("--one-per-area", type=int, default=None, metavar="N",
                   help="one kind from each of N areas of the cleaned pool "
                        "(needs --leave-out), with --seed, into "
                        "catalog/<--name>.txt and its note; never a held-out "
                        "kind; no call")
    p.add_argument("--stateless-candidates", action="store_true",
                   help="write the kinds whose own text says they hold no "
                        "state, with the words that flagged them, to "
                        "catalog/<--name or kinds_stateless_candidates_"
                        "<today>>.txt, for Rishab to read; no call")
    p.add_argument("--old-kinds-leave-out", action="store_true",
                   help="write the old hand-written kinds still in the pool "
                        "as a leave-out list, catalog/kinds_leave_out_"
                        "original_<n>_<today>.txt; no call")
    args = p.parse_args(argv)
    if args.stateless_candidates:
        name = args.name or \
            f"kinds_stateless_candidates_{date.today().isoformat()}"
        out, count, strong = write_stateless_candidates(OUT_DIR / f"{name}.txt")
        print(f"{count} candidate kinds ({strong} say outright that they hold "
              f"no state) -> {out}")
        return
    if args.old_kinds_leave_out:
        print(f"old kinds leave-out list -> {write_old_kinds_leave_out()}")
        return
    if args.one_per_area is not None:
        if not args.name:
            sys.exit("--one-per-area needs --name; nothing was drawn")
        if not args.leave_out:
            sys.exit("--one-per-area draws from the cleaned pool: give the "
                     "approved drops with --leave-out; nothing was drawn")
        out = one_per_area(args.one_per_area, args.seed, args.name,
                           leave_out=args.leave_out)
        print(f"{args.one_per_area} kinds, one per area -> {out}")
        return
    if args.draw_reusable is not None:
        if not args.name:
            sys.exit("--draw-reusable needs --name; nothing was drawn")
        extra = {"leave_out": args.leave_out} if args.leave_out else {}
        out = draw_reusable(args.draw_reusable or None, args.seed, args.name,
                            **extra)
        print(f"reusable kinds -> {out}")
        return
    if args.draw_unused:
        if not args.name:
            sys.exit("--draw-unused needs --name; nothing was drawn")
        out = draw_unused(args.draw_unused, args.seed, args.name)
        print(f"{args.draw_unused} kinds -> {out}")
        return
    if args.use_all:
        use_all(args.use_all, args.out_dir)
        return
    if args.finish:
        if not args.verdicts:
            sys.exit("--finish needs --verdicts")
        finish(args.finish, args.verdicts, args.pick, args.seed, args.out_dir)
        return
    if args.by_category:
        known = known_kinds(args.out_dir, args.ours)
        if args.dry:
            print(build_category_prompt(args.categories))
            print(build_kinds_prompt(args.per_category,
                                     {"name": "<category>",
                                      "description": "<from the first call>"},
                                     known)[:1500] + "\n...")
            print(f"{1 + args.categories} calls; {len(known)} known kinds left out")
            return
        need = ("OPENROUTER_API_KEY" if llm_client.provider() == "openrouter"
                else "ANTHROPIC_API_KEY")
        if not os.environ.get(need):
            sys.exit(f"{need} is not set, so no call was made")
        from distractor import Spinner
        spinner = Spinner(f"picking kinds: 0/{1 + args.categories} calls done",
                          always=True)

        def progress(done, total, usage):
            cost = llm_client.dollars(MODEL, usage["input"], usage["output"])
            spinner.label = (f"picking kinds: {done}/{total} calls done, "
                             f"${cost:.2f} so far")
        with spinner:
            rec = by_category(args.categories, args.per_category, known,
                              progress=progress)
        rec["run_id"] = datetime.now().strftime("%Y-%m-%d_%Hh%Mm%Ss")
        out = Path(args.out_dir)
        out.mkdir(parents=True, exist_ok=True)
        path = out / f"kinds_bycat_{rec['run_id']}.json"
        path.write_text(json.dumps(rec, indent=1))
        cost = llm_client.dollars(MODEL, rec["usage"]["input"],
                                  rec["usage"]["output"])
        print(f"{len(rec['categories'])} categories, {len(rec['candidates'])} "
              f"new candidate kinds, {len(rec['dropped_repeats'])} exact "
              f"repeats dropped (${cost:.2f}) -> {path}")
        print("next: two judges check near repeats; then --finish")
        return

    ours = [l.strip() for l in Path(args.ours).read_text().splitlines()
            if l.strip()]
    prompt = build_prompt(args.ask, ours)
    if args.dry:
        print(prompt)
        print(f"one call to {MODEL} (effort {EFFORT}); keeps {args.pick} of "
              f"the {args.ask} asked for, seed {args.seed}")
        return
    need = ("OPENROUTER_API_KEY" if llm_client.provider() == "openrouter"
            else "ANTHROPIC_API_KEY")
    if not os.environ.get(need):
        sys.exit(f"{need} is not set, so no call was made")

    from distractor import Spinner
    with Spinner(f"asking {MODEL} for {args.ask} kinds (one call)", always=True):
        text, usage, stop = llm_client.call_claude(
            model=MODEL, max_tokens=MAX_TOKENS, user=prompt, schema=SCHEMA,
            effort=EFFORT)
    kinds = parse(text)
    stamp = datetime.now().strftime("%Y-%m-%d_%Hh%Mm%Ss")
    chosen = pick(kinds, args.pick, args.seed) \
        if kinds and len(kinds) >= args.pick else None
    record = {"run_id": stamp,
              "timestamp": datetime.now(timezone.utc).isoformat(),
              "model": llm_client.model_label(MODEL), "effort": EFFORT,
              "max_tokens": MAX_TOKENS, "system_prompt": None,
              "prompt": prompt, "raw_reply": text, "stop": stop,
              "usage": usage, "asked": args.ask, "kinds": kinds,
              "pick": args.pick, "seed": args.seed, "rule": RULE,
              "picked": chosen, "ours_file": Path(args.ours).name}
    out = Path(args.out_dir)
    out.mkdir(parents=True, exist_ok=True)
    (out / f"kinds_{stamp}.json").write_text(json.dumps(record, indent=1))
    if chosen is None:
        sys.exit(f"the reply gave {len(kinds or [])} usable kinds, fewer than "
                 f"the {args.pick} to keep; the reply is saved in "
                 f"kinds_{stamp}.json and no kind list was written")
    lines = out / f"constructs_{stamp}.txt"
    lines.write_text("".join(construct_line(k) + "\n" for k in chosen))
    dollars = llm_client.dollars(MODEL, usage.get("input", 0),
                                 usage.get("output", 0))
    print(f"{len(kinds)} kinds returned, {args.pick} picked with seed "
          f"{args.seed} (${dollars:.2f})")
    print(f"record: {out / f'kinds_{stamp}.json'}")
    print(f"kinds for the generator: {lines}")


if __name__ == "__main__":
    main()
