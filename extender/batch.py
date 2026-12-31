"""Step 7 — close the loop. A JSONL work queue and a while loop; not an
agenda framework.

Stopping conditions, per the directive:
- a branch stops extending when the main proof of its without-run
  reaches the checker's own limit (300 s; until 17 Oct 2026 it was 60 s
  on the slowest run, which the 120 s second opinion alone could cross),
  when the design passes 1000 lines, or after three consecutive failures
  on that branch;
- the run stops at a HARD CAP of LLM calls, because the loop is
  recursive and an unbounded one is how a budget disappears overnight.

Every attempt is logged with task_id + attempt number (format failures
retry the same task up to three attempts — the step-6 requirement, so
failed-vs-fixed pairs are future preference data). Since 22 Oct 2026 a
retry's question ends with why the attempt before it was sent back
(retry_lesson). Accepted children promote immediately and join the
frontier, which is what makes the loop recursive: children of children
get extended in the same run.

A step whose verdict came from the checker's time limit is checked once
more with a longer limit before it is routed (--recheck-timeout-s, 900 s by
default), and with --log-dir a run's proofs go in <log-dir>/proofs, next to
its logs (21 Oct 2026).

Rows the automatic engine (abc pdr) could not prove without facts are
grown first (metrics.engine_alone; --no-prefer-engine-hard turns it off),
and every answer to an extension question is also saved as an `extend`
training example in distill_extensions.jsonl, next to the extension log
(21 Oct 2026).

A run with --log-dir ends with a realism report, written to
<log-dir>/realism_report.txt and printed: how the kept designs compare
with real open-source hardware, and what the run cost
(realism_report.py, 21 Oct 2026). A report that fails never fails the run.

  venv/bin/python extender/batch.py --dry --max-calls 20      # plan only
  venv/bin/python extender/batch.py --max-calls 20 --seed 1   # spend money
"""
import argparse
import json
import os
import random
import sys
import threading
import time
from collections import Counter, defaultdict, deque
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
sys.path.insert(0, str(HERE))

from extend import (BIG_MOVES, MOVE_WEIGHTS, NEW_DEPTHS,          # noqa: E402
                    SECOND_PROPERTY_RATE,
                    REPLICATE_SCHEMA, SECOND_SCHEMA,
                    COMPOSE_SCHEMA, PARTNER_SCHEMA, SYSTEM_PROMPT,
                    build_prompt, call_model, compose_prompt, expand_facts,
                    expose_for_wrapper, grade_compose, grade_replicate,
                    grade_step4, keep_reasoning, partner_prompt,
                    structural_schema, wrappable)
import asking                                                     # noqa: E402
import distill_log                                                # noqa: E402
import llm_client                                                 # noqa: E402
from build_corpus import (engine_alone_share, extract_asserts,    # noqa: E402
                          honest_lines, without_main_s)
from distractor import (Spinner, dump, OUT_LOG, MODEL, EFFORT,    # noqa: E402
                        GRADE_KWARGS, build_prompt as distractor_prompt,
                        call_model as distractor_call, grade_extension)
from promote import (FIXER_QUEUE, child_top, children, history,   # noqa: E402
                     lineage,
                     promote, ratchet, route, step_kind,
                     what_was_added)
import distractor                                                # noqa: E402
import freeze_check                                              # noqa: E402
import gates                                                     # noqa: E402
import moves_check                                               # noqa: E402
import sense_check                                               # noqa: E402

import contextlib
import functools

# How many answers are checked at once. None (no limit) unless --batch sets
# it: a batch returns many answers together, and checking them all at the
# same time would push checks past their time limit and change verdicts.
GRADE_SLOTS = None

# Designs the run does not grow from, as a parent or as a partner (16 Nov
# 2026, Rishab: "alright let's do it"). In the pilot of 15 Nov the extender
# grew designs nobody had labeled yet: 19 of its 86 kept designs came from a
# parent later found wrong or borderline and 16 of those 19 were wrong
# themselves, against 14 of the 67 grown from a sound parent. So the
# starting designs are labeled first (label_designs.py) and --labels hands
# the run that file: a design labeled wrong is left out, and so is a
# starting design the labels do not mention, because nobody reviewed it. A
# grown design with no label is grown as before; the run makes those itself.
NOT_GROWN = frozenset()


def left_out_by_labels(corpus_rows, labels):
    """The ids `labels` (label_designs.labels_by_key) keep from growing."""
    return frozenset(
        r["id"] for r in corpus_rows
        if labels.get(r["id"]) == "wrong"
        or (not r.get("generation") and r["id"] not in labels))


# This run's moves_check.MovesCheck, --moves-check: a design that stands
# still is not grown from, nor offered as a partner (30 Dec 2026).
MOVES = None


def _leave_out(ids):
    global NOT_GROWN
    NOT_GROWN = NOT_GROWN | frozenset(ids)


def left_out_standing_still(corpus_rows, look, workers):
    """The ids whose design does not pass the check, or gets no answer from
    it. A design that is left out already is not looked at."""
    rows = [r for r in corpus_rows if r["id"] not in NOT_GROWN]
    with ThreadPoolExecutor(max(1, workers)) as pool:
        got = list(pool.map(look, rows))
    return {r["id"]: why for r, (ok, why) in zip(rows, got) if ok is not True}


def look_at_child(record, parent):
    """The check of a step that will be kept: record["moves"]."""
    if MOVES is None or route(record.get("verdict", "ERROR")) != "accept":
        return
    with _grading():
        ok, why = MOVES({"id": record.get("extension_id"),
                         "verilog": record["child_verilog"],
                         "top_module": child_top(record, parent),
                         "invariants": record.get("invariants", []),
                         "clock": parent.get("clock", "clk")})
    record["moves"] = {"ok": ok, "why": why}


# The second-model review (sense_check.py) of every proved step; a step it
# rejects is not kept, so only designs it keeps are grown further (every
# step since 18 Oct 2026, combinations and copies before). Off until it has
# been tried on the hand-labelled trials; --sense-check.
SENSE_CHECK = False


def _grading():
    return GRADE_SLOTS if GRADE_SLOTS is not None else contextlib.nullcontext()


# with --workers > 1, main() sets Spinner.quiet (per-step spinners would
# draw over each other) and runs one pool-wide spinner fed by PROGRESS
PROGRESS = {"done": 0, "total": 0, "spinner": None}
_progress_lock = threading.Lock()

CORPUS = HERE / "corpus.jsonl"
QUEUE_LOG = HERE / "logs" / "batch_queue.jsonl"

# branch stop: the main proof without facts reached the checker's own
# limit (was 60 s on any run: 7 of 17 children stopped on 15 Oct, 4 of them
# only because the 120 s second opinion was slow)
MAX_WITHOUT_S = float(GRADE_KWARGS["timeout_s"])
MAX_LINES = 1000          # branch stop: about what one training example holds
BRANCH_FAILS = 3          # branch stop: three consecutive failures
MAX_GEN = 12              # was 6 (and 3 before it): real blocks are about
                          # 1,900 lines; ours start at about 70 (17 Oct 2026)
