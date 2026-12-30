"""Makes, labels and scores one run's batch of designs (29 Dec 2026). The
run's claim says which version of the instructions to use and what it may
spend. Run it through make_batch.sh, again and again until it prints BATCH
DONE: it goes on where it stopped, also after a crash.

  1. plan      which kinds of hardware, a third of them about a memory
  2. ask       the changes of the version put together (asking.py)
  3. starts    the initiator writes a start for each kind
  4. labels    the labeler marks the wrong ones
  5. grow      the extender takes a step for every start, from kept designs
               that really do something (3 to 5 happen twice, half the batch
               each time; no more starts are asked for than there is money
               for with their steps, so a batch is half and half always)
  6. score     every rule of DEFINITION.md, with evidence for each HARD one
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
import llm_client                                                # noqa: E402
import memory                                                    # noqa: E402
import spend_guard                                               # noqa: E402
import sprint                                                    # noqa: E402
from extender import moves_check                                 # noqa: E402

# half and half (Rishab, 29 Dec): in the pilot 16% of the steps came out HARD
# and 5% of the starts. 42 starts and as many steps are what a run's share of
# the day pays for, with the steps that add unneeded logic left out (30 Dec)
STARTS, ROUNDS = 42, 2
# whatever the money buys, a step for every start (Rishab, 30 Dec): what a
# try cost on the sprint's first day, until this batch's own prices are known
START_COST, STEP_COST = 0.10, 0.13
HELD = 0.45                     # free money needed to ask one more question
LEAST_ROUND = 4                 # starts; fewer are not worth another round
ROUND_S = 75 * 60               # how long half a batch took on that day
MEMORY_SHARE = 1 / 3
KINDS = "initiator/catalog/kinds_reusable_911_even_2026-11-16.txt"
SCALES = "scales_real_hardware.txt"
FOR_LABELS = 0.7                # dollars kept back so all can be labeled
ASK_FOR_S = 4 * 3600            # no new question later than this in a run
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
        size = -(-len(kinds) // ROUNDS)
        sprint._write(path, {"run": run, "starts": [
            kinds[i:i + size] for i in range(0, len(kinds), size)]})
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
FIRST = "each_fact_needed"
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
                 key=lambda k: (k != FIRST, -why[k]))[:5]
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
        for program in ("initiator", "extender"):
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
        self.costs, self.round_s = self.work / "costs.jsonl", ROUND_S
        self.pushing = Pushing(self)
        self.until = datetime.fromisoformat(
            claim["claimed"]).timestamp() + ASK_FOR_S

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
        """Run a program, and note what its tries cost."""
        spent, tried = spend_guard.spent(self.spend), len(_lines(log))
        self.call(*cmd, **more)
        with open(self.costs, "a") as f:
            f.write(json.dumps({
                "what": what, "tries": len(_lines(log)) - tried,
                "dollars": spend_guard.spent(self.spend) - spent}) + "\n")

    def cost(self, what):
        rows = [r for r in _lines(self.costs) if r["what"] == what]
        tries, dollars = (sum(r[k] for r in rows) for k in ("tries", "dollars"))
        if tries < 5 or dollars <= 0:           # too little to go by
            return {"start": START_COST, "step": STEP_COST}[what]
        return dollars / tries

    def next_starts(self, plan):
        """(the kinds to ask for now, what the run may have spent when they
        are made). No kinds when the plan is done, or when there is no money
        or no time for them and their steps."""
        starts, steps = _lines(self.starts), _lines(self.steps)
        done = {r["construct"] for r in starts}
        left = [k for part in plan["starts"] for k in part if k not in done]
        if self.over() or starts and time.time() + self.round_s > self.until:
            return [], 0
        spent = spend_guard.spent(self.spend)
        start, step = self.cost("start"), self.cost("step")
        room = self.claim["may_spend"] - FOR_LABELS - HELD - spent \
            - step * max(0, len(starts) - len(steps))
        half = len(plan["starts"][0])
        n = min(int(room / (start + step)), half)
        if n < min(LEAST_ROUND, half, len(left)):
            return [], 0
        # should they cost more than thought, their steps still get theirs
        return left[:n], spent + room * start / (start + step) + HELD

    def make_starts(self, kinds, limit, batch, slots):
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
                    "--workers", 12, "--grade-slots", slots,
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

    def grow_some(self, target, slots):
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
                    "--workers", 8, "--grade-slots", slots,
                    "--seed", number(self.run, "grow", len(steps)),
                    "--start", ",".join(first))

    def even_up(self, slots):
        """Label the starts and take a step for each. False when that many
        steps could not be made: then more starts would only tip the batch."""
        self.gather()
        self.label()
        starts, steps = len(_lines(self.starts)), -1
        while steps < len(_lines(self.steps)) < starts:
            steps = len(_lines(self.steps))
            self.grow_some(starts, slots)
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

    def go(self):
        import score
        if (self.folder() / "scores.json").exists():
            self.say("this run's batch is made and scored")
            return
        if self.claim.get("recheck"):
            import gate             # it reads this file too
            for line in gate.check_left_over(self.root, self.claim):
                self.say(line)
        slots = score.cores()
        plan = make_plan(self.root, self.run, self.work)
        batch = what_is_asked(self.root, self.run, self.claim["version"],
                              self.work)
        even = not _lines(self.starts) or self.even_up(slots)
        while even:
            began, n = time.time(), len(_lines(self.starts))
            kinds, limit = self.next_starts(plan)
            if kinds:
                self.make_starts(kinds, limit, batch, slots)
            if len(_lines(self.starts)) == n:
                break
            even = self.even_up(slots)
            self.round_s = time.time() - began
        self.label()
        self.pushing.stop()
        if not _lines(self.corpus):
            sys.exit("no design was kept, so there is nothing to score; see "
                     f"{self.work}/log.txt")
        starts, steps = len(_lines(self.starts)), len(_lines(self.steps))
        self.say(f"asked {starts} starts and {steps} steps, kept "
                 f"{len(_lines(self.corpus))}, spent "
                 f"${spend_guard.spent(self.spend):.2f}")
        s = self.score()
        s["designs_file"] = f"synthlab/batches/{self.run}/designs.jsonl"
        s["starts"], s["steps"] = starts, steps
        s["dollars"] = round(spend_guard.spent(self.spend), 4)
        shapes = self.work / "score/shapes.jsonl"
        mine = {r["id"] for r in _lines(self.folder() / "designs.jsonl")}
        _put(self.folder() / "logic.jsonl",
             [r for r in _lines(shapes) if r["id"] in mine])
        sprint._write(self.folder() / "scores.json", s)
        sprint.save(self.root, self.paths(), f"{self.run}: batch of "
                    f"{s['tries']} tries, {s['hard']} hard")
        got = sprint.settle(self.root)
        self.say("\n".join(f"{n}: {sprint.verdict(r)}"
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
