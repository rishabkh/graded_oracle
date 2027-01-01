"""Makes, labels and scores one run's batch of designs (29 Dec 2026). The
run's claim says which version of the instructions to use and what it may
spend. Run it through make_batch.sh, again and again until it prints BATCH
DONE: it goes on where it stopped, also after a crash.

  1. plan      which kinds of hardware, a third of them about a memory
  2. ask       the changes of the version put together (asking.py)
  3. starts    the initiator writes a start for each kind
  4. labels    the labeler marks the wrong ones
  5. grow      the extender takes a step for every start, from kept designs
               that really do something (3 to 5 happen twice: 32 starts and
               their steps, then as many more as still fit in the run's 6
               hours. No more starts are asked for than there is money for
               with their steps, so a batch is half and half always)
  6. score     every rule of DEFINITION.md, with evidence for each HARD one;
               then what each proof mainly leans on, for the mix of kinds
  7. save      everything goes to synthlab/batches/<run>/, and is pushed

Every design comes from the initiator or the extender through GPT. This
file only starts them.
"""
import gzip
import hashlib
import json
import os
import random
import shutil
import subprocess
import sys
import threading
import time
from collections import Counter
from datetime import datetime, timezone
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
sys.path[:0] = [str(HERE), str(ROOT)]
import leans_on                                                  # noqa: E402
import llm_client                                                # noqa: E402
import memory                                                    # noqa: E402
import spend_guard                                               # noqa: E402
import sprint                                                    # noqa: E402
from extender import moves_check                                 # noqa: E402

# half and half (Rishab, 29 Dec): in the pilot 16% of the steps came out HARD
# and 5% of the starts. 42 starts and as many steps are what a run's share of
# the day pays for, with the steps that add unneeded logic left out (30 Dec)
STARTS = 42
# 32 of them first (30 when money is short), and a step for each: the 60 tries
# a change needs to be judged by. With 21 first the clock ended three batches in
# a row at 42 tries, as the last slow proofs of each part, with the other cores
# idle, had to be sat out twice to get to 60 (31 Dec 2026)
FIRST = 32
# whatever the money buys, a step for every start (Rishab, 30 Dec): what a
# try costs, until this batch's own prices are known: the dearest of the first
# four runs, where a start cost $0.09 to $0.13 and a step $0.14 to $0.18
START_COST, STEP_COST = 0.135, 0.18
HELD = 0.45                     # free money needed to ask one more question
LEAST_ROUND = 4                 # starts; fewer are not worth another round
MEMORY_SHARE = 1 / 3
KINDS = "initiator/catalog/kinds_reusable_911_even_2026-11-16.txt"
SCALES = "scales_real_hardware.txt"
FOR_LABELS = 0.7                # dollars kept back so all can be labeled
# --- the clock, in seconds; measured in the sprint's first four runs
RUN_S = sprint.RUN_TIME.total_seconds()
ASK_FOR_S = 280 * 60            # no new question later than this in a run
LONGEST_S = 20 * 60             # what the slowest try of a part takes
START_S, STEP_S = 85 * 60, 130 * 60     # a first part's, before it is measured
LABEL_S = 5 * 60                # reading and labeling a part's starts
SCORE_S, SCORE_EACH_S = 120, 30         # a batch, and each kept design
LEAN_S = 3 * 60                 # asking what the proofs lean on
AGAIN_S, AGAIN_EACH_S = 300, 18         # the second check of the HARD ones
SPARE_S = 10 * 60               # the notes, and what goes slower than thought
# A design with many facts is checked without each of them, two or three times
# over, on one core: 138 facts took an hour and a half. So these checks start
# while the rest is still being made.
SLOW_FACTS, FACT_S, SLOW_S = 30, 50, 90 * 60
LEFT_OVER_S = 4 * 60            # the second check of an earlier run's design
SAVE_EVERY_S = 600              # the spend log goes to GitHub this often
HELD_OUT = "synthlab/done/held_out_kinds_as_codes.txt"
BEFORE = "synthlab/done/designs_before_the_sprint.jsonl.gz"
BEFORE_LOGIC = "synthlab/done/designs_before_the_sprint_logic.jsonl.gz"
EXAMPLE_LINES = 250             # a longer example costs more than it shows