MAX_ATTEMPTS = 3          # per-task retries on format failures
MULTIPLIER_RATE = 0.25    # replicate/compose share when eligible (0.15, then
                          # 0.4 on 17 Oct; 0.25 since 18 Oct: they grow a
                          # design 2-4x a step, but gave 1 good design in 15)
DISTRACTOR_RATE = 1 / 6   # the control: irrelevant logic, invariants verbatim.
                          # The only move that lowers coi_ratio — without it
                          # every extension lands inside the cone and the
                          # metric drifts the wrong way with depth.
MAX_SAME_KIND = 2         # steps of one kind per family (18 Oct 2026: one
                          # family got five buffers in a row, all weak)
# 19 Oct 2026: the limit counted the step's label, not the job it does, so
# it also stopped a third sub-unit with a different job; real blocks have
# about 5 modules. The history in the question and the reviewer's own-job
# question guard against repeats for these two.
NO_LIMIT_KINDS = ("SUBUNIT", "STORAGE")
COPIES = False            # replicate: 2 good designs in 13, then 0 kept in 3
                          # in the 18 Oct good-growth trial (19 Oct 2026)
# combine: the model picks its partner from a short list of small starting
# designs, or says none fits (extend.partner_prompt, 19 Oct 2026)
PARTNER_CHOICES = 8
PARTNER_MAX_LINES = 200

# a synthlab run may set some of the numbers above (asking.py)
asking.numbers("extender", globals())

# What the reviewer and the design checks turned down on each design in
# this run, for the next question about it (19 Oct 2026: the reviewer
# rejected the same credit pool three times on one design).
REJECTED = defaultdict(list)
_rejected_lock = threading.Lock()
# turned down for what the step does, not for how the answer was written
# 26 Oct 2026, Rishab approved (change 3): a step whose items the checker's
# own search found lost (ITEMS_LOST) is remembered too, with its one-line
# reason; a broken declaration (STREAM_INVALID) or a new input (NEW_INPUT)
# is how the answer was written, retried with its lesson instead
# 8 Nov 2026: and a step the freeze check saw stop for good (FREEZES)
REMEMBERED = ("NONSENSE", "ITEMS_LOST", "FREEZES") + gates.VERDICTS


def rejection_note(record):
    """`kind: what it added. Rejected: why` for a turned-down step."""
    kind = record.get("move") or record.get("ext_type")
    why = str(record.get("reason") or "").replace("sense check: ", "")
    return " ".join(f"{kind}: {what_was_added(record)} Rejected: "
                    f"{why[:300]}".split())


def without_wall(record):
    """Main proof wall time on the without leg — the number the branch
    stop reads (build_corpus.without_main_s)."""
    return without_main_s(record)


def extendable(row, without_s, max_gen=MAX_GEN):
    """`without_s` is the time just measured; a row carried into a new run
    has its own on file (metrics.without_main_s), so the stop holds across
    runs as well as within one."""
    if row.get("id") in NOT_GROWN:
        return False
    if row.get("generation", 0) >= max_gen:
        return False
    if len(row["verilog"].splitlines()) > MAX_LINES:
        return False
    if without_s is None:
        without_s = (row.get("metrics") or {}).get("without_main_s")
    if without_s is not None and without_s > MAX_WITHOUT_S:
        return False
    return True


# Rows the automatic engine could not prove alone are grown first (21 Oct
# 2026, Rishab approved: "make all 1-8 changes"). The checker's abc pdr run
# proved the property with no helper facts for 79% of the 252 starting
# designs, so a real tool would need no hand-written facts for them; Gary
# (formal verification expert): engineers write facts by hand where the
# engines get stuck. A stable preference: the engine ran out of time first,
# then it failed or was not tried, then it proved the property alone. A row
# without the metric (made before 21 Oct) ranks with "not tried", so it is
# not pushed back. Within one rank the run's own order holds.
ENGINE_RANK = {"timed_out": 0, "error": 1, "not_tried": 1, "proved": 2}


def engine_word(row):
    """The row's metrics.engine_alone (build_corpus.engine_alone), or
    "unknown" for a row made before 21 Oct 2026."""
    return (row.get("metrics") or {}).get("engine_alone") or "unknown"


def engine_rank(row):
    """0 when the engine ran out of time on the row, 2 when it proved the
    row alone, 1 otherwise (failed, not tried, or not known)."""
    return ENGINE_RANK.get(engine_word(row), 1)


def engine_hard_first(rows):
    """`rows` in engine_rank order, keeping their order within a rank."""
    return sorted(rows, key=engine_rank)


def join_frontier(frontier, row, prefer=True):
    """Put `row` back in the frontier: at the back, or with the preference
    on, after the last row ranked no better, so a row the engine could not
    prove alone does not wait behind rows it proved."""
    if not prefer:
        frontier.append(row)
        return
    rank = engine_rank(row)
    for i in range(len(frontier) - 1, -1, -1):
        if engine_rank(frontier[i]) <= rank:
            frontier.insert(i + 1, row)
            return
    frontier.appendleft(row)


# Which hardware groups are combined (18 Oct 2026). Partners drawn from the
# whole corpus gave 0 good combinations out of 7 in the 17 Oct trial: a
# power sequencer feeding a DCT, a CRC checker or a random-number generator,
# a breakpoint unit feeding a multiplier. A design may now be combined only
# with one from its own group or a group it is commonly wired to; a
# judgement call over the catalog's 17 groups, read both ways.
_NEAR = {
    "memory": {"interface", "interconnect", "processor", "DSP",
               "video/image", "networking", "accelerators",
               "data integrity", "test/debug"},
    "interface": {"peripherals", "networking", "data integrity",
                  "interconnect", "crypto", "video/image"},
    "interconnect": {"processor", "networking", "test/debug",
                     "accelerators"},
    "processor": {"peripherals", "control", "arithmetic", "test/debug"},
    "DSP": {"arithmetic", "video/image", "accelerators"},
    "arithmetic": {"crypto", "accelerators"},
    "crypto": {"data integrity"},
    "data integrity": {"networking"},
    "clocking/reset/power": {"control", "peripherals"},
    "control": {"peripherals"},
}
GROUP_FIT = {}
for _g, _near in _NEAR.items():
    for _h in _near:
        GROUP_FIT.setdefault(_g, set()).add(_h)
        GROUP_FIT.setdefault(_h, set()).add(_g)
CATALOG = HERE.parent / "initiator" / "catalog" / \
    "kind_categories_2026-10-09.json"
_KIND_GROUP = None


def _kind_group(kind):
    global _KIND_GROUP
    if _KIND_GROUP is None:
        cat = json.loads(CATALOG.read_text()) if CATALOG.exists() else \
            {"areas": [], "kinds": []}
        group = {a["id"]: a["group"] for a in cat["areas"]}
        _KIND_GROUP = {k["name"].strip(): group.get(k["category"])
                       for k in cat["kinds"]}
    return _KIND_GROUP.get(kind)


