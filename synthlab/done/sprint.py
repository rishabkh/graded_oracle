"""The 7-day sprint: which job a run takes, how much it may spend, and
which changes are kept (29 Dec 2026). Six runs a day, overlapping, each on
a machine of its own; they meet only in the branch synthlab-sprint.

  bash synthlab/done/sprint.sh start        claim a job (commits, pushes)
  bash synthlab/done/sprint.sh take NAME    test this new change in this run
  bash synthlab/done/sprint.sh check NAME   can this change be applied?
  bash synthlab/done/sprint.sh settle       judge every finished batch
  bash synthlab/done/sprint.sh save WORDS   commit and push this run's files
  bash synthlab/done/sprint.sh status       where the sprint stands
  bash synthlab/done/sprint.sh end WHY      give up a job that cannot be done
  bash synthlab/done/sprint.sh commit-test  what a commit made here shows

A run claims its job by pushing synthlab/claims/<run>.json. GitHub takes
only one of two pushes made at the same moment; the other run looks again
and takes the next job, so no job is done twice. The claim also sets aside
the run's money, before any paid call, so the day's cap holds even when a
machine disappears.

A day is 24 hours, counted from the first run's start; a run belongs to the
day it started. After day 7 there is no job and no money.
"""
import json
import os
import re
import subprocess
import sys
import tempfile
import threading
import uuid
from datetime import datetime, timedelta, timezone
from pathlib import Path
from zoneinfo import ZoneInfo

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
sys.path[:0] = [str(HERE), str(ROOT)]
import asking                                                    # noqa: E402
import mix                                                       # noqa: E402
import spend_guard                                               # noqa: E402

BRANCH = "synthlab-sprint"
# The sprint was started twice. These runs, of 30 Dec 2026, lost every call to
# GPT longer than 5 minutes; the 7 days then began again from main (Rishab).
# Their names stay theirs, and their branch got another name.
FIRST_START = {f"2026-12-30_run{n}" for n in (1, 2, 3)}
INDIA = ZoneInfo("Asia/Kolkata")
DAYS, LEARNING_DAYS, RUNS_A_DAY = 7, 5, 6
DAY = timedelta(hours=24)
DAY_CAP = 64.0                  # dollars a day, all its runs together
LEAST = 2.0                     # less than this buys no batch
LEAST_TO_LEARN = 8.0            # and less than this none of 60 tries
RUN_TIME = timedelta(hours=6)
GONE_AFTER = timedelta(hours=7)     # its machine is surely gone by then
# the bar a change clears on each of two batches: more hard designs than the
# version it was added to, and at most this far below the starting setup in
# the other two, so that small drops cannot add up over several kept changes
HARD_UP, KEPT_DOWN, VARIETY_DOWN = 0.05, 0.05, 0.05
# When HARD is far above the starting setup's, more of the kept designs may be
# lost (1 Jan 2027, Rishab). A batch that is further under than KEPT_DOWN then
# ends nothing by itself: the two batches together may be KEPT_DOWN_MOST under.
# One batch can be 6 points off by luck alone, and a limit of 10 points for
# each would still have dropped the change this was made for. HARD is held
# against the starting setup here, as the kept share is, or every change added
# to a version that keeps fewer would fall for what that version lost.
HARD_FAR_UP, KEPT_DOWN_MOST = 0.10, 0.10
# A change can be tried in place of one that was kept (`instead_of`). It takes
# the place when its two batches together keep this many more designs and HARD
# is at most INSTEAD_HARD_DOWN lower. A first batch that is further down in
# HARD than INSTEAD_FIRST_DOWN, or keeps no more designs, ends it.
INSTEAD_KEPT_UP, INSTEAD_HARD_DOWN, INSTEAD_FIRST_DOWN = 0.05, 0.05, 0.10
# A change that is under the bar on HARD alone can still be kept for the mix
# (31 Dec 2026, Rishab): when HARD on its two batches together is not lower than
# in the version it was added to, and memory designs are at least mix.CLOSER
# nearer to 30 to 40% of the HARD ones. A first batch further down than this
# ends it all the same, and so does one that is not mix.FIRST_CLOSER nearer by
# itself (1 Jan 2027).
HARD_DOWN = 0.05
BASELINES = 2
FEWEST_TRIES = 60               # a smaller batch says too little to judge by
# a batch is half starts and half steps, which come out HARD three times as
# often; one that broke off with less of either is not compared (30 Dec 2026)
LEAST_OF_EACH = 0.4
CHANCES = 2                     # runs of a change that give nothing to judge
# in the scores of a batch whose size was fitted to the run's time. Those made
# before that (31 Dec 2026) were cut short at 42 tries by the clock, so a small
# one of them is no chance used up (Rishab)
SIZED = "sized_to_the_time"
FIRST_TRIES_ON_LAST_DAY = 4     # later ones have no time for a second batch
APPROVED = "synthlab/done/approved_changes.txt"
# what Rishab decided over the rule: changes that are kept, and changes that
# get no turn for now, each with the day and the reason
DECIDED = "synthlab/done/decided_by_rishab.json"
# Rishab, 30 Dec: nothing committed says which tool made it. Every commit has
# this name, no signature and one line; saved words name no tool.
NAME, EMAIL = "synthlab run", "synthlab@localhost"
TOOLS = spend_guard.TOOLS
WAITS_FOR_OK = "waits for Rishab's OK: it lifts or rewords the assume ban"
WAITS_FOR_THE_MIX = "under the bar on HARD; it waits because the mix is not " \
    "known yet, and only the mix could keep it"


def _json(path):
    return json.loads(Path(path).read_text())


def _write(path, data):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(data, indent=1) + "\n")


def even(scores):
    """Does the batch hold enough of both, starts and steps?"""
    return "starts" not in scores or \
        min(scores["starts"], scores["steps"]) >= \
        LEAST_OF_EACH * scores["tries"]