def _lines(path):
    path = Path(path)
    if not path.exists():
        return []
    text = gzip.decompress(path.read_bytes()).decode() \
        if path.suffix == ".gz" else path.read_text()
    return [json.loads(l) for l in text.splitlines() if l.strip()]


def _put(path, rows):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    data = "".join(json.dumps(r) + "\n" for r in rows)
    if path.suffix == ".gz":
        path.write_bytes(gzip.compress(data.encode(), mtime=0))
    else:
        path.write_text(data)


def number(*parts):
    """The same number for the same run and part, on any machine."""
    return int(hashlib.sha256("/".join(map(str, parts)).encode()
                              ).hexdigest()[:8], 16)


# --- 1. the plan -----------------------------------------------------------

def draw_kinds(root, run, n=None, share=MEMORY_SHARE):
    """`n` kinds, a third of them about a memory, those used least in the
    sprint so far first; never one that is held out for a test."""
    import checks
    n = n or STARTS
    codes = checks.held_out_codes(root / HELD_OUT)
    if not codes:
        sys.exit(f"{HELD_OUT} is missing or empty, so no kind can be drawn")
    pool = [l.strip() for l in (root / KINDS).read_text().splitlines()
            if l.strip()]
    out = [k for k in pool if checks.kind_allowed(k, codes).ok is not True]
    if out:
        sys.exit(f"{len(out)} kinds of {KINDS} are held out for a test; "
                 "nothing was made")
    used = Counter(k for p in root.glob("synthlab/batches/*/plan.json")
                   for part in json.loads(p.read_text())["starts"]
                   for k in part)
    rng = random.Random(number(run, "kinds"))
    rng.shuffle(pool)
    pool.sort(key=lambda k: used[k])
    about = [k for k in pool if memory.kind_is_memory(k)]
    rest = [k for k in pool if not memory.kind_is_memory(k)]
    m = round(n * share)
    got = about[:m] + rest[:n - m]
    rng.shuffle(got)
    return got


def make_plan(root, run, work):
    path = work / "plan.json"
    if not path.exists():
        kinds = draw_kinds(root, run)
        sprint._write(path, {"run": run, "starts": [
            part for part in (kinds[:FIRST], kinds[FIRST:]) if part]})
    return json.loads(path.read_text())


# --- 2. what is asked ------------------------------------------------------

# what to say about each reason, to (the initiator, the extender)
ADVICE = {
    "each_fact_needed": (
        "The proof did not need three of its helper facts. Build designs "
        "whose property leans on at least three separate relations between "
        "registers, each kept true by its own piece of logic, so that "
        "leaving out any single fact breaks the proof.",
        "The proof did not need three of its helper facts. What you add "
        "should bring relations of its own that the property leans on, so "
        "that at least three facts are each needed."),
    "too_hard_for_pdr": (
        "An automatic prover finished it alone within a minute. Relations "
        "between wide counters, sums over several entries, and stored data "
        "that must match other state are harder to find than small state "
        "machines.",) * 2,
    "labeled": (
        "A reviewer found that the design does not do what its description "
        "says. Check that every accepted item comes out once, in order, and "
        "that no request is dropped without a signal.",) * 2,
    "busy": (
        "Some registers or outputs never change in a run from reset. Leave "
        "out state nothing uses, and make every output depend on something "
        "that moves.",) * 2,
    "not_a_copy": (
        "It was nearly the same as an earlier design. Choose another "
        "structure, not the same one with other names or sizes.",) * 2,
    "new_logic": (
        "The logic behind its property was the same as in an earlier design. "
        "Choose another structure, not the same one with other names or "
        "sizes.",
        "The property's logic was the parent's own. Add a property, or tie "
        "the old one to the new logic."),
    "needs_a_new_fact": (
        "",
        "The parent's facts were enough to prove it. The new logic must need "
        "at least one fact of its own."),
    "needs_facts": (
        "The property could be proved with no helper facts by looking a few "
        "steps back. The bad state must be one the design can stay in for "
        "ever.",) * 2,
    "short_enough": ("It was over 1,500 lines.",) * 2,
}
TOLD_FIRST = "each_fact_needed"
IN_WORDS = {
    "each_fact_needed": "fewer than 3 of its facts were needed",
    "too_hard_for_pdr": "an automatic prover solved it alone",
    "labeled": "it was labeled wrong", "busy": "parts of it never change",
    "not_a_copy": "it was a copy", "new_logic": "its logic was a copy",
    "needs_a_new_fact": "its parent's facts were enough",
    "needs_facts": "it needs no facts", "short_enough": "it is too long"}