def design_groups(row, by_id, _seen=None):
    """The hardware groups a design belongs to: its kind's group, or for a
    grown design the groups of the designs it was grown from."""
    seen = _seen if _seen is not None else set()
    if row is None or row["id"] in seen:
        return set()
    seen.add(row["id"])
    kind = (row.get("construct") or "").split(":", 1)[0].strip()
    if kind and _kind_group(kind):
        return {_kind_group(kind)}
    out = set()
    for pid in (row.get("parent"), row.get("parent2")):
        if pid:
            out |= design_groups(by_id.get(pid), by_id, seen)
    return out


def fits(a, b, by_id):
    """May these two designs be combined? Same group, or groups commonly
    wired together; never when either group is unknown."""
    ga, gb = design_groups(a, by_id), design_groups(b, by_id)
    return any(x == y or y in GROUP_FIT.get(x, ()) for x in ga for y in gb)


def copies_that_fit(n_facts):
    """How many copies keep the restated fact list (one renamed set per
    copy, plus the pool's own) within gates.MAX_FACTS."""
    return [n for n in (4, 6) if n * n_facts + 1 <= gates.MAX_FACTS]


_HONEST = {}


def _honest(row):
    """honest_lines of a row, remembered: the sampler asks it of every
    possible partner, every task."""
    key = (row.get("id"), hash(row["verilog"]))
    if key not in _HONEST:
        _HONEST[key] = honest_lines(row["verilog"])
    return _HONEST[key]


def kinds_used(row, by_id):
    """How many steps of each kind made this design (promote.step_kind)."""
    return Counter(step_kind(r) for r in lineage(row, by_id))


def sample_task(rng, parent, corpus_rows):
    """One weighted task for a parent, or None when its family has used
    every limited kind of step MAX_SAME_KIND times and the unlimited ones
    cannot be drawn. GUARD, SPLIT, BOUND and LEDGER are weight 0; the
    distractor runs at ~1-in-6; a combination only for a parent a wrapper
    can reach, after the port step (extend.wrappable), offering the model
    up to PARTNER_CHOICES small starting designs that fit (fits) while the
    facts stay within gates.MAX_FACTS; copies only with COPIES."""
    eligible_self = wrappable(parent)
    # compact facts count once (21 Oct 2026)
    n_facts = len(parent.get("invariants_compact") or parent["invariants"])
    by_id = {r["id"]: r for r in corpus_rows}
    used = kinds_used(parent, by_id)

    def allowed(kind):
        return kind in NO_LIMIT_KINDS or used[kind] < MAX_SAME_KIND

    partners = [r for r in corpus_rows
                if r["id"] != parent["id"]
                and r["id"] not in NOT_GROWN
                and r.get("generation", 0) == 0
                and _honest(r) <= PARTNER_MAX_LINES
                and r["top_module"] != parent["top_module"]
                and n_facts + len(r["invariants"]) + 1 <= gates.MAX_FACTS
                and wrappable(r) and fits(parent, r, by_id)] \
        if eligible_self and allowed("compose") else []
    copies = copies_that_fit(n_facts) \
        if COPIES and eligible_self and allowed("replicate") else []
    can_multiply = bool(partners or copies) and \
        rng.random() < MULTIPLIER_RATE
    if can_multiply and partners and (not copies or rng.random() < 0.5):
        shortlist = rng.sample(partners, min(PARTNER_CHOICES, len(partners)))
        return {"ext_type": "compose", "parent_id": parent["id"],
                "parent2_id": None, "move": None,
                "candidates": [r["id"] for r in shortlist]}
    if can_multiply:
        return {"ext_type": "replicate", "parent_id": parent["id"],
                "parent2_id": None, "move": None,
                "instances": rng.choice(copies)}
    if rng.random() < DISTRACTOR_RATE and allowed("distractor"):
        return {"ext_type": "distractor", "parent_id": parent["id"],
                "parent2_id": None, "move": None}
    if rng.random() < SECOND_PROPERTY_RATE and allowed("second"):
        return {"ext_type": "second", "parent_id": parent["id"],
                "parent2_id": None, "move": None}
    moves = [m for m, w in MOVE_WEIGHTS.items() if allowed(m)
             for _ in range(w)]
    # pipeline runs of several stages; a single stage was a small tweak
    # (18 Oct 2026)
    k = rng.choice([4, 4, 8])
    if not moves:
        rest = [t for t, on in (("distractor", DISTRACTOR_RATE),
                                ("second", SECOND_PROPERTY_RATE))
                if on and allowed(t)]
        if not rest:
            return None
        return {"ext_type": rng.choice(rest), "parent_id": parent["id"],
                "parent2_id": None, "move": None}
    move = rng.choice(moves)
    task = {"ext_type": "structural", "parent_id": parent["id"],
            "parent2_id": None, "move": move,
            "k": k if move == "STAGE" else 1}
    # a big step is handed the size of the storage it adds, so the designs
    # do not all copy the question's example of 4 (16 Nov 2026)
    if move in BIG_MOVES:
        task["depth"] = rng.choice(NEW_DEPTHS)
    return task


def largest_starts(corpus_rows, n, max_gen=MAX_GEN, prefer_engine_hard=True):
    """The n biggest starting designs that can still be extended, no two
    from the same hardware group, so a trial grows several kinds of
    hardware. 18 Oct 2026: good designs stayed close to their starting
    size, and the trials had started from designs of 62 to 84 lines.
    A design with no property the extender can read is skipped: 29 of the
    252 write `assert property (...)`, which extract_asserts does not
    read, and two of the five biggest are among them. With
    `prefer_engine_hard` the designs the engine could not prove alone are
    taken first, biggest first among them (engine_rank, 21 Oct 2026)."""
    by_id = {r["id"]: r for r in corpus_rows}
    rows = sorted((r for r in corpus_rows if r.get("generation", 0) == 0
                   and r.get("property") and extendable(r, None, max_gen)),
                  key=lambda r: (engine_rank(r) if prefer_engine_hard else 1,
                                 -len(r["verilog"].splitlines()), r["id"]))
    out, taken = [], set()
    for r in rows:
        groups = design_groups(r, by_id)
        if groups & taken:
            continue
        taken |= groups
        out.append(r["id"])
        if len(out) == n:
            break
    return out


# --- a retry says why the answer before it was sent back (22 Oct 2026) ------
# Review finding B1: a step sent back for a format failure (STORAGE_TOO_DEEP,
# FACT_FORMAT, PATCH_ERROR, ...) was retried with the very same question;
# the error, which says how to fix it, went only to the log. promote.py has
# always said a format failure means "retry with the lesson". The retry's
# question now ends with the error of the attempt before it.
RETRY_TEXT = """

Your previous answer to this question was sent back: {lesson}
Fix that in a new, complete answer."""
LESSON_MAX = 1500         # characters; a long error is cut, not the question
# what a format failure with no error text of its own says
_NO_ERROR_TEXT = {
    "TRUNCATED": ("it was cut off at the length limit before it was "
                  "complete; write a shorter answer"),
    "UNPARSEABLE": "it could not be read as the JSON reply asked for",
}