def can_be_judged(scores):
    return scores["tries"] >= FEWEST_TRIES and even(scores)


def says_nothing(scores):
    """Is this a chance the change had and that gave nothing to judge?"""
    return not can_be_judged(scores) and bool(scores.get(SIZED))


def not_compared(scores):
    """Why a batch says nothing about a change, in a few words."""
    if not even(scores):
        return (f"{scores['starts']} starts and {scores['steps']} steps: "
                "not compared")
    return "" if can_be_judged(scores) else \
        f"{scores['tries']} tries: too few to judge a change by"


# --- what the branch says --------------------------------------------------

class State:
    def __init__(self, root=ROOT):
        self.root = Path(root)
        lab = self.root / "synthlab"
        self.claims = sorted((_json(p) for p in lab.glob("claims/*.json")),
                             key=lambda c: (c["claimed"], c["run"]))
        self.scores = {p.parent.name: _json(p)
                       for p in lab.glob("batches/*/scores.json")}
        self.checked = {p.parent.name: _json(p)
                        for p in lab.glob("batches/*/checked_again.json")}
        self.changes = {p.parent.name: _json(p)
                        for p in lab.glob("changes/*/change.json")}
        self.results = {p.parent.name: self.in_line(p.parent.name, _json(p))
                        for p in lab.glob("changes/*/results.json")}
        path = self.root / DECIDED
        decided = _json(path) if path.exists() else {}
        self.held = decided.get("held", {})
        self.decided = decided.get("kept", {})
        for name, d in self.decided.items():
            r = self.results.get(name) or {"kept": None, "batches": []}
            if name in self.changes and r.get("decided") != d:
                self.results[name] = {
                    **{k: v for k, v in r.items() if not k.startswith("why_")},
                    "kept": True, "decided": d, "place": r.get("place") or
                    1 + max((x.get("place", 0) for x in
                             self.results.values()), default=0)}

    def instead_of(self, name):
        """The kept change this one is tried in place of, or None."""
        return self.changes.get(name, {}).get("instead_of")

    def under(self, name, version):
        """The version a change is added to: without the one it replaces."""
        return [n for n in version if n not in (name, self.instead_of(name))]

    def against(self, name, version):
        """The version its batch is compared with: with the one it replaces."""
        old = self.instead_of(name)
        return [*self.under(name, version), *([old] if old else [])]

    def in_line(self, name, r):
        """A change's results, its batches judged by the rule as it is now;
        one that was set aside for batches the old scripts cut short is back
        in line, and so is one dropped after its first batch by a rule that
        has become milder since. `judge` puts its file right."""
        r = {**r, "batches": [
            {**b, **dict(zip(("passed", "why_not"), self.one_batch(name, b)))}
            if "compared_with" in b else b for b in r["batches"]]}
        if self.instead_of(name):
            return r
        if r["kept"] is False and len(r["batches"]) == 1 and open_for_the_mix(
                r["batches"]) and not {"aside", "cannot",
                                       "why_not_the_mix"} & set(r):
            return {**r, "kept": None}
        cut = [run for run in r.get("aside", ()) if run in self.scores
               and not says_nothing(self.scores[run])]
        if not cut:
            return r
        return {**{k: v for k, v in r.items() if k not in ("aside", "judged")},
                "kept": None, "back_in_line": cut}

    def one_batch(self, name, b):
        """Does one batch of a change clear its bar? (yes or no, why not)"""
        if self.instead_of(name):
            return compare_instead(b, b["compared_with"], b["starting_setup"])
        return compare(b, b["compared_with"], b["starting_setup"])

    # versions: the starting setup is [], and each kept change adds its name
    # or takes the place of an earlier one
    def best(self):
        kept = {n: r["place"] for n, r in self.results.items()
                if r["kept"] is True}
        gone = {self.instead_of(n) for n in kept}
        return sorted(set(kept) - gone, key=lambda n: (kept[n], n))

    def finished(self, version):
        """Runs that scored a batch of exactly these changes, half starts and
        half steps."""
        return [c["run"] for c in self.claims if c["run"] in self.scores
                and even(self.scores[c["run"]])
                and sorted(c["version"]) == sorted(version)]

    def in_vain(self, name, now):
        """Runs of a change that are over, spent money, and gave no batch it
        can be judged by. After CHANCES of them it is set aside (Rishab,
        30 Dec 2026), or it would be tried again for ever."""
        def nothing(c):
            if c["run"] in self.scores:
                return says_nothing(self.scores[c["run"]])
            return not self.running(c, now) and \
                spend_guard.spent(self.root / spend_file(c)) > 0
        return [c["run"] for c in self.claims
                if c["change"] == name and nothing(c)]

    def unchecked(self, run):
        """Its HARD designs that were not checked a second time yet."""
        designs = self.scores.get(run, {}).get("designs", {})
        return sorted(i for i, d in designs.items()
                      if d["hard"] and i not in self.checked.get(run, {}))

    def left_over(self, now):
        """Runs whose time ran out before their HARD designs were checked
        again, and that no run is seeing to."""
        seen_to = {r for c in self.claims if self.running(c, now)
                   for r in c.get("recheck", ())}
        return [c["run"] for c in self.claims
                if now - datetime.fromisoformat(c["claimed"]) > RUN_TIME
                and self.unchecked(c["run"]) and c["run"] not in seen_to]

    def running(self, claim, now):
        return claim["run"] not in self.scores and not claim.get("ended") \
            and now - datetime.fromisoformat(claim["claimed"]) < GONE_AFTER

    def day(self, now):
        """1 for the first 24 hours from the first run's start. A run that
        broke before it spent anything does not start the clock."""
        first = min((datetime.fromisoformat(c["claimed"]) for c in self.claims
                     if not c.get("ended") or self.spent(c)), default=now)
        return max(1, (now - first) // DAY + 1)

    def spent(self, claim):
        """What a run counts against its day: what it spent once it is over,
        all it set aside until then (or for ever, if its machine went)."""
        if claim["run"] in self.scores or claim.get("ended"):
            return spend_guard.spent(self.root / spend_file(claim))
        return claim["may_spend"]

    def today(self, now):
        day = self.day(now)
        return [c for c in self.claims
                if self.day(datetime.fromisoformat(c["claimed"])) == day]


def spend_file(claim):
    return f"synthlab/spend/{claim['date']}/{claim['run']}.jsonl"


def money_for_a_run(state, now):
    """An even share of what the day has left; what earlier runs did not
    use goes to the later ones."""
    today = state.today(now)
    left = DAY_CAP - sum(state.spent(c) for c in today)
    runs_left = max(1, RUNS_A_DAY - len(today))
    return max(0.0, int(100 * left / runs_left) / 100)


def pool(state, version):
    """All finished batches of one version, as one."""
    runs = state.finished(version)
    got = [state.scores[r] for r in runs]
    tries, kept, hard = (sum(s[k] for s in got)
                         for k in ("tries", "kept", "hard"))
    varied = sum((s["variety"] or 0) * s["kept"] for s in got)
    return {"runs": runs, "tries": tries, "kept": kept, "hard": hard,
            "hard_share": hard / tries if tries else None,
            "kept_share": kept / tries if tries else None,
            "variety": varied / kept if kept else None}


# --- the next job ----------------------------------------------------------

def _job(job, version, why, change=None):
    return {"job": job, "change": change, "version": version, "why": why}


def can_learn(state, name):
    """A change that tells GPT about earlier batches needs one to tell of."""
    asks = state.changes[name].get("batch") or {}
    hard = sum(s["hard"] for s in state.scores.values())
    return not (asks.get("common_reasons") and not state.scores
                or asks.get("hard_examples") and not hard)


def adds_nothing(state, name, best):
    """Does the best version do all this already?"""
    return bool(best) and name not in best and together(
        state.root, [*state.under(name, best), name]) == together(
            state.root, best)


def next_job(state, now):
    day, best = state.day(now), state.best()
    if day > DAYS:
        return _job("stop", best, "the 7 days are over: no more paid calls "
                                  "until Rishab has looked")
    if day > LEARNING_DAYS:
        return _job("make", best, f"day {day}: every run makes designs with "
                                  "the best version")
    live = [c for c in state.claims if state.running(c, now)]
    of_best = [c for c in state.claims
               if sorted(c["version"]) == sorted(best)
               and (c in live or c["run"] in state.finished(best))]
    if day == 1 and not best and len(of_best) < BASELINES:
        return _job("baseline", [], "day 1 starts with two batches of the "
                                    "starting setup")
    if not of_best:
        return _job("best", best, "the current best version has no batch of "
                                  "its own yet to compare with")
    if day > 1 and not any(c in of_best for c in state.today(now)):
        return _job("best", best, "the day's batch of the current best "
                                  "version, to compare with")
    busy = {c["change"] for c in live}

    def waiting(n):
        """Batches a change has that may have its next one now, or None."""
        r = state.results.get(n)
        if n in busy or r and r["kept"] is not None or n in state.held or \
                len(state.in_vain(n, now)) >= CHANCES or \
                state.instead_of(n) not in (None, *best) or \
                adds_nothing(state, n, best):
            return None
        unjudged = [c for c in state.claims if c["change"] == n
                    and c["run"] in state.scores and c["run"] not in
                    {b["run"] for b in (r or {"batches": []})["batches"]}
                    and can_be_judged(state.scores[c["run"]])]
        if unjudged or r and (len(r["batches"]) >= 2 or not cleared(
                r["batches"]) and not for_the_mix(state, r)[0]):
            return None
        return len(r["batches"]) if r else 0
    names = sorted(state.changes, key=lambda n: (
        state.changes[n].get("order", 10), n))
    first = next((n for n in names if waiting(n) == 0
                  and can_learn(state, n)), None)
    second = next((n for n in names if waiting(n)), None)
    if second and not (day == 1 and first):     # day 1 is for first tries
        return _job("second try", [*state.under(second, best), second],
                    "its first batch " + (
            "cleared the bar" if cleared(state.results[second]["batches"])
            else "is under the bar on HARD but brought the mix closer, so the "
                 "change may still be kept for the mix"), second)
    if day == LEARNING_DAYS and \
            len(state.today(now)) >= FIRST_TRIES_ON_LAST_DAY:
        return _job("best", best, "too late in the learning days for a "
                                  "change to get its two batches")
    if first:
        return _job("first try", [*state.under(first, best), first],
                    "the next change in line" + (
                        f"; it is tried in place of {state.instead_of(first)}"
                        if state.instead_of(first) else ""), first)
    return _job("new change", best, "no change is waiting: write one, aimed "
                                    "at the biggest reason designs fail")


# --- judging ---------------------------------------------------------------

def _shares(scores):
    return {"hard_share": scores["hard"] / scores["tries"],
            "kept_share": scores["kept"] / scores["tries"],
            "variety": scores["variety"] or 0}


def kept_limit(hard_share, start):
    """How far the kept share may be under the starting setup's."""
    return KEPT_DOWN_MOST if hard_share >= \
        start["hard_share"] + HARD_FAR_UP - 1e-9 else KEPT_DOWN


def _variety(now, start):
    return [f"variety {now['variety']:.1%}, more than 5 points under "
            f"the starting setup's {start['variety'] or 0:.1%}"] if \
        now["variety"] < (start["variety"] or 0) - VARIETY_DOWN - 1e-9 else []


def compare(scores, base, start, up=HARD_UP):
    """Does one batch clear the bar? `base` is the version the change was
    added to, `start` the starting setup. (yes or no, why not) A low kept
    share is left to both batches together when HARD is far up."""
    now, tiny, why = _shares(scores), 1e-9, []
    if now["hard_share"] < base["hard_share"] + up - tiny:
        why.append(f"hard share {base['hard_share']:.1%} -> "
                   f"{now['hard_share']:.1%}, less than 5 points up")
    if now["kept_share"] < start["kept_share"] - KEPT_DOWN - tiny and \
            kept_limit(now["hard_share"], start) == KEPT_DOWN:
        why.append(f"kept share {now['kept_share']:.1%}, more than 5 points "
                   f"under the starting setup's {start['kept_share']:.1%}")
    why += _variety(now, start)
    return not why, why


def compare_instead(scores, base, start):
    """Is a first batch of a change that is to replace another good enough
    for a second? `base` is the version it would replace."""
    now, why = _shares(scores), []
    if now["hard_share"] < base["hard_share"] - INSTEAD_FIRST_DOWN - 1e-9:
        why.append(f"hard share {base['hard_share']:.1%} -> "
                   f"{now['hard_share']:.1%}, more than "
                   f"{100 * INSTEAD_FIRST_DOWN:.0f} points down")
    if now["kept_share"] <= base["kept_share"] + 1e-9:
        why.append(f"kept share {base['kept_share']:.1%} -> "
                   f"{now['kept_share']:.1%}, no more designs kept")
    why += _variety(now, start)
    return not why, why


def _together(batches):
    """(shares of the batches as one, those of what they were compared with)"""
    tries = sum(b["tries"] for b in batches)
    return [{k: sum(b["tries"] * of(b)[k] for b in batches) / tries
             for k in ("hard_share", "kept_share")}
            for of in (_shares, lambda b: b["compared_with"])]


def kept_together(batches):
    """Why both batches together keep too few designs; [] when they don't, or
    when each alone is near enough."""
    start = batches[-1]["starting_setup"]
    if all(_shares(b)["kept_share"] >= b["starting_setup"]["kept_share"]
           - KEPT_DOWN - 1e-9 for b in batches):
        return []
    now, _ = _together(batches)
    most = kept_limit(now["hard_share"], start)
    return [f"kept share of both batches together {now['kept_share']:.1%}, "
            f"more than {100 * most:.0f} points under the starting setup's "
            f"{start['kept_share']:.1%}"] if \
        now["kept_share"] < start["kept_share"] - most - 1e-9 else []


def instead_together(batches):
    """Why two batches do not earn a change the place of another one."""
    (now, old), why = _together(batches), []
    if now["hard_share"] < old["hard_share"] - INSTEAD_HARD_DOWN - 1e-9:
        why.append(f"hard share of both batches together "
                   f"{old['hard_share']:.1%} -> {now['hard_share']:.1%}, more "
                   f"than {100 * INSTEAD_HARD_DOWN:.0f} points down")
    if now["kept_share"] < old["kept_share"] + INSTEAD_KEPT_UP - 1e-9:
        why.append(f"kept share of both batches together "
                   f"{old['kept_share']:.1%} -> {now['kept_share']:.1%}, less "
                   f"than {100 * INSTEAD_KEPT_UP:.0f} points up")
    return why


def cleared(batches):
    return all(b["passed"] for b in batches)


def open_for_the_mix(batches):
    """May these batches still lead to a change kept for the mix? The first
    is at most HARD_DOWN under in HARD; the second is held against it only
    together with the first. Each keeps enough designs, of enough kinds."""
    return all(compare(b, b["compared_with"], b["starting_setup"],
                       -HARD_DOWN if n == 0 else -1)[0]
               for n, b in enumerate(batches))


def closer(batches, was, now):
    """Is the change kept for the mix? was, now: the memory share of the HARD
    designs, of the version it was added to and of its two batches together.
    (yes or no, why not)"""
    before, after, tiny = mix.outside(was), mix.outside(now), 1e-9
    tries = sum(b["tries"] for b in batches)
    hard = sum(b["hard"] for b in batches) / tries
    base = sum(b["tries"] * b["compared_with"]["hard_share"]
               for b in batches) / tries
    why = []
    if hard < base - tiny:
        why.append(f"hard share of both batches together {base:.1%} -> "
                   f"{hard:.1%}, lower")
    if before - after < mix.CLOSER - tiny:
        why.append(f"memory designs {was:.0%} -> {now:.0%} of the HARD ones, "
                   f"less than {100 * mix.CLOSER:.0f} points closer to 30 to "
                   "40%")
    return not why, why


def for_the_mix(state, r):
    """Can a change under the bar on HARD be kept for the mix? With one batch:
    is a second worth its money? (True, False or None when the mix is not
    known yet; why not; the two memory shares)"""
    runs = sorted({x for b in r["batches"]
                   for x in b["compared_with"]["runs"]})
    was, now, start = (mix.of(state.root, x, state.scores) for x in (
        runs, [b["run"] for b in r["batches"]], pool(state, [])["runs"]))
    if not all(map(mix.known, (was, start, now))):
        return None, [], None
    was, now = was["hard"]["share"], now["hard"]["share"]
    if len(r["batches"]) >= 2:
        return *closer(r["batches"], was, now), [was, now]
    if mix.outside(was) < mix.CLOSER - 1e-9:
        return False, [f"memory designs were {was:.0%} of the HARD ones "
                       f"before it, less than {100 * mix.CLOSER:.0f} points "
                       "outside 30 to 40%, so the mix cannot keep it"], None
    if mix.outside(was) - mix.outside(now) < mix.FIRST_CLOSER - 1e-9:
        return False, [f"memory designs {was:.0%} -> {now:.0%} of the HARD "
                       "ones in the first batch, less than "
                       f"{100 * mix.FIRST_CLOSER:.0f} points closer to 30 to "
                       "40%, so no second batch"], None
    return True, [], None


def judge(state, now):
    """{change: its results} for every change whose results are not what the
    branch says of it. Two batches over the bar keep a change, and one under
    it ends it, unless it is under on HARD alone and may be kept for the mix
    (for_the_mix), or its kept share is for both batches together to decide
    (kept_together). One that is to replace another is held against that one
    (instead_together). None is kept whose batches together move the mix of
    kinds away from what Rishab wants (mix.py). One without two batches to
    judge by is set aside after two runs in vain."""
    out = {}
    for name in state.changes:
        r = state.results.get(name) or {"kept": None, "batches": []}
        path = state.root / f"synthlab/changes/{name}/results.json"
        was = _json(path) if path.exists() else {"kept": None, "batches": []}
        if r["kept"] is not None:
            if r.get("decided") != was.get("decided"):
                out[name] = {**r, "judged": now.isoformat(timespec="seconds")}
            continue
        r = {**r, "batches": list(r["batches"])}
        instead = state.instead_of(name)
        done = {b["run"] for b in r["batches"]}
        for c in state.claims:
            run = c["run"]
            if c["change"] != name or run in done or run not in state.scores:
                continue
            if not can_be_judged(state.scores[run]) or r["kept"] is False:
                continue
            base = pool(state, state.against(name, c["version"]))
            start = pool(state, [])
            waits = [x for x in state.claims if x["job"] == "baseline"
                     and state.running(x, now)]
            if not base["runs"] or not start["runs"] or \
                    waits and len(start["runs"]) < BASELINES:
                continue                    # nothing to compare with yet
            s = state.scores[run]
            b = {"tries": s["tries"], "kept": s["kept"], "hard": s["hard"],
                 "variety": s["variety"], "compared_with": base,
                 "starting_setup": start}
            passed, why = state.one_batch(name, b)
            r["batches"].append({"run": run, "passed": passed,
                                 "why_not": why, **b})
            if not passed and (len(r["batches"]) == 1 if instead else
                               not open_for_the_mix(r["batches"])):
                r["kept"] = False
        in_vain = state.in_vain(name, now)
        if r["kept"] is None and len(r["batches"]) < 2 and \
                len(in_vain) >= CHANCES:
            r["kept"], r["aside"] = False, in_vain
        r.pop("waits", None)
        if r["kept"] is None and len(r["batches"]) >= 2:
            why = (instead_together if instead else kept_together)(
                r["batches"])
            if why:
                r["kept"], r["why_not_together"] = False, why
        if r["kept"] is None and not instead and not cleared(r["batches"]):
            can, why, shares = for_the_mix(state, r)
            if can is None:
                r["waits"] = WAITS_FOR_THE_MIX
            elif not can:
                r["kept"], r["why_not_the_mix"] = False, why
            elif shares:
                r["memory_of_hard"] = shares
        if r["kept"] is None and len(r["batches"]) >= 2 and \
                "waits" not in r:
            why, r["mix"] = mix.verdict(*(
                mix.of(state.root, runs, state.scores) for runs in (
                    [b["run"] for b in r["batches"]], pool(state, [])["runs"])))
            if why:
                r["kept"], r["why_not_the_mix"] = False, why
            elif needs_ok(state.root, name, state.changes[name]):
                r["waits"] = WAITS_FOR_OK
            else:
                r["kept"], r["place"] = True, 1 + max(
                    (x.get("place", 0) for x in [*state.results.values(),
                                                 *out.values()]), default=0)
        if r == was:
            continue
        r["judged"] = now.isoformat(timespec="seconds")
        out[name] = r
    return out


def needs_ok(root, name, change):
    """A change that touches the assume ban is Rishab's to keep."""
    if not asking.touches_assume({k: change.get(k)
                                  for k in ("initiator", "extender")}):
        return False
    path = Path(root) / APPROVED
    return not path.exists() or name not in path.read_text().split()


# --- git -------------------------------------------------------------------

class NotHere(SystemExit):
    pass


# the spend log and an earlier run's second check are saved beside the making
_ONE_AT_A_TIME = threading.RLock()


def git(root, *args, ok=False):
    who = {f"GIT_{w}_{k}": v for w in ("AUTHOR", "COMMITTER")
           for k, v in (("NAME", NAME), ("EMAIL", EMAIL))}
    r = subprocess.run(["git", "-c", "commit.gpgsign=false", *args], cwd=root,
                       capture_output=True, text=True,
                       env={**os.environ, **who})
    if r.returncode and not ok:
        sys.exit(f"git {' '.join(args[:3])} failed: "
                 f"{(r.stderr or r.stdout).strip()[-400:]}")
    return r


def no_tool(text):
    return TOOLS.sub("the run", text)


def commit_shows():
    """A commit made on this machine and thrown away, as git stores it, and
    whether it shows our name, our one line and nothing else."""
    with tempfile.TemporaryDirectory() as d:
        git(d, "init", "-q")
        git(d, "commit", "--allow-empty", "-m", "a test")
        commit = git(d, "cat-file", "-p", "HEAD").stdout
    who = re.escape(f"{NAME} <{EMAIL}>") + r" \d+ [+-]\d+\n"
    return commit, bool(re.fullmatch(
        rf"tree \w+\nauthor {who}committer {who}\na test\n", commit))


def _only_in_the_lab(root):
    if os.environ.get("SYNTH_LAB") != "1":
        raise NotHere("this commits and pushes, which only the synthlab's "
                      "cloud runs may do (SYNTH_LAB=1); nothing was done")
    if git(root, "branch", "--show-current").stdout.strip() != BRANCH:
        raise NotHere(f"this machine is not on {BRANCH}; run `start` first")


def fetch(root, ok=False):
    """Bring in main and the shared branch as they are at GitHub now, by
    name: a cloud machine's copy may hold only the newest commit of main and
    know of no other branch. The * lets it work before the branch exists, and
    --prune forgets one that is gone."""
    short = git(root, "rev-parse",
                "--is-shallow-repository").stdout.strip() == "true"
    return git(root, "fetch", "--prune",
               *(["--unshallow"] if short else []), "origin",
               "+refs/heads/main:refs/remotes/origin/main",
               f"+refs/heads/{BRANCH}*:refs/remotes/origin/{BRANCH}*", ok=ok)


def _on_the_branch(root):
    """Go to the shared branch as it is at GitHub now."""
    if os.environ.get("SYNTH_LAB") != "1":
        raise NotHere("only the synthlab's cloud runs claim jobs "
                      "(SYNTH_LAB=1); nothing was done")
    for k, v in (("user.name", NAME), ("user.email", EMAIL),
                 ("commit.gpgsign", "false")):      # for a commit by hand
        git(root, "config", k, v)
    fetch(root)
    there = git(root, "rev-parse", "--verify", f"origin/{BRANCH}",
                ok=True).returncode == 0
    if there and FIRST_START & {Path(f).stem for f in git(
            root, "ls-tree", "-r", "--name-only", f"origin/{BRANCH}",
            "synthlab/claims").stdout.splitlines()}:
        # going there would bring back its old scripts too
        raise NotHere(f"{BRANCH} at GitHub is still the branch of the first "
                      "three runs, with their old scripts. Rishab must have it "
                      "renamed before the 7 days start again; nothing was "
                      "claimed, and no paid call may be made")
    here = git(root, "rev-parse", "--verify", f"refs/heads/{BRANCH}",
               ok=True).returncode == 0
    if here:
        git(root, "switch", BRANCH)
    else:
        git(root, "switch", "--no-track", "-c", BRANCH,
            f"origin/{BRANCH}" if there else "origin/main")
    if there and here:
        git(root, "rebase", f"origin/{BRANCH}")


def _catch_up(root):
    fetch(root)
    if git(root, "rev-parse", "--verify", f"origin/{BRANCH}",
           ok=True).returncode == 0:
        if git(root, "rebase", "--autostash", f"origin/{BRANCH}",
               ok=True).returncode:
            git(root, "rebase", "--abort", ok=True)
            return False
    return True


def _commit(root, paths, words):
    for f in (Path(root) / "synthlab/NOTES.md",
              *Path(root).glob("synthlab/changes/*/change.json")):
        if f.exists() and TOOLS.search(f.read_text()):
            f.write_text(no_tool(f.read_text()))
    for p in paths:
        if (Path(root) / p).exists():
            git(root, "add", "-A", "--", p)
    if not git(root, "diff", "--cached", "--name-only").stdout.strip():
        return False
    git(root, "commit", "-m", no_tool(words.strip().split("\n")[0]))
    return True


def _push(root):
    return git(root, "push", "origin", f"HEAD:refs/heads/{BRANCH}",
               ok=True).returncode == 0


def save(root, paths, words, tries=8):
    """Commit a run's own files and push them, after whatever other runs
    pushed meanwhile. Files of different runs never clash."""
    _only_in_the_lab(root)
    with _ONE_AT_A_TIME:
        _commit(root, paths, words)
        for _ in range(tries):
            if _push(root):
                return
            if not _catch_up(root):
                sys.exit("another run pushed something that clashes with this "
                         "run's files; look at `git status` and settle it by "
                         "hand")
        sys.exit(f"could not push to {BRANCH} after {tries} tries; the commit "
                 "is still here")


def _decide_and_push(root, decide, tries=12):
    """Decide something from the branch as it is now and push it; when
    another run pushed first, take it back and decide again."""
    for _ in range(tries):
        got, paths, words = decide()
        if not paths or not _commit(root, paths, words):
            return got
        if _push(root):
            return got
        git(root, "reset", "--keep", "HEAD~1")
        if not _catch_up(root):
            sys.exit("this machine's branch clashes with GitHub's; nothing "
                     "was decided")
    sys.exit(f"could not push to {BRANCH} after {tries} tries")


# --- the commands ----------------------------------------------------------

def job_file(root):
    return Path(root) / "runs" / "synthlab" / "job.json"


def current(root=ROOT):
    """This machine's claim, or None."""
    path = job_file(root)
    return _json(path) if path.exists() else None


def start(root=ROOT, clock=lambda: datetime.now(timezone.utc)):
    root, mine = Path(root), current(root)
    if mine:
        return mine                 # the same run, going on
    _on_the_branch(root)

    def decide():
        now, state, dropped = clock(), State(root), []
        job, money = next_job(state, now), money_for_a_run(state, now)
        while job["change"]:
            why = change_problems(root, job["change"], state.best())
            if not why:
                break
            # it does not fit on top of what was kept meanwhile
            old = state.results.get(job["change"]) or {"batches": []}
            path = f"synthlab/changes/{job['change']}/results.json"
            _write(root / path, {**old, "kept": False, "cannot": why})
            dropped.append(path)
            state = State(root)
            job = next_job(state, now)
        least = LEAST if job["job"] == "make" else LEAST_TO_LEARN
        if job["job"] != "stop" and money < least:
            job = _job("stop", job["version"], f"too little of the day's "
                       f"${DAY_CAP:.0f} is left for a batch")
        if job["job"] == "stop":
            return {**job, "run": None}, dropped, "changes that do not fit"
        date = str(now.astimezone(INDIA).date())    # only for its name
        n = 1 + max([int(r.rsplit("_run", 1)[1]) for r in
                     FIRST_START | {c["run"] for c in state.claims}
                     if r.startswith(date)], default=0)
        claim = {"run": f"{date}_run{n}", "date": date,
                 "day": state.day(now), "claimed": now.isoformat(
                     timespec="seconds"), "may_spend": money,
                 # without this, two machines claiming in the same second
                 # make one and the same commit, and GitHub takes it from both
                 "machine": uuid.uuid4().hex[:12], **job}
        left = state.left_over(now)
        if left:
            claim["recheck"] = left
        path = f"synthlab/claims/{claim['run']}.json"
        _write(root / path, claim)
        return claim, [path, *dropped], f"{claim['run']}: {job['job']}" + (
            f" of {job['change']}" if job["change"] else "")
    claim = _decide_and_push(root, decide)
    if not claim["run"]:
        return claim
    claim["start_commit"] = git(root, "rev-parse", "HEAD").stdout.strip()
    _write(job_file(root), claim)
    return claim


def take(name, root=ROOT):
    """A run whose job is to write a new change tests it itself."""
    root, mine = Path(root), current(root)
    if not mine or mine["job"] != "new change" or mine["change"]:
        sys.exit("this run's job is not to write a new change; nothing was "
                 "done")
    if (root / "synthlab" / "batches" / mine["run"]).exists():
        sys.exit("this run has already made its batch; nothing was done")
    problems = change_problems(root, name, mine["version"])
    if problems:
        sys.exit("\n".join(problems))
    _only_in_the_lab(root)

    def decide():
        state = State(root)
        if any(c["change"] == name for c in state.claims):
            sys.exit(f"another run took {name}; nothing was done")
        claim = {k: v for k, v in mine.items() if k != "start_commit"}
        claim.update(change=name, version=[
            *state.under(name, mine["version"]), name])
        path = f"synthlab/claims/{mine['run']}.json"
        _write(root / path, claim)
        return claim, [path, f"synthlab/changes/{name}"], \
            f"{mine['run']}: first try of {name}"
    claim = _decide_and_push(root, decide)
    _write(job_file(root), {**claim, "start_commit": mine["start_commit"]})
    return claim


def end(why, root=ROOT):
    """A run that stops without scores: its job is free again, and what it
    set aside and did not spend goes back to the day."""
    root, mine = Path(root), current(root)
    if not mine:
        return
    path, why = f"synthlab/claims/{mine['run']}.json", no_tool(why)
    _write(root / path, {**_json(root / path), "ended": why})
    save(root, [path, spend_file(mine)], f"{mine['run']} ended: {why}"[:200])


def settle(root=ROOT, clock=lambda: datetime.now(timezone.utc)):
    """Judge what can be judged and push it: {change: its results}."""
    root = Path(root)
    _only_in_the_lab(root)

    def decide():
        got, paths = judge(State(root), clock()), []
        for name, r in got.items():
            paths.append(f"synthlab/changes/{name}/results.json")
            _write(root / paths[-1], r)
        return got, paths, "judged: " + ", ".join(
            f"{n} {verdict(r, _json(root / f'synthlab/changes/{n}/change.json'))}"
            for n, r in got.items())
    with _ONE_AT_A_TIME:
        _catch_up(root)
        return _decide_and_push(root, decide)


def rightly_kept(state, name, r):
    """Is a kept change kept by the rule, or because Rishab said so? The mix
    is the gate's to look at."""
    if r.get("decided"):
        return r["decided"] == state.decided.get(name)
    if len(r["batches"]) < 2:
        return False
    if state.instead_of(name):
        return not instead_together(r["batches"])
    return cleared(r["batches"]) and not kept_together(r["batches"])


def verdict(r, change=None):
    if r.get("decided"):
        return f"kept: Rishab decided it on {r['decided']['on']}"
    if r["kept"] is True and (change or {}).get("instead_of"):
        return f"kept, in place of {change['instead_of']}"
    if r["kept"] is True:
        return "kept" if cleared(r["batches"]) else "kept for the mix"
    if r.get("aside"):
        return "set aside: no batch to judge from " + ", ".join(r["aside"])
    if r["kept"] is False:
        return "not kept"
    if not r["batches"]:
        return "back in line: its batches were cut short by the clock" \
            if r.get("back_in_line") else "waiting"
    if r.get("waits"):
        return r["waits"]
    return f"cleared {len(r['batches'])} batch of 2" \
        if cleared(r["batches"]) else \
        "1 batch of 2, under the bar on HARD; may still be kept for the mix"


# --- a change --------------------------------------------------------------

BATCH_SETTINGS = {
    "mode": lambda v, _: v in ("initiate", "two-step"),
    "scales": lambda v, _: v in ("scales_real_hardware.txt",
                                 "scales_biggest_for_trials.txt"),
    "hard_examples": lambda v, _: type(v) is int and 1 <= v <= 8,
    # True: told to both programs
    "common_reasons": lambda v, _: v is True or v == "initiator",
    "most_from_one_start": lambda v, _: type(v) is int and 1 <= v <= 10,
    "readmes": lambda v, folder: v == "readmes.jsonl"
    and (folder / v).exists(),
}
CHANGE_KEYS = {"what", "why", "by", "order", "initiator", "extender", "batch",
               "instead_of"}


# The starting setup: the extender as it is, but with none of the steps that
# add logic the property does not need (30 Dec, Rishab): rule 4 never counts
# such a design. The extender's own default stays as it was for other work.
STARTING_SETUP = {"DISTRACTOR_RATE": 0}


def together(root, version):
    """The starting setup and the changes of a version as one: (what
    asking.py reads, the batch's settings)."""
    ask, batch = {"extender": {"settings": dict(STARTING_SETUP)}}, {}
    for name in version:
        change = _json(Path(root) / "synthlab/changes" / name / "change.json")
        for part in ("initiator", "extender"):
            mine, into = change.get(part) or {}, ask.setdefault(part, {})
            if mine.get("extra"):
                into["extra"] = "\n\n".join(
                    x for x in (into.get("extra"), mine["extra"].strip()) if x)
            into.setdefault("rewords", []).extend(mine.get("rewords") or [])
            for k, v in (mine.get("settings") or {}).items():
                into.setdefault("settings", {})
                if isinstance(v, dict):
                    v = {**into["settings"].get(k, {}), **v}
                into["settings"][k] = v
        for k, v in (change.get("batch") or {}).items():
            batch[k] = f"synthlab/changes/{name}/{v}" if k == "readmes" else v
    return {p: {k: v for k, v in x.items() if v}
            for p, x in ask.items() if any(x.values())}, batch


_LOADS = """
import sys
sys.path[:0] = ["initiator", "extender", "."]
import run, extend, batch
"""


def change_problems(root, name, version):
    """Why a change cannot be tested on top of `version`; [] when it can."""
    folder = Path(root) / "synthlab" / "changes" / name
    if not (folder / "change.json").exists():
        return [f"there is no synthlab/changes/{name}/change.json"]
    try:
        change = _json(folder / "change.json")
    except ValueError as exc:
        return [f"{name}/change.json cannot be read: {exc}"]
    out = [f"{name} does not know {k}" for k in sorted(
        set(change) - CHANGE_KEYS)]
    out += [f"{name} needs {k}, in a sentence" for k in ("what", "why")
            if not str(change.get(k) or "").strip()]
    for k, v in (change.get("batch") or {}).items():
        if k not in BATCH_SETTINGS or not BATCH_SETTINGS[k](v, folder):
            out.append(f"{name}: the batch setting {k} cannot be {v!r}")
    if not any(change.get(k) for k in ("initiator", "extender", "batch")):
        out.append(f"{name} changes nothing")
    if out:
        return out
    version = [n for n in version if n != change.get("instead_of")]
    ask, _ = together(root, [*version, name])
    with tempfile.NamedTemporaryFile("w", suffix=".json") as fh:
        json.dump(ask, fh)
        fh.flush()
        r = subprocess.run([sys.executable, "-c", _LOADS], cwd=root,
                           env={**os.environ, asking.ENV: fh.name},
                           capture_output=True, text=True)
    if r.returncode:
        out.append(f"{name} cannot be applied: "
                   + (r.stderr.strip().splitlines() or ["?"])[-1])
    return out


# --- telling ---------------------------------------------------------------

def _pct(x):
    return "-" if x is None else f"{x:.1%}"


def status(state, now):
    best, out = state.best(), []
    out.append(f"day {state.day(now)} of {DAYS}; best version: "
               + (" + ".join(["starting setup", *best])))
    p = pool(state, best)
    out.append(f"its {len(p['runs'])} batches: {p['tries']} tries, kept "
               f"{_pct(p['kept_share'])}, hard {_pct(p['hard_share'])}, "
               f"variety {_pct(p['variety'])}")
    out += [f"  {words}: {mix.words(mix.of(state.root, runs, state.scores))}"
            for words, runs in (("its mix", p["runs"]), (
                "all batches", list(state.scores))) if runs]
    out.append(f"today: ${sum(state.spent(c) for c in state.today(now)):.2f}"
               f" of ${DAY_CAP:.0f} set aside or spent, "
               f"{len(state.today(now))} runs started")
    for c in state.claims:
        s = state.scores.get(c["run"])
        out.append(f"  {c['run']}: {c['job']} {c['change'] or ''} - " + (
            f"kept {s['kept']}/{s['tries']}, hard {s['hard']}, "
            f"${state.spent(c):.2f}"
            + "".join(f"; {w}" for w in [not_compared(s)] if w)
            if s else "running" if
            state.running(c, now) else "ended with no scores"))
        if s:
            out.append("    " + mix.words(mix.of(state.root, [c["run"]],
                                                 state.scores)))
    for n in sorted(state.changes):
        r = state.results.get(n)
        hold = state.held.get(n) if not r or r["kept"] is None else None
        out.append(f"  change {n}: " + (
            f"on hold (Rishab, {hold['on']}): {hold['why']}" if hold else
            "nothing to try: the best version does this already"
            if (not r or r["kept"] is None) and adds_nothing(state, n, best)
            else verdict(r, state.changes[n]) if r else "waiting"))
        out += [f"    {w}" for w in (r or {}).get("cannot", [])]
        for b in (r or {"batches": []})["batches"]:
            out += [f"    {b['run']}: {w}" for w in b["why_not"]]
        out += [f"    {w}" for w in (r or {}).get("why_not_together", [])]
        out += [f"    the mix: {w}"
                for w in (r or {}).get("why_not_the_mix", [])]
    return "\n".join(out)


def tell(claim):
    if claim["job"] == "stop":
        return f"NO JOB: {claim['why']}. End here; make no paid call."
    return (f"{claim['run']} (day {claim['day']}): {claim['job']}"
            + (f" of {claim['change']}" if claim["change"] else "")
            + f"\nwhy: {claim['why']}\nmade with: "
            + " + ".join(["starting setup", *claim["version"]])
            + f"\nmay spend: ${claim['may_spend']:.2f}"
            + (f"\nchecks again, beside its own work, the HARD designs of "
               f"{', '.join(claim['recheck'])}, whose time ran out"
               if claim.get("recheck") else ""))


def main(argv=None):
    a = list(sys.argv[1:] if argv is None else argv)
    if a[:1] == ["start"] and len(a) == 1:
        print(tell(start()))
    elif a[:1] == ["take"] and len(a) == 2:
        print(tell(take(a[1])))
    elif a[:1] == ["check"] and len(a) == 2:
        problems = change_problems(ROOT, a[1], State().best())
        print("\n".join(problems) or f"{a[1]} can be applied")
        return 1 if problems else 0
    elif a[:1] == ["settle"] and len(a) == 1:
        got = settle()
        changes = State().changes
        print("\n".join(f"{n}: {verdict(r, changes[n])}"
                        for n, r in got.items()) or "nothing new to judge")
    elif a[:1] == ["save"] and len(a) > 1:
        save(ROOT, ["synthlab/NOTES.md", "synthlab/changes",
                    "synthlab/spend", "synthlab/batches",
                    "synthlab/evidence", "synthlab/claims"], " ".join(a[1:]))
        print("saved and pushed")
    elif a == ["commit-test"]:
        commit, clean = commit_shows()
        print(commit)
        return 0 if clean else 1
    elif a[:1] == ["end"] and len(a) > 1:
        end(" ".join(a[1:]))
        print("the job is free again")
    elif a[:1] == ["status"] and len(a) == 1:
        print(status(State(), datetime.now(timezone.utc)))
    else:
        print(__doc__)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