def reasons_text(scores, program):
    """Why designs failed to count so far, for one program's instructions."""
    why = Counter()
    for s in scores:
        why.update({k: n for k, n in s["not_hard_because"].items()
                    if k in ADVICE})
    kept, hard = (sum(s[k] for s in scores) for k in ("kept", "hard"))
    if not kept:
        return ""
    which = 0 if program == "initiator" else 1
    top = sorted((k for k in why if ADVICE[k][which]),
                 key=lambda k: (k != TOLD_FIRST, -why[k]))[:5]
    return "\n".join([
        "## Why earlier designs were not good enough", "",
        f"Of the last {kept} designs made this way that passed the checks "
        f"above, {hard} were hard enough to be useful. The most common "
        "reasons the others were not:", ""]
        + [f"{i}. {IN_WORDS[k].capitalize()} ({why[k]} designs). "
           f"{ADVICE[k][which]}" for i, k in enumerate(top, 1)])


def hard_designs(root):
    """What is known of every design claimed HARD so far."""
    out = []
    for p in sorted(root.glob("synthlab/evidence/*/given.json")):
        given = json.loads(p.read_text())
        if len(given["row"]["verilog"].splitlines()) <= EXAMPLE_LINES:
            out.append(given)
    return out


def examples(root, run, n):
    """(the initiator's worked examples, words for the extender), both from
    designs GPT made that a script found HARD. Nothing is written by hand."""
    rng = random.Random(number(run, "examples"))
    hard = hard_designs(root)
    starts = [g for g in hard if not g["row"].get("parent")]
    grown = [g for g in hard if g["row"].get("parent")]
    if not hard:
        sys.exit("no design has been found HARD yet, so there is none to "
                 "show; nothing was asked")
    rng.shuffle(starts)
    rng.shuffle(grown)
    pool = {}
    for g in starts[:n]:
        pool["hard_" + g["row"]["id"]] = json.loads(
            g["record"]["raw_json"])      # as GPT gave it
    if len(pool) < 2:           # too few to go round: beside the usual ones
        pool.update(json.loads((root / "initiator/exemplars.json"
                                ).read_text()))
    text = ""
    for g in (grown or starts)[:min(n, 2)]:
        row = g["row"]
        text += ("\n\nDesign:\n\n" + row["verilog"].rstrip()
                 + "\n\nIts facts, at least three of them needed:\n"
                 + "\n".join(f"- {f}" for f in row["invariants"]))
    return pool, ("## Designs that turned out well\n\nThese were grown or "
                  "written the way you are asked to, and proved hard for "
                  "automatic tools. Learn from how their facts tie separate "
                  "registers together. Do not copy their logic: a copy is "
                  "turned away." + text)


def what_is_asked(root, run, version, work):
    """Write asking.json (and examples.json) for this batch; its settings."""
    path = work / "settings.json"
    if path.exists():
        return json.loads(path.read_text())
    ask, batch = sprint.together(root, version)

    def add(program, text):
        if text:
            part = ask.setdefault(program, {})
            part["extra"] = "\n\n".join(x for x in (part.get("extra"), text)
                                        if x)
    if batch.get("common_reasons"):
        scores = [json.loads(p.read_text()) for p in
                  sorted(root.glob("synthlab/batches/*/scores.json"))]
        if not scores:
            sys.exit("no batch has been scored yet, so there are no reasons "
                     "to tell GPT; nothing was asked")
        for program in (("initiator",) if batch["common_reasons"] ==
                        "initiator" else ("initiator", "extender")):
            add(program, reasons_text(scores, program))
    if batch.get("hard_examples"):
        pool, text = examples(root, run, batch["hard_examples"])
        sprint._write(work / "examples.json", pool)
        add("extender", text)
        batch["exemplars"] = str(work / "examples.json")
    sprint._write(work / "asking.json", ask)
    sprint._write(path, batch)
    return batch


# --- 3 to 5. making the designs --------------------------------------------