def retry_lesson(record):
    """Why a task's last answer was sent back, in one plain paragraph for
    the retry's question; None when there is nothing to say: the question
    was never answered (a failed partner choice: only the extension
    question's answer sets "usage"), or the model refused it."""
    if "usage" not in record:
        return None
    text = record.get("error") or _NO_ERROR_TEXT.get(record.get("verdict"))
    if not text:
        return None
    text = " ".join(str(text).split())
    if len(text) > LESSON_MAX:
        text = text[:LESSON_MAX].rstrip() + " ..."
    return text if text.endswith((".", "...", "!", "?")) else text + "."


def retry_section(lesson):
    """The section a retry's question ends with ("" without a lesson)."""
    return RETRY_TEXT.format(lesson=lesson) if lesson else ""


def run_loop(corpus_rows, executor, *, max_calls, max_gen=MAX_GEN,
             rng=None, on_task=None, on_fixer=None, workers=1,
             on_promote=None, order="shuffle", per_family=3,
             start_ids=None, prefer_engine_hard=True,
             most_from_one_start=None, steps_before=()):
    """The while loop, now a worker pool. `executor(task, corpus_rows) ->
    record` is injectable so tests run without API or sby. `workers`
    threads share one frontier under one lock; the executor runs
    unlocked (model calls are network-bound, grading is subprocesses,
    so threads parallelise both). A call is charged when issued, so
    in-flight work never exceeds the hard cap. `on_promote(row)` fires
    under the lock for every accepted row — the checkpoint hook: a
    killed run keeps everything promoted before the kill.
    `start_ids` names the only rows the run starts from (every row stays
    a possible partner for a composition); order "chase" extends each
    accepted child next, so a lineage goes deep within one run (17 Oct
    2026). With `prefer_engine_hard` (21 Oct 2026) the rows the engine
    could not prove alone go first (engine_rank): the starting rows, unless
    `start_ids` gives their order, and every row that rejoins the frontier;
    a chased child still goes next. With `most_from_one_start` (31 Dec 2026)
    a start whose family took that many steps lets the others go first;
    `steps_before`: the parent of each step an earlier part of the run took.
    When every family is at the limit the next in line is grown all the
    same. Returns promoted rows."""
    rng = rng or random.Random()
    corpus_rows = list(corpus_rows)
    if start_ids:
        by_id = {r["id"]: r for r in corpus_rows}
        missing = [i for i in start_ids if i not in by_id]
        if missing:
            raise ValueError(f"no such starting rows: {missing}")
        # in the order given
        start = [by_id[i] for i in start_ids
                 if extendable(by_id[i], None, max_gen)]
    else:
        start = [r for r in corpus_rows if extendable(r, None, max_gen)]
        if order == "depth":
            # deepest and rarest first, round-robin across families so one
            # lineage cannot absorb the run (see frontier.py)
            from frontier import order_frontier
            start = order_frontier(start, {r["id"]: r for r in corpus_rows},
                                   per_family=per_family)
        else:
            rng.shuffle(start)   # sample the corpus, not the oldest rows first
        if prefer_engine_hard:
            start = engine_hard_first(start)
    frontier = deque(start)
    branch_fails = Counter()
    dead_branches = set()
    new_rows = []
    state = {"calls": 0, "task_seq": 0}
    lock = threading.Lock()

    def first_of(row_id):
        """The start a design grew from."""
        parents = {r["id"]: r.get("parent") for r in corpus_rows}
        while parents.get(row_id):
            row_id = parents[row_id]
        return row_id

    steps_of = Counter(first_of(i) for i in steps_before)

    def next_parent():
        """The next design in line whose start is under the limit, or the
        next in line. Lock held by caller."""
        if most_from_one_start:
            for row in frontier:
                if row["id"] not in dead_branches and \
                        steps_of[first_of(row["id"])] < most_from_one_start:
                    frontier.remove(row)
                    return row
        return frontier.popleft()

    def rejoin(row):
        """A row goes back in the frontier (join_frontier). Lock held by
        caller."""
        join_frontier(frontier, row, prefer_engine_hard)

    def next_task():
        """Reserve budget and a parent, or None. Lock held by caller."""
        while frontier:
            if state["calls"] >= max_calls:
                return None
            parent = next_parent()
            if parent["id"] in dead_branches:
                continue
            task = sample_task(rng, parent, corpus_rows)
            if task is None:          # its family has used every kind
                continue
            steps_of[first_of(parent["id"])] += 1
            state["task_seq"] += 1
            task["task_id"] = state["task_seq"]
            task["attempt"] = 1
            return parent, task
        return None

    def settle(parent, task, record):
        """Route one graded record. Lock held by caller. Returns True
        when the same task should be retried (reformat), with the
        record's retry_lesson as task["lesson"] for the next question."""
        record["task_id"] = task["task_id"]
        record["attempt"] = task["attempt"]
        # here as well as in the executor, so a child no harder than its
        # parent always counts as a failed attempt; otherwise the parent
        # is put back as healthy and drawn until the budget runs out
        p2 = next((r for r in corpus_rows
                   if r["id"] == task.get("parent2_id")), None)
        ratchet(record, [parent, p2])
        action = route(record.get("verdict", "ERROR"))
        if action == "accept":
            _, promoted = promote(corpus_rows, [record])
            corpus_rows.extend(promoted)
            new_rows.extend(promoted)
            branch_fails[parent["id"]] = 0
            w = without_wall(record)
            if (record.get("moves") or {"ok": True})["ok"] is not True:
                _leave_out(c["id"] for c in promoted)
            for child in promoted:
                if on_promote:
                    on_promote(child)
                if extendable(child, w, max_gen):
                    if order == "chase":
                        frontier.appendleft(child)   # the newest goes next
                    else:
                        rejoin(child)
            rejoin(parent)               # a healthy parent stays live
            return False
        if action == "pass":             # nothing fit (NO_PARTNER): not a
            rejoin(parent)               # failure of the design
            return False
        if action == "fixer" and on_fixer:
            on_fixer(record)      # the branch still counts the failure
        if action == "reformat" and task["attempt"] < MAX_ATTEMPTS \
                and state["calls"] < max_calls:
            task["attempt"] += 1
            # the next question says why this answer was sent back
            # (22 Oct 2026); only the latest attempt's reason is kept
            lesson = retry_lesson(record)
            if lesson:
                task["lesson"] = lesson
            else:
                task.pop("lesson", None)
            return True
        branch_fails[parent["id"]] += 1
        if branch_fails[parent["id"]] >= BRANCH_FAILS:
            dead_branches.add(parent["id"])
        else:
            rejoin(parent)
        return False

    def worker():
        while True:
            with lock:
                nxt = next_task()
                if nxt is None:
                    return
                parent, task = nxt
                state["calls"] += 1
                if on_task:
                    on_task(task)
            while True:
                try:
                    record = executor(task, corpus_rows)
                except llm_client.SpendStop as stop:
                    # the run's money is spent: no new step for anyone
                    with lock:
                        state["calls"] = max_calls
                    print(f"  task {task['task_id']}: not asked: {stop}")
                    return
                with lock:
                    retry = settle(parent, task, record)
                    if retry:
                        state["calls"] += 1
                        if on_task:
                            on_task(task)
                    else:
                        break

    if workers <= 1:
        worker()
    else:
        threads = [threading.Thread(target=worker) for _ in range(workers)]
        for t in threads:
            t.start()
        for t in threads:
            t.join()
    return new_rows


def recheck_note(record):
    """What a task's line adds when its step was checked a second time
    (distractor.necessity_check): the limit, and what the first check said."""
    if not record.get("rechecked"):
        return ""
    return (f" (checked again with a {record['recheck_timeout_s']} s limit;"
            f" the first check said {record['first_result']['verdict']})")


def finalize_distractor(record):
    """A distractor whose logic yosys swept is the parent with dead text:
    NECESSARY is true and worthless. Route it as a format failure so the
    loop retries with a fresh call instead of promoting a duplicate."""
    if record.get("verdict") == "NECESSARY" and not record.get("live"):
        record["verdict"] = "DEAD_LOGIC"
        record["error"] = "added logic did not survive yosys opt (state_bits unchanged)"
    return record


def _ready_for_wrapper(record, rows):
    """The rows a wrapper will instantiate, after the port step; the
    record keeps which internal registers got a mirror port."""
    ready = [expose_for_wrapper(r) for r in rows]
    for r, out in zip(rows, ready):
        if out is None:
            raise ValueError(f"{r['id']} cannot be wrapped: a fact needs a "
                             "memory or a function no port can mirror")
        if out.get("exposed"):
            record.setdefault("mirrored_ports", {})[r["id"]] = out["exposed"]
    return ready


def _choose_partner(task, record, parent, by_id):
    """Ask the model which candidate (if any) a real chip would wire to
    the parent (19 Oct 2026). Sets task["parent2_id"] and task["plan"], or
    the record's verdict: NO_PARTNER when none fits, a format verdict when
    the call fails."""
    cands = [by_id[i] for i in task.get("candidates", []) if i in by_id]
    label = (f"task {task['task_id']}.{task['attempt']} compose "
             f"{task['parent_id']}: choosing a partner")
    with Spinner(label):
        out, usage, stop = call_model(
            partner_prompt(parent, cands, by_id, history(parent, by_id)),
            PARTNER_SCHEMA)
    record["partner_usage"] = usage
    if out is None:
        record["verdict"] = ("REFUSED" if stop == "refusal"
                             else "TRUNCATED" if stop == "length"
                             else "UNPARSEABLE")
        return
    record["partner_choice"] = out
    if out.get("choice") not in {c["id"] for c in cands}:
        record["verdict"] = "NO_PARTNER"
        record["reason"] = out.get("system") or "no candidate fits"
        return
    task["parent2_id"] = out["choice"]
    task["plan"] = {"system": out.get("system", ""),
                    "connection": out.get("connection", "")}


# --- every extension answer is a training example (21 Oct 2026) -------------
# Rishab approved ("make all 1-8 changes"): the extender's answers are saved
# the way initiator/run.py saves the generator's, one `extend` example per
# answer in Formal Disco's shape (distill_log.py): the question exactly as
# sent, the answer exactly as the model wrote it, and the step's final
# verdict (after the second check, the shape rule, the design checks and the
# review), from which distill_log says success, fail or error. The partner
# choice and the reviewer's calls are not extension answers and are not
# saved. main() points this next to the extension log; None (a test calling
# the executor) saves nothing.
# 22 Oct 2026, two changes after review:
# - finding F2: an answer may hold compact `forall k in 0..7:` facts, which
#   the benchmark's checker (EBMC 6.0) cannot read, so the metadata also
#   carries "invariants_expanded", the facts as the checker got them, every
#   compact fact expanded (training/build_sft.py puts them in the answer);
# - finding B1: a retry's question ends with why the answer before it was
#   sent back (retry_lesson). That section is kept OUT of the example's
#   question: the training builder trains on the saved messages as they
#   are, the benchmark never asks a question with such a section, and the
#   section points at an earlier answer the example does not contain, while
#   the retry's answer is a whole answer to the question without it. What
#   was sent is still known exactly: the example's metadata carries the
#   lesson ("retry_lesson") and its attempt number, and the run's
#   calls.jsonl keeps the request as sent.
DISTILL_LOG = None

# how a call the model answered ends (llm_client); any other ending is a
# failed request, with no answer to save
ANSWERED = ("ok", "length", "refusal")


def distill_path(out_log):
    """A run's examples: next to its extension log, named the way
    initiator/run.py names its own (distill_<log name>)."""
    out_log = Path(out_log)
    return out_log.with_name("distill_" + out_log.name)


def sent_messages(request):
    """The chat messages of a request as the client sent it: the system
    text first when there is one, then the messages of an Anthropic
    request or the user text of an OpenRouter one."""
    system = request.get("system")
    chat = request.get("messages") or [{"role": "user",
                                        "content": request.get("user")}]
    return ([{"role": "system", "content": system}] if system else []) \
        + list(chat)


def _kept_from_note(note):
    return {"messages": sent_messages(note.get("request") or {}),
            "response": note.get("raw"),
            "call": {k: note.get(k) for k in ("usage", "stop", "seconds",
                                              "batch_id", "custom_id")}}


def call_and_keep(kept, call, prompt, *args, system=None):
    """`call(prompt, *args)`: one extension question. Once the model has
    answered, `kept` gets what its training example needs: the messages as
    sent and the answer text exactly as written, from the client's own note
    of the call (llm_client.last_call, kept per thread, so workers do not
    mix them up). A fake model in a test leaves no note; then `system`,
    `prompt` and the answer written back as JSON stand in. An answer that
    could not be read (the call raised after the model answered) is kept
    too; a failed request has no answer and keeps nothing."""
    before = llm_client.last_call()
    try:
        out = call(prompt, *args)
    except Exception:
        note = llm_client.last_call()
        if note is not None and note is not before \
                and note.get("stop") in ANSWERED:
            kept.update(_kept_from_note(note))
        raise
    note = llm_client.last_call()
    if note is not None and note is not before:
        kept.update(_kept_from_note(note))
    else:
        answer, usage, stop = out
        kept.update(messages=sent_messages({"system": system,
                                            "user": prompt}),
                    response=None if answer is None else json.dumps(answer),
                    call={"usage": usage, "stop": stop})
    return out


def grown_from(ids, by_id):
    """`ids` and every corpus id they were grown from, nearest first,
    through both parents of a combination."""
    out, todo = [], deque(i for i in ids if i)
    while todo:
        i = todo.popleft()
        if i in out:
            continue
        out.append(i)
        row = by_id.get(i) or {}
        todo.extend(p for p in (row.get("parent"), row.get("parent2")) if p)
    return out


def expanded_facts(record):
    """The facts the checker got for this step, every compact fact
    expanded: record["invariants"], once the grader has expanded them (a
    debug block's are its parent's, already expanded). None when there are
    none, or when they could not be expanded (the record then holds them
    as written)."""
    facts = record.get("invariants")
    if not (isinstance(facts, list)
            and all(isinstance(f, str) for f in facts)):
        return None
    expanded, err = expand_facts(facts)
    return facts if err is None and expanded == facts else None


def without_section(messages, section):
    """`messages` with `section` taken off the end of the last user
    message that ends with it; unchanged when none does."""
    out = [dict(m) for m in messages]
    for m in reversed(out):
        content = m.get("content")
        if m.get("role") == "user" and isinstance(content, str) \
                and section and content.endswith(section):
            m["content"] = content[:-len(section)]
            break
    return out