class Beside:
    """Checks made one at a time beside the making, on a core the programs
    leave free. Left for later they would hold everything up, with the other
    cores idle."""

    def __init__(self, say):
        self.say, self.todo, self.now = say, [], None
        self.lock, self.thread = threading.Lock(), None

    def add(self, what, seconds, work):
        """`seconds`: how long it may take."""
        with self.lock:
            self.todo.append((what, seconds, work))
        self.start()

    def start(self):
        with self.lock:
            if self.thread is None and self.todo:
                self.thread = threading.Thread(target=self.go, daemon=True)
                self.thread.start()

    def go(self):
        while True:
            with self.lock:
                if not self.todo:
                    self.thread = self.now = None
                    return
                what, seconds, work = self.todo.pop(0)
                self.now = time.time(), seconds
            try:
                work()
            except (Exception, SystemExit) as exc:
                self.say(f"{what} stopped: {exc}")

    def busy(self):
        return self.thread is not None

    def left_s(self):
        """How long until it has done all it has to do."""
        with self.lock:
            left = sum(seconds for _, seconds, _ in self.todo)
            if self.now:
                left += max(60, sum(self.now) - time.time())
            return left

    def finish(self):
        """The making is over: only what is being checked is waited for."""
        with self.lock:
            self.todo.clear()
        self.finish_all()

    def finish_all(self):
        thread = self.thread
        if thread:
            thread.join()