def save_example(path, record, kept, by_id):
    """One answered extension question as an `extend` training example.
    The metadata says what a held-back test row would show up as:
    child_verilog (the whole grown design, None when there is none),
    parent_ids and extension_id. parent_ids are the step's own parents
    first, then every row they were grown from: a design grown from a
    held-back row's child still carries most of its text and facts.
    invariants_expanded holds the facts as the checker got them, compact
    facts expanded (expanded_facts). A retry's question is saved without
    its retry section, whose lesson the metadata keeps as retry_lesson
    (see the note above DISTILL_LOG; 22 Oct 2026)."""
    meta = {k: record[k] for k in ("model", "effort", "batch", "batch_task",
                                   "batch_attempt", "proof_dir", "rechecked",
                                   "error", "retry_lesson") if k in record}
    messages = kept["messages"]
    if record.get("retry_lesson"):
        messages = without_section(messages,
                                   retry_section(record["retry_lesson"]))
    distill_log.record(
        path, "extend",
        {k: record.get(k) for k in ("parent_id", "parent2_id", "ext_type",
                                    "move", "k")},
        kept["response"], record.get("verdict"), messages,
        reason=record.get("reason"),
        child_verilog=record.get("child_verilog"),
        parent_ids=grown_from([record.get("parent_id"),
                               record.get("parent2_id")], by_id),
        extension_id=record.get("extension_id"),
        invariants_expanded=expanded_facts(record),
        call=kept["call"], **meta)


def _real_executor(task, corpus_rows):
    by_id = {r["id"]: r for r in corpus_rows}
    parent = by_id[task["parent_id"]]
    record = {"extension_id": (time.strftime("%Y-%m-%d_%Hh%Mm%Ss")
                               + f"_t{task['task_id']:03d}"),
              "ext_type": task["ext_type"], "move": task.get("move"),
              "k": task.get("k", 1), "parent_id": task["parent_id"],
              "parent2_id": task.get("parent2_id"),
              "batch_task": task["task_id"], "batch_attempt": task["attempt"],
              # who wrote this row: a corpus grown by two different models
              # is training data that cannot be reasoned about otherwise
              "model": llm_client.model_label(MODEL), "effort": EFFORT}
    if asking.sha():                      # a synthlab run changed the question
        record["asking"] = asking.sha()
    if llm_client._gate is not None:
        record["batch"] = True            # sent at half price
    # a retry's question ends with why the answer before it was sent back
    # (retry_lesson, 22 Oct 2026); the record says which lesson it got
    section = retry_section(task.get("lesson"))
    if section:
        record["retry_lesson"] = task["lesson"]
    kept = {}               # the answered question, for its training example
    try:
        if task["ext_type"] == "distractor":
            record["invariants"] = parent["invariants"]     # verbatim
            if parent.get("invariants_compact"):            # as written
                record["invariants_compact"] = parent["invariants_compact"]
            label = (f"task {task['task_id']}.{task['attempt']} distractor "
                     f"on {task['parent_id']}")
            with Spinner(f"{label}: model writing"):
                out, usage, stop = call_and_keep(
                    kept, distractor_call, distractor_prompt(parent) + section)
            record["usage"] = usage
            if out is None:
                record["verdict"] = ("REFUSED" if stop == "refusal"
                                     else "TRUNCATED" if stop == "length"
                                     else "UNPARSEABLE")
            else:
                record["reasoning"] = out["note"]   # kept under the old key
                with _grading():
                    finalize_distractor(grade_extension(parent, out["patch"],
                                                        record))
        elif task["ext_type"] == "compose":
            if not task.get("parent2_id"):
                _choose_partner(task, record, parent, by_id)
            if "verdict" not in record:
                record["parent2_id"] = task["parent2_id"]
                parent, p2 = _ready_for_wrapper(
                    record, [parent, by_id[task["parent2_id"]]])
                prompt = compose_prompt(parent, p2, task.get("plan")) \
                    + section
                label = (f"task {task['task_id']}.{task['attempt']} compose "
                         f"{task['parent_id']}+{task['parent2_id']}")
                with Spinner(f"{label}: model writing"):
                    out, usage, stop = call_and_keep(
                        kept, call_model, prompt, COMPOSE_SCHEMA,
                        system=SYSTEM_PROMPT)
                record["usage"] = usage
                if out is None:
                    record["verdict"] = ("REFUSED" if stop == "refusal"
                                         else "TRUNCATED" if stop == "length"
                                         else "UNPARSEABLE")
                else:
                    keep_reasoning(out, record)
                    with _grading():
                        grade_compose(parent, p2, out, record)
        else:
            if task["ext_type"] == "replicate":
                parent, = _ready_for_wrapper(record, [parent])
            with _rejected_lock:
                rejected = list(REJECTED.get(parent["id"], []))
            prompt = build_prompt(parent, task["ext_type"], task.get("move"),
                                  n=task.get("instances", 6),
                                  k=task.get("k", 1),
                                  history=history(parent, by_id),
                                  siblings=children(parent, by_id),
                                  rejected=rejected,
                                  depth=task.get("depth")) + section
            # a big move's schema asks for its streams (26 Oct 2026, Rishab
            # approved, change 3)
            schema = (structural_schema(task.get("move"))
                      if task["ext_type"] == "structural" else
                      {"second": SECOND_SCHEMA,
                       "replicate": REPLICATE_SCHEMA}[task["ext_type"]])
            label = (f"task {task['task_id']}.{task['attempt']} "
                     f"{task['ext_type']} {task.get('move') or ''} "
                     f"on {task['parent_id']}")
            with Spinner(f"{label}: model writing"):
                out, usage, stop = call_and_keep(kept, call_model, prompt,
                                                 schema, system=SYSTEM_PROMPT)
            record["usage"] = usage
            if out is None:
                record["verdict"] = ("REFUSED" if stop == "refusal"
                                     else "TRUNCATED" if stop == "length"
                                     else "UNPARSEABLE")
            else:
                keep_reasoning(out, record)
                with _grading():
                    if task["ext_type"] == "replicate":
                        grade_replicate(parent, out, record,
                                        task.get("instances", 6))
                    else:
                        grade_step4(parent, task["ext_type"], out, record)
    except Exception as exc:
        record["verdict"] = "ERROR"
        record["error"] = f"{type(exc).__name__}: {exc}"
    # before the log line, so the log and the terminal show the real verdict
    by_id = {r["id"]: r for r in corpus_rows}
    # a big step with no new kind of fact may pass only if the reviewer
    # reads it, so the pass is offered only when the reviewer is on
    ratchet(record, [by_id.get(task["parent_id"]),
                     by_id.get(task.get("parent2_id"))],
            review_waiver=SENSE_CHECK)
    if SENSE_CHECK:
        sense_check.review(record, history=history(
            by_id.get(task["parent_id"]), by_id))
    look_at_child(record, by_id[task["parent_id"]])
    if record.get("verdict") in REMEMBERED:
        with _rejected_lock:
            REJECTED[task["parent_id"]].append(rejection_note(record))
    dump(record)
    if DISTILL_LOG is not None and kept:
        save_example(DISTILL_LOG, record, kept, by_id)
    with _progress_lock:
        PROGRESS["done"] += 1
        if PROGRESS["spinner"]:
            PROGRESS["spinner"].label = (f"batch: {PROGRESS['done']}/"
                                         f"{PROGRESS['total']} calls done")
    clear = "\r\033[K" if sys.stdout.isatty() else ""
    print(f"{clear}  task {task['task_id']}.{task['attempt']} "
          f"{task['ext_type']:10s} on {task['parent_id']}"
          + (f"+{task['parent2_id']}" if task.get("parent2_id") else "")
          + f" -> {record.get('verdict')}" + recheck_note(record))
    return record