class Run:
    def __init__(self, claim, root=ROOT, work=None):
        self.claim, self.root = claim, Path(root)
        self.run = claim["run"]
        self.work = Path(work or self.root / "runs/synthlab" / self.run)
        self.work.mkdir(parents=True, exist_ok=True)
        self.spend = self.root / sprint.spend_file(claim)
        self.starts, self.corpus = (self.work / f for f in
                                    ("initiator.jsonl", "corpus.jsonl"))
        self.labels = self.work / "labels.jsonl"
        self.grow = self.work / "grow"
        self.steps = self.grow / "extensions.jsonl"
        self.costs = self.work / "costs.jsonl"
        self.pushing, self.beside = Pushing(self), self.make_beside()
        self.looked = {}        # {a design with many facts: its checks' time}
        self.most_from_one_start = None     # a change can set it
        self.began = datetime.fromisoformat(claim["claimed"]).timestamp()
        self.until = self.began + ASK_FOR_S

    def make_beside(self):
        return Beside(self.say)

    def slots(self):
        """How many proofs a program may run at once: never more checks than
        the machine has cores, those beside it counted."""
        import score
        return max(1, score.cores() - self.beside.busy())

    def say(self, text):
        now = datetime.now(sprint.INDIA).strftime("%H:%M")
        print(f"[{now}] {text}", flush=True)

    def call(self, *cmd, labels=False, limit=None):
        """One of our programs; its own words go to log.txt. `limit`: the
        dollars the run may have spent when it ends, if less than all."""
        most = self.claim["may_spend"] - (0 if labels else FOR_LABELS)
        most = max(0, most if limit is None else min(most, limit))
        env = {**os.environ, "SYNTH_LAB": "1", "LLM_PROVIDER": "openai",
               "OPENAI_IN_BACKGROUND": "1",
               spend_guard.FILE: str(self.spend),
               spend_guard.LIMIT: f"{most:.2f}",
               "SYNTH_ASKING": str(self.work / "asking.json")}
        if not labels:
            env[spend_guard.UNTIL] = str(self.until)
        with open(self.work / "log.txt", "a") as log:
            log.write("\n$ " + " ".join(map(str, cmd)) + "\n")
            log.flush()
            code = subprocess.run([sys.executable, *map(str, cmd)],
                                  cwd=self.root, env=env, stdout=log,
                                  stderr=subprocess.STDOUT).returncode
        # a call it left behind, if it died, at what OpenAI says it cost
        llm_client.settle_lost_calls(self.spend)
        return code

    def over(self):
        """Is the money for designs, or the time, used up?"""
        rows = _lines(self.spend)
        return any(r["kind"] == "stop" for r in rows) or \
            time.time() > self.until or \
            spend_guard.spent(self.spend) + 0.5 > \
            self.claim["may_spend"] - FOR_LABELS

    # --- how many starts the money buys, each with a step of its own -------

    def priced(self, what, log, *cmd, **more):
        """Run a program, and note what its tries cost, in money and time."""
        spent, tried = spend_guard.spent(self.spend), len(_lines(log))
        began = time.time()
        self.call(*cmd, **more)
        with open(self.costs, "a") as f:
            f.write(json.dumps({
                "what": what, "tries": len(_lines(log)) - tried,
                "dollars": spend_guard.spent(self.spend) - spent,
                "seconds": round(time.time() - began, 1)}) + "\n")

    def cost(self, what):
        rows = [r for r in _lines(self.costs) if r["what"] == what]
        tries, dollars = (sum(r[k] for r in rows) for k in ("tries", "dollars"))
        if tries < 5 or dollars <= 0:           # too little to go by
            return {"start": START_COST, "step": STEP_COST}[what]
        return dollars / tries

    # --- and how many the run's 6 hours have room for ----------------------

    def seconds_for(self, what, n):
        """How long `n` starts or steps take. However few there are, the
        slowest one has to be sat out."""
        rows = [r for r in _lines(self.costs) if r["what"] == what
                and "seconds" in r]
        tries, took = (sum(r[k] for r in rows) for k in ("tries", "seconds"))
        if tries < 5:                           # too little to go by
            tries, took = FIRST, {"start": START_S, "step": STEP_S}[what]
        return LONGEST_S + max(0, took - LONGEST_S) * n / tries

    def fits(self, n):
        """Would the run still end inside its 6 hours with `n` more starts and
        a step for each: scored, its HARD designs checked a second time, and
        its notes written? Also if one of the new starts has as many facts as
        the slowest design so far: then all but that design's second check,
        which the next run can do beside its own work (gate.py)."""
        now = time.time()
        tries = len(_lines(self.starts)) + len(_lines(self.steps))
        kept = len(_lines(self.corpus)) * (1 + 2 * n / max(1, tries))
        after = SCORE_S + kept * SCORE_EACH_S + LEAN_S + SPARE_S
        again = max([AGAIN_S + kept * AGAIN_EACH_S, *self.looked.values()])
        beside = now + self.beside.left_s()
        started = now + self.seconds_for("start", n) + LABEL_S
        made = started + self.seconds_for("step", n)
        return max(max(made, beside) + after + again,
                   max(started, beside) + SLOW_S + after) \
            <= self.began + RUN_S

    def next_starts(self, plan):
        """(the kinds to ask for now, what the run may have spent when they
        are made). No kinds when the plan is done, or when there is no money
        or no time for them and their steps."""
        starts, steps = _lines(self.starts), _lines(self.steps)
        done = {r["construct"] for r in starts}
        left = [k for part in plan["starts"] for k in part if k not in done]
        if self.over():
            return [], 0
        spent = spend_guard.spent(self.spend)
        start, step = self.cost("start"), self.cost("step")
        room = self.claim["may_spend"] - FOR_LABELS - HELD - spent \
            - step * max(0, len(starts) - len(steps))
        half = len(plan["starts"][0])
        n = min(int(room / (start + step)), half, len(left))
        while starts and n > 0 and not self.fits(n):
            n -= 1
        short = sprint.FEWEST_TRIES // 2 - len(starts)
        least = min(LEAST_ROUND, half, len(left),
                    short if starts and short > 0 else LEAST_ROUND)
        if n < max(1, least):
            return [], 0
        # should they cost more than thought, their steps still get theirs
        return left[:n], spent + room * start / (start + step) + HELD

    def make_starts(self, kinds, limit, batch):
        n = len(_lines(self.starts))
        file = self.work / f"kinds_after_{n}.txt"
        file.write_text("\n".join(kinds) + "\n")
        more = []
        for k, flag in (("exemplars", "--exemplars"), ("readmes", "--readmes")):
            if batch.get(k):
                more += [flag, batch[k]]
        self.say(f"asking for {len(kinds)} starts")
        self.priced("start", self.starts,
                    "initiator/run.py", "pilot", "--n", len(kinds),
                    "--constructs", file, "--log", self.starts,
                    "--scales", "initiator/" + batch.get("scales", SCALES),
                    "--mode", batch.get("mode", "initiate"), "--even-seeds",
                    "--repairs", 2, "--freeze-check",
                    "--recheck-timeout-s", 900,
                    "--workers", 12, "--grade-slots", self.slots(),
                    "--seed", number(self.run, "starts", n, len(kinds)),
                    *more, limit=limit)

    def gather(self):
        """The kept starts as designs, beside those already grown."""
        if self.starts.exists():
            self.must("extender/build_corpus.py", "--source", self.starts,
                      "--out", self.corpus, "--id-prefix", "d0")

    def label(self):
        """A design whose question got no usable answer is asked again."""
        want = {r["id"] for r in _lines(self.corpus)}
        for _ in range(3):
            if not want - {r["key"] for r in _lines(self.labels)
                           if r.get("label")}:
                return
            self.call("extender/label_designs.py", "--corpus", self.corpus,
                      "--out", self.labels, "--workers", 8, labels=True)

    def may_grow(self):
        """The designs the extender may grow (extender/batch.py leaves the
        others out): labeled, not wrong, and not known to stand still."""
        labels = {r["key"]: r["label"] for r in _lines(self.labels)
                  if r.get("label")}
        moves = {r["design"]: r["ok"]
                 for r in _lines(self.grow / "moves.jsonl")}
        return [r["id"] for r in _lines(self.corpus)
                if labels.get(r["id"]) != "wrong"
                and (r.get("parent") or r["id"] in labels)
                and moves.get(moves_check.key(r), True)]

    # --- the slow checks, early --------------------------------------------

    def look_ahead(self):
        """Have the designs with many facts checked beside the making."""
        labels = {r["key"]: r.get("label") for r in _lines(self.labels)}
        rows = [r for r in _lines(self.corpus) if r["id"] not in self.looked
                and len(r.get("invariants") or ()) >= SLOW_FACTS
                and labels.get(r["id"]) != "wrong"]
        for r in sorted(rows, key=lambda r: -len(r["invariants"])):
            n = len(r["invariants"])
            self.looked[r["id"]] = n * FACT_S       # until it is measured
            self.say(f"{r['id']} has {n} facts: its checks start now, on one "
                     "core")
            self.beside.add(f"the checks of {r['id']}", n * FACT_S,
                            lambda r=r: self.look(r))

    def look(self, row):
        """What the scorer will ask of its facts, asked now. The scorer uses
        an answer again only for the same design, facts and checker."""
        import score
        saved, facts = score.Saved(self.work / "score"), []
        given, took = {"row": {**row, "id": self.name(row["id"])}}, 0
        for rule in ("proven", "each_fact_needed"):
            key = saved.key(rule, given, score.SCREEN_S)
            got = saved.get(rule, key)
            if got is None:
                t = time.monotonic()
                got = score.ask(rule, given, facts, score.SCREEN_S,
                                self.work / "score")
                saved.put(rule, key, given["row"]["id"], got,
                          time.monotonic() - t)
            if got.ok is not True:      # it is not HARD: no second check
                self.looked[row["id"]] = 0
                return
            facts = got.numbers.get("facts", facts)
            took += saved.lines[(key, rule)]["seconds"]
        self.looked[row["id"]] = took

    def left_by_earlier_runs(self):
        """The second check of HARD designs whose run had no time for it."""
        import gate             # it reads this file too
        state, seconds = sprint.State(self.root), 0
        for run in self.claim["recheck"]:
            for i in state.unchecked(run):
                given = self.root / "synthlab/evidence" / i / "given.json"
                facts = len(json.loads(given.read_text())["row"]["invariants"]
                            ) if given.exists() else 0
                seconds += max(LEFT_OVER_S, facts * FACT_S)

        def check():
            for line in gate.check_left_over(self.root, self.claim, at_once=1):
                self.say(line)
        self.beside.add("the second check of an earlier run's designs",
                        seconds, check)

    def grow_some(self, target):
        """Steps until `target` were tried in all, from designs no step was
        tried on yet; when those are few, from the others after them."""
        steps, may = _lines(self.steps), self.may_grow()
        n = target - len(steps)
        if n <= 0 or not may or self.over():
            return
        tried = {s.get("parent_id") for s in steps}
        first = [i for i in may if i not in tried]
        if 2 * len(first) < n:
            first += [i for i in may if i in tried]
        self.say(f"growing kept designs, {n} steps")
        self.priced("step", self.steps,
                    "extender/batch.py", "--max-calls", n, "--corpus",
                    self.corpus, "--log-dir", self.grow, "--labels",
                    self.labels, "--freeze-check", "--moves-check",
                    "--workers", 8, "--grade-slots", self.slots(),
                    "--seed", number(self.run, "grow", len(steps)),
                    "--start", ",".join(first), *(
                        ["--most-from-one-start", self.most_from_one_start]
                        if self.most_from_one_start else []))

    def even_up(self):
        """Label the starts and take a step for each. False when that many
        steps could not be made: then more starts would only tip the batch."""
        self.gather()
        self.label()
        starts, steps = len(_lines(self.starts)), -1
        while steps < len(_lines(self.steps)) < starts:
            steps = len(_lines(self.steps))
            self.look_ahead()
            self.grow_some(starts)
        self.look_ahead()
        return len(_lines(self.steps)) >= starts

    def must(self, *cmd):
        if self.call(*cmd):
            tail = (self.work / "log.txt").read_text()[-1500:]
            sys.exit(f"{cmd[0]} stopped:\n{tail}")

    # --- 6 and 7 -----------------------------------------------------------

    def folder(self):
        return self.root / "synthlab/batches" / self.run

    def name(self, i):
        """Design names start again in every run, so the run goes in front."""
        return i and f"{self.run}_{i}"

    def save_batch(self):
        """The batch's own files, with names no other run uses."""
        out = self.folder()
        out.mkdir(parents=True, exist_ok=True)
        rows = [{**r, "id": self.name(r["id"]),
                 "parent": self.name(r.get("parent")),
                 "parent2": self.name(r.get("parent2"))}
                for r in _lines(self.corpus)]
        _put(out / "designs.jsonl", rows)
        _put(out / "labels.jsonl", [
            {**r, "key": self.name(r["key"]),
             "parent_key": self.name(r.get("parent_key"))}
            for r in _lines(self.labels)])
        _put(out / "initiator_log.jsonl.gz", _lines(self.starts))
        _put(out / "extender_log.jsonl.gz", [
            {**r, "parent_id": self.name(r.get("parent_id")),
             "parent2_id": self.name(r.get("parent2_id"))}
            for r in _lines(self.steps)])
        for f in ("plan.json", "asking.json", "settings.json"):
            shutil.copy(self.work / f, out / f)
        return out

    def score(self):
        """Score it against every design kept before, here or by a run that
        finished meanwhile: that is looked at again until nothing is new."""
        out, plain = self.save_batch(), self.work / "score"
        plain.mkdir(exist_ok=True)
        for f in ("initiator_log", "extender_log"):
            _put(plain / f"{f}.jsonl", _lines(out / f"{f}.jsonl.gz"))
        for f, to in ((BEFORE, "before.jsonl"),
                      (BEFORE_LOGIC, "before_logic.jsonl")):
            _put(plain / to, _lines(self.root / f))
        seen = None
        while True:
            others = sorted(p for p in self.root.glob(
                "synthlab/batches/*/designs.jsonl")
                if p.parent != out and (p.parent / "scores.json").exists())
            if others == seen:
                return json.loads((plain / "scores.json").read_text())
            seen = others
            self.say(f"scoring against {len(others)} earlier batches and the "
                     "designs from before the sprint")
            self.must("synthlab/done/score.py", "--designs",
                      out / "designs.jsonl", "--initiator-log",
                      plain / "initiator_log.jsonl", "--extender-log",
                      plain / "extender_log.jsonl", "--labels",
                      out / "labels.jsonl", "--kept-before",
                      plain / "before.jsonl", *others, "--parents", "none",
                      "--held-out-lists", self.root / HELD_OUT,
                      "--known-logic", plain / "before_logic.jsonl",
                      *[p.with_name("logic.jsonl") for p in others
                        if p.with_name("logic.jsonl").exists()],
                      "--work", plain, "--evidence",
                      self.root / "synthlab/evidence",
                      "--out", plain / "scores.json")
            sprint._catch_up(self.root)

    def lean(self):
        """Ask what the proof of each kept design mainly leans on, for the mix
        of kinds (mix.py), with the money that is left: about a cent each.
        First this batch's, then those an earlier run had no money for. Not
        before the question has passed its check."""
        if not leans_on.is_checked(self.root):
            return
        mine, out = self.folder(), self.folder() / "leans_on.jsonl"
        rows = _lines(mine / "designs.jsonl") + [
            r for p in sorted(self.root.glob("synthlab/batches/*/designs.jsonl"))
            if p.parent != mine and (p.parent / "scores.json").exists()
            for r in _lines(p)]
        todo = self.work / "to_ask_what_they_lean_on.jsonl"
        for _ in range(3):
            have = leans_on.known(self.root)
            left = [r for r in rows if r["id"] not in have]
            if not left:
                return
            self.say(f"asking what the proofs of {len(left)} designs lean on")
            _put(todo, left)
            self.call("synthlab/done/leans_on.py", "--designs", todo,
                      "--evidence", self.root / "synthlab/evidence", "--out",
                      out, labels=True)

    def go(self):
        if (self.folder() / "scores.json").exists():
            self.say("this run's batch is made and scored")
            return
        if self.claim.get("recheck"):
            self.left_by_earlier_runs()
        plan = make_plan(self.root, self.run, self.work)
        batch = what_is_asked(self.root, self.run, self.claim["version"],
                              self.work)
        self.most_from_one_start = batch.get("most_from_one_start")
        even = not _lines(self.starts) or self.even_up()
        while even:
            n = len(_lines(self.starts))
            kinds, limit = self.next_starts(plan)
            if kinds:
                self.make_starts(kinds, limit, batch)
            if len(_lines(self.starts)) == n:
                break
            even = self.even_up()
        self.label()
        if self.beside.busy():
            self.say("waiting for the check that is still running")
        self.beside.finish()
        self.pushing.stop()
        if not _lines(self.corpus):
            sys.exit("no design was kept, so there is nothing to score; see "
                     f"{self.work}/log.txt")
        starts, steps = len(_lines(self.starts)), len(_lines(self.steps))
        self.say(f"asked {starts} starts and {steps} steps, kept "
                 f"{len(_lines(self.corpus))}, spent "
                 f"${spend_guard.spent(self.spend):.2f}")
        s = self.score()
        self.lean()
        s["designs_file"] = f"synthlab/batches/{self.run}/designs.jsonl"
        s["starts"], s["steps"], s[sprint.SIZED] = starts, steps, True
        s["dollars"] = round(spend_guard.spent(self.spend), 4)
        shapes = self.work / "score/shapes.jsonl"
        mine = {r["id"] for r in _lines(self.folder() / "designs.jsonl")}
        _put(self.folder() / "logic.jsonl",
             [r for r in _lines(shapes) if r["id"] in mine])
        sprint._write(self.folder() / "scores.json", s)
        sprint.save(self.root, self.paths(), f"{self.run}: batch of "
                    f"{s['tries']} tries, {s['hard']} hard")
        got = sprint.settle(self.root)
        changes = sprint.State(self.root).changes
        self.say("\n".join(f"{n}: {sprint.verdict(r, changes[n])}"
                           for n, r in got.items()) or "nothing to judge yet")

    def paths(self):
        return [f"synthlab/batches/{self.run}", "synthlab/evidence",
                sprint.spend_file(self.claim)]


class Pushing:
    """Sends the spend log to GitHub every ten minutes while designs are
    made, so that every machine sees what the day has spent."""

    def __init__(self, run):
        self.run, self.over = run, threading.Event()
        self.thread = threading.Thread(target=self.go, daemon=True)

    def go(self):
        run = self.run
        while not self.over.wait(SAVE_EVERY_S):
            try:
                if run.spend.exists():
                    sprint.save(run.root, [sprint.spend_file(run.claim)],
                                f"{run.run}: spent so far $"
                                f"{spend_guard.spent(run.spend):.2f}")
            except SystemExit as exc:       # tried again in ten minutes
                run.say(f"the spend log could not be pushed: {exc}")

    def stop(self):
        """Before anything else uses git."""
        self.over.set()
        if self.thread.is_alive():
            self.thread.join()


def main():
    claim = sprint.current()
    if not claim or not claim.get("run"):
        sys.exit("no job is claimed here: run `bash synthlab/done/sprint.sh "
                 "start` first")
    if claim["job"] == "new change" and not claim["change"]:
        sys.exit("write the new change first, then `sprint.sh take NAME`")
    run = Run(claim)
    run.pushing.thread.start()
    try:
        run.go()
    finally:
        run.pushing.stop()
    print("BATCH DONE", flush=True)


if __name__ == "__main__":
    main()