# A realism report after every run with --log-dir (21 Oct 2026, Rishab
# approved: "make all 1-8 changes", item 8d): the kept designs beside real
# open-source hardware, and the run's cost. Imported here, not at the top,
# so that not even a broken report module can stop a run.
def report_after_run(log_dir, corpus):
    """Write and print the run's realism report; a failure is printed and
    never fails the run, whose work is already saved."""
    try:
        import realism_report
        realism_report.write_report(log_dir, corpus)
    except Exception as exc:
        print(f"realism report not written: {type(exc).__name__}: {exc}")


def _plural(n, word):
    return f"{n} {word}" + ("" if n == 1 else "s")


def _labels_put_back(run):
    """What --labels and --moves-check left out is put back when the run
    ends, so a later run in the same process starts from every design
    again."""
    @functools.wraps(run)
    def wrapped(argv=None):
        global NOT_GROWN, MOVES
        before = NOT_GROWN, MOVES
        try:
            return run(argv)
        finally:
            NOT_GROWN, MOVES = before
    return wrapped


@_labels_put_back
def main(argv=None):
    p = argparse.ArgumentParser()
    p.add_argument("--max-calls", type=int, required=True,
                   help="HARD cap on LLM calls this run")
    p.add_argument("--max-gen", type=int, default=MAX_GEN)
    p.add_argument("--seed", type=int, default=0)
    p.add_argument("--workers", type=int, default=1,
                   help="parallel workers (threads); model calls are "
                        "network-bound and grading is subprocesses, so "
                        "N workers is close to N-fold")
    p.add_argument("--order", default="shuffle",
                   choices=["shuffle", "depth", "chase"],
                   help="shuffle samples the whole corpus; depth draws the "
                        "deepest and rarest rows first, round-robin across "
                        "families, which is what grows generation 2 and 3; "
                        "chase extends every accepted child next, so a "
                        "lineage grows many rounds in one run")
    p.add_argument("--start", default=None,
                   help="comma-separated row ids to start from (the only "
                        "lineages the run grows; every row can still be a "
                        "partner for a composition)")
    p.add_argument("--start-largest", type=int, default=None, metavar="N",
                   help="start from the N biggest starting designs, one "
                        "per hardware group (largest_starts); instead of "
                        "--start")
    p.add_argument("--per-family", type=int, default=3,
                   help="frontier entries one lineage may contribute, with "
                        "--order depth. Raise it to drive a single lineage "
                        "deep, which is the only way to see whether size "
                        "keeps growing past the generations we have")
    p.add_argument("--most-from-one-start", type=int, default=None,
                   metavar="N", help="a start whose family took N steps, those "
                   "already in the log counted, lets the others go first")
    p.add_argument("--corpus", type=Path, default=CORPUS,
                   help="corpus to read and append to. Point it at a copy "
                        "to run a probe without writing into the corpus the "
                        "training file is built from")
    p.add_argument("--log-dir", type=Path, default=None,
                   help="write the extension, queue and fixer logs here "
                        "instead of extender/logs, and the proofs in its "
                        "proofs/ folder; required with any "
                        "--corpus other than extender/corpus.jsonl")
    p.add_argument("--recheck-timeout-s", type=int,
                   default=distractor.RECHECK_TIMEOUT_S, metavar="S",
                   help="check a step once more with this time limit when "
                        "its verdict came from the first check's "
                        f"{GRADE_KWARGS['timeout_s']} s limit; 0 turns the "
                        "second check off")
    p.add_argument("--batch", action="store_true",
                   help="send the workers' calls as half-price Message "
                        "Batches (llm_client.batch_gate); --workers sets how "
                        "many requests can wait in one batch")
    p.add_argument("--grade-slots", type=int, default=None,
                   help="answers checked at the same time; without it, as "
                        "many as --workers, or with --batch the cores less 2")
    p.add_argument("--flush-after", type=float, default=30.0,
                   help="with --batch: send the waiting requests once no new "
                        "one has arrived for this many seconds")
    p.add_argument("--dry", action="store_true",
                   help="print the planned first tasks, call nothing")
    p.add_argument("--sense-check", action="store_true",
                   help="have a second model review every proved step "
                        "(sense_check.py) and keep only what it keeps; "
                        "paid, one call per proved step")
    p.add_argument("--no-prefer-engine-hard", action="store_true",
                   help="do not grow first the rows the automatic engine "
                        "(abc pdr) could not prove without facts "
                        "(metrics.engine_alone); the run's own order only")
    p.add_argument("--freeze-check", action="store_true",
                   help="send back a step that a receiver saying ready only "
                        "after it sees valid freezes for good "
                        "(freeze_check.py, 8 Nov 2026); off, as before")
    p.add_argument("--labels", type=Path, default=None, metavar="FILE",
                   help="the labels of this corpus (label_designs.py's "
                        "--out): a design labeled wrong is never grown from "
                        "or combined, nor is a starting design the file "
                        "does not mention; without it every design is "
                        "grown, as before")
    p.add_argument("--moves-check", action="store_true",
                   help="grow only from designs whose registers and outputs "
                        "really change in a run from reset (moves_check.py, "
                        "30 Dec 2026); off, as before")
    args = p.parse_args(argv)
    prefer = not args.no_prefer_engine_hard
    if args.start and args.start_largest:
        p.error("--start and --start-largest cannot be used together")
    first_s = GRADE_KWARGS["timeout_s"]
    if args.recheck_timeout_s < 0 or 0 < args.recheck_timeout_s <= first_s:
        p.error("--recheck-timeout-s must be 0 (no second check) or longer "
                f"than the first check's {first_s} s")
    # 8 Oct 2026: --corpus used to change only the corpus. The logs stayed
    # v2's, so a later promote or fix run could copy another corpus's
    # designs into v2's corpus under clashing names.
    global QUEUE_LOG, FIXER_QUEUE, GRADE_SLOTS, SENSE_CHECK, DISTILL_LOG
    global NOT_GROWN, MOVES
    if args.labels is not None and not args.labels.exists():
        sys.exit(f"no labels file at {args.labels}; nothing was run")
    SENSE_CHECK = args.sense_check
    if not args.dry and args.log_dir is None and \
            args.corpus.resolve() != CORPUS.resolve():
        sys.exit("a corpus other than extender/corpus.jsonl needs its own "
                 "--log-dir; nothing was run")
    if args.log_dir is not None:
        args.log_dir.mkdir(parents=True, exist_ok=True)
        distractor.OUT_LOG = args.log_dir / "extensions.jsonl"
        QUEUE_LOG = args.log_dir / "batch_queue.jsonl"
        FIXER_QUEUE = args.log_dir / "fixer_queue.jsonl"

    corpus_rows = [json.loads(l)
                   for l in args.corpus.read_text().splitlines() if l.strip()]
    # 29 of the 252 starting designs write `assert property (...)`, which
    # was not read when the corpus was built, so they carry no property;
    # read it now (19 Oct 2026)
    for row in corpus_rows:
        if not row.get("property") and row.get("verilog"):
            row["property"] = extract_asserts(row["verilog"])
    if args.labels is not None:
        import label_designs
        labels = label_designs.labels_by_key(args.labels)
        NOT_GROWN = left_out_by_labels(corpus_rows, labels)
        wrong = sum(1 for r in corpus_rows if labels.get(r["id"]) == "wrong")
        print(f"labels: {len(NOT_GROWN)} of {len(corpus_rows)} designs are "
              f"left out ({wrong} labeled wrong, "
              + _plural(len(NOT_GROWN) - wrong, "starting design")
              + " with no label)")
    if args.moves_check and not args.dry:
        MOVES = moves_check.MovesCheck(QUEUE_LOG.with_name("moves.jsonl"))
        still = left_out_standing_still(
            corpus_rows, MOVES,
            args.grade_slots or max(1, (os.cpu_count() or 4) - 2))
        _leave_out(still)
        print(f"moves check: {len(still)} of {len(corpus_rows)} designs are "
              "left out, for they stand still or gave no answer"
              + "".join(f"\n  {i}: {why}" for i, why in still.items()))
    rng = random.Random(args.seed)
    if args.start_largest:
        args.start = ",".join(largest_starts(corpus_rows, args.start_largest,
                                             args.max_gen, prefer))
        print("starting from the biggest designs, one per hardware group"
              + (", those the engine could not prove alone first"
                 if prefer else "") + ": "
              + ", ".join(
                  f"{i} ({len(r['verilog'].splitlines())} lines, engine "
                  f"alone: {engine_word(r)})"
                  for i in args.start.split(",") for r in corpus_rows
                  if r["id"] == i))

    if args.dry:
        frontier = [r for r in corpus_rows
                    if extendable(r, None, args.max_gen)]
        if args.start:
            wanted = args.start.split(",")
            frontier = [r for i in wanted for r in frontier if r["id"] == i]
        else:
            rng.shuffle(frontier)
            if prefer:
                frontier = engine_hard_first(frontier)
        print(f"frontier: {len(frontier)} extendable rows; "
              f"first {min(args.max_calls, 15)} planned tasks:")
        for parent in frontier[:min(args.max_calls, 15)]:
            t = sample_task(rng, parent, corpus_rows)
            print(f"  {t['ext_type']:10s} {t.get('move') or '':6s} "
                  f"on {parent['id']} ({parent['top_module']})"
                  + (f" + {t['parent2_id']}" if t.get("parent2_id") else ""))
        return

    def log_task(task):
        QUEUE_LOG.parent.mkdir(exist_ok=True)
        with QUEUE_LOG.open("a") as f:
            f.write(json.dumps(task) + "\n")

    queued = set()
    if FIXER_QUEUE.exists():
        queued = {json.loads(l).get("extension_id")
                  for l in FIXER_QUEUE.read_text().splitlines()}

    def to_fixer_queue(record):
        if record.get("extension_id") in queued:
            return
        queued.add(record.get("extension_id"))
        FIXER_QUEUE.parent.mkdir(exist_ok=True)
        with FIXER_QUEUE.open("a") as f:
            f.write(json.dumps(record, default=str) + "\n")

    if args.workers > 1:
        Spinner.quiet = True
        PROGRESS["total"] = args.max_calls
        PROGRESS["spinner"] = Spinner(f"batch: 0/{args.max_calls} calls done",
                                      always=True)

    def checkpoint(row):
        # append immediately, under run_loop's lock: a killed run keeps
        # every row promoted before the kill
        with args.corpus.open("a") as f:
            f.write(json.dumps(row) + "\n")

    gate = contextlib.nullcontext()
    if args.batch or args.grade_slots:
        GRADE_SLOTS = threading.BoundedSemaphore(
            args.grade_slots or max(1, (os.cpu_count() or 4) - 2))
    if args.batch:
        gate = llm_client.batch_gate(
            flush_after_s=args.flush_after, poll_s=60,
            manifest_dir=(args.log_dir or QUEUE_LOG.parent) / "batches")
    # the checker's settings for this run, put back when it ends: the
    # second check's limit, and the proofs next to the logs (21 Oct 2026:
    # nothing set PROOF_ROOT, so every run's proofs went to the shared
    # runs/ folder and a record's proof_dir was never written)
    log = Path(distractor.OUT_LOG)
    steps_before = [json.loads(l).get("parent_id") for l in
                    log.read_text().splitlines() if l.strip()] \
        if args.most_from_one_start and log.exists() else []
    before = distractor.PROOF_ROOT, distractor.RECHECK_TIMEOUT_S
    distractor.RECHECK_TIMEOUT_S = args.recheck_timeout_s
    freeze_before = freeze_check.ON
    freeze_check.ON = args.freeze_check
    if args.log_dir is not None:
        distractor.PROOF_ROOT = (args.log_dir / "proofs").resolve()
    # every answer a training example, next to the extension log (21 Oct
    # 2026); put back after the run like the settings above
    examples = distill_path(distractor.OUT_LOG)
    examples_before, DISTILL_LOG = DISTILL_LOG, examples
    try:
        with llm_client.call_log((args.log_dir or QUEUE_LOG.parent)
                                 / "calls.jsonl"), \
                gate, PROGRESS["spinner"] or contextlib.nullcontext():
            new_rows = run_loop(corpus_rows, _real_executor,
                                max_calls=args.max_calls,
                                max_gen=args.max_gen, rng=rng,
                                on_task=log_task, on_fixer=to_fixer_queue,
                                workers=args.workers, on_promote=checkpoint,
                                order=args.order, per_family=args.per_family,
                                start_ids=(args.start.split(",")
                                           if args.start else None),
                                prefer_engine_hard=prefer,
                                most_from_one_start=args.most_from_one_start,
                                steps_before=steps_before)
    finally:
        GRADE_SLOTS = None
        distractor.PROOF_ROOT, distractor.RECHECK_TIMEOUT_S = before
        freeze_check.ON = freeze_before
        DISTILL_LOG = examples_before
    print(f"\nrun complete: {len(new_rows)} promoted "
          f"(corpus now {len(corpus_rows) + len(new_rows)} rows); "
          f"log: {distractor.OUT_LOG}; training examples: {examples}")
    if new_rows:
        # how much of what this run made is where the engine gets stuck
        print("could the engine prove the kept designs without facts? "
              + engine_alone_share(new_rows))
    if args.log_dir is not None:
        report_after_run(args.log_dir, args.corpus)


if __name__ == "__main__":
    main()
