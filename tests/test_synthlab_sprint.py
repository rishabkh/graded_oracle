"""The sprint's planner (synthlab/done/sprint.py): jobs, claims, money and
which changes are kept (29 Dec 2026)."""
import json
import os
import subprocess
import threading
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta, timezone
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "synthlab" / "done"))
import sprint                                                    # noqa: E402

DAY1 = datetime(2026, 12, 30, 0, 10, tzinfo=sprint.INDIA)


def at(day=1, hour=0):
    return DAY1 + timedelta(days=day - 1, hours=hour)


class Lab:
    """A branch's files, written by hand."""

    def __init__(self, root):
        self.root = Path(root)
        self.n = 0

    def claim(self, when, job="best", change=None, version=(), scores=None,
              money=10.0, spent=None, mix=None, old=False):
        date = str(when.astimezone(sprint.INDIA).date())
        self.n += 1
        c = {"run": f"{date}_run{self.n}", "date": date, "job": job,
             "claimed": when.isoformat(), "change": change,
             "version": list(version), "may_spend": money}
        sprint._write(self.root / f"synthlab/claims/{c['run']}.json", c)
        if spent is not None:
            f = self.root / sprint.spend_file(c)
            f.parent.mkdir(parents=True, exist_ok=True)
            f.write_text(json.dumps({"kind": "paid", "id": "a",
                                     "dollars": spent}) + "\n")
        if scores:
            tries, kept, hard, variety = scores
            sprint._write(
                self.root / f"synthlab/batches/{c['run']}/scores.json",
                {"tries": tries, "kept": kept, "hard": hard,
                 "variety": variety, **(dict(zip(("starts", "steps"), mix))
                                        if mix else {}),
                 **({} if old else {sprint.SIZED: True})})
        return c["run"]

    def change(self, name, **more):
        sprint._write(self.root / f"synthlab/changes/{name}/change.json",
                      {"what": "w", "why": "y", "batch": {"mode": "two-step"},
                       "initiator": {"extra": f"Mind {name}."}, **more})

    def result(self, name, **r):
        sprint._write(self.root / f"synthlab/changes/{name}/results.json",
                      {"kept": None, "batches": [], **r})

    @property
    def state(self):
        return sprint.State(self.root)

    def job(self, when):
        j = sprint.next_job(self.state, when)
        return j["job"], j["change"], j["version"]


@pytest.fixture
def lab(tmp_path):
    return Lab(tmp_path)


BASE = (100, 70, 7, 0.95)


# --- jobs ------------------------------------------------------------------

def test_day_1_two_baselines_then_a_first_try_of_each_change(lab):
    for name, order in (("b-second", 2), ("a-third", 3), ("z-first", 1)):
        lab.change(name, order=order)
    assert lab.job(at()) == ("baseline", None, [])
    lab.claim(at(), "baseline", scores=BASE)
    assert lab.job(at(hour=4)) == ("baseline", None, [])
    lab.claim(at(hour=4), "baseline", scores=BASE)
    for h, name in ((8, "z-first"), (12, "b-second"), (16, "a-third")):
        assert lab.job(at(hour=h)) == ("first try", name, [name])
        lab.claim(at(hour=h), "first try", name, [name], scores=BASE)
    assert lab.job(at(hour=20)) == ("new change", None, [])


def test_on_day_1_every_change_gets_its_first_batch_before_any_second(lab):
    for _ in range(2):
        lab.claim(at(), "baseline", scores=BASE)
    for name, order in (("one", 1), ("two", 2)):
        lab.change(name, order=order)
    lab.result("one", batches=[{"run": "x", "passed": True}])
    assert lab.job(at(hour=8)) == ("first try", "two", ["two"])
    lab.claim(at(hour=8), "first try", "two", ["two"])
    assert lab.job(at(hour=12)) == ("second try", "one", ["one"])
    # from day 2 on, what is half proved comes first
    lab.change("three", order=0)
    lab.claim(at(2), "best", scores=BASE)
    assert lab.job(at(2, 4)) == ("second try", "one", ["one"])


def test_a_lopsided_batch_is_compared_with_nothing(lab):
    """30 Dec 2026: steps come out HARD three times as often as starts, and
    the first run had 42 starts and 25 steps. A batch is half and half as
    long as nothing breaks; one that is not says nothing about a change."""
    lab.change("one", order=1)
    lab.claim(at(), "baseline", scores=(67, 56, 6, 1), mix=(42, 25))
    lab.claim(at(hour=4), "baseline", scores=BASE, mix=(50, 50))
    assert lab.job(at(hour=8)) == ("baseline", None, [])
    lab.claim(at(hour=8), "baseline", scores=BASE, mix=(52, 48))
    assert sprint.pool(lab.state, [])["tries"] == 200
    lab.claim(at(hour=12), "first try", "one", ["one"],
              scores=(80, 60, 20, 1), mix=(60, 20))
    assert sprint.judge(lab.state, at(hour=16)) == {}
    assert lab.job(at(hour=16)) == ("first try", "one", ["one"])
    lab.claim(at(hour=16), "first try", "one", ["one"],
              scores=(80, 60, 20, 1), mix=(41, 39))
    assert len(sprint.judge(lab.state, at(hour=20))["one"]["batches"]) == 1


def test_the_status_says_which_batches_do_not_count(lab):
    lab.claim(at(), "baseline", scores=(67, 56, 6, 1), mix=(42, 25))
    lab.claim(at(hour=4), "baseline", scores=(38, 26, 0, 1), mix=(19, 19))
    text = sprint.status(lab.state, at(hour=8))
    assert "42 starts and 25 steps: not compared" in text
    assert text.count("not compared") == 1


def test_what_learns_from_earlier_batches_waits_for_one(lab):
    lab.change("reasons", order=1, batch={"common_reasons": True})
    lab.change("shown", order=2, batch={"hard_examples": 3})
    lab.change("words", order=3)
    for h in (0, 1):            # both baselines are still being made
        lab.claim(at(hour=h), "baseline")
    assert lab.job(at(hour=2))[1] == "words"
    lab.claim(at(hour=2), "first try", "words", ["words"],
              scores=(100, 70, 0, 0.95))
    assert lab.job(at(hour=3))[1] == "reasons"      # nothing hard to show yet
    lab.claim(at(hour=3), "first try", "reasons", ["reasons"],
              scores=(100, 70, 3, 0.95))
    assert lab.job(at(hour=4))[1] == "shown"


def test_a_baseline_whose_machine_disappeared_is_made_again(lab):
    lab.claim(at(), "baseline")
    lab.claim(at(hour=1), "baseline", scores=BASE)
    assert lab.job(at(hour=6))[0] == "new change"
    assert lab.job(at(hour=8))[0] == "baseline"


def test_later_days_start_with_the_best_version_then_second_batches(lab):
    lab.claim(at(), "baseline", scores=BASE)
    lab.claim(at(), "baseline", scores=BASE)
    lab.change("new", order=1)
    lab.change("good", order=5)
    lab.result("good", batches=[{"run": "x", "passed": True}])
    assert lab.job(at(2)) == ("best", None, [])
    lab.claim(at(2), "best", scores=BASE)
    assert lab.job(at(2, 4)) == ("second try", "good", ["good"])
    lab.claim(at(2, 4), "second try", "good", ["good"])
    assert lab.job(at(2, 8)) == ("first try", "new", ["new"])


def test_a_change_waits_until_its_last_batch_is_judged(lab):
    for _ in range(2):
        lab.claim(at(), "baseline", scores=BASE)
    lab.change("one")
    lab.claim(at(hour=8), "first try", "one", ["one"], scores=BASE)
    assert lab.job(at(hour=13))[0] == "new change"


def test_a_kept_change_is_part_of_everything_after_it(lab):
    lab.claim(at(), "baseline", scores=BASE)
    lab.change("kept")
    lab.change("next")
    lab.result("kept", kept=True, place=1)
    # nothing was made with it alone yet: that comes first
    assert lab.job(at(2)) == ("best", None, ["kept"])
    lab.claim(at(2), "best", version=["kept"], scores=BASE)
    assert lab.job(at(2, 4)) == ("first try", "next", ["kept", "next"])


def test_no_first_try_when_there_is_no_time_for_a_second(lab):
    lab.claim(at(), "baseline", scores=BASE)
    lab.change("late")
    for h in (0, 4, 8):
        lab.claim(at(5, h), "best", scores=BASE)
    assert lab.job(at(5, 12))[0] == "first try"
    lab.claim(at(5, 12), "best", scores=BASE)
    assert lab.job(at(5, 16)) == ("best", None, [])


def test_days_6_and_7_only_make_designs_and_then_it_ends(lab):
    lab.claim(at(), "baseline", scores=BASE)
    lab.change("waiting")
    assert lab.job(at(6)) == ("make", None, [])
    assert lab.job(at(7, 20)) == ("make", None, [])
    assert lab.job(at(8))[0] == "stop"
    assert lab.job(at(30))[0] == "stop"


NOON = datetime(2026, 12, 29, 14, 10, tzinfo=sprint.INDIA)


def test_a_day_is_24_hours_from_the_first_run_not_a_date(lab):
    assert lab.state.day(NOON) == 1
    lab.claim(NOON, "baseline")
    assert lab.state.day(NOON + timedelta(hours=23, minutes=59)) == 1
    assert lab.state.day(NOON + timedelta(hours=24)) == 2
    assert lab.job(NOON + timedelta(days=5, hours=-1))[0] != "make"
    assert lab.job(NOON + timedelta(days=5, hours=1))[0] == "make"
    assert lab.job(NOON + timedelta(days=7, minutes=-1))[0] == "make"
    assert lab.job(NOON + timedelta(days=7))[0] == "stop"


def test_the_days_money_runs_over_midnight(lab):
    """Run now at 14:10, then the six timed runs: the cap holds over those
    24 hours, so one of the seven finds nothing left."""
    for h in (0, 2, 6, 10, 14, 18):
        when = NOON + timedelta(hours=h)
        lab.claim(when, "best", scores=BASE, spent=10.5,
                  money=sprint.money_for_a_run(lab.state, when))
    assert {c["date"] for c in lab.state.claims} == {"2026-12-29",
                                                     "2026-12-30"}
    last = NOON + timedelta(hours=22)
    assert sprint.money_for_a_run(lab.state, last) < sprint.LEAST
    assert sprint.money_for_a_run(lab.state, NOON + timedelta(hours=26)) \
        == 10.66


def test_a_first_run_that_broke_before_spending_does_not_start_the_clock(lab):
    run = lab.claim(NOON, "baseline")
    f = lab.root / f"synthlab/claims/{run}.json"
    sprint._write(f, {**sprint._json(f), "ended": "no tools here"})
    lab.claim(NOON + timedelta(hours=20), "baseline")
    assert lab.state.day(NOON + timedelta(hours=30)) == 1
    assert len(lab.state.today(NOON + timedelta(hours=30))) == 2


# --- money -----------------------------------------------------------------

def test_a_day_never_passes_its_cap(lab):
    assert sprint.money_for_a_run(lab.state, at()) == 10.66
    for h in range(0, 24, 4):
        m = sprint.money_for_a_run(lab.state, at(hour=h))
        lab.claim(at(hour=h), money=m)
    assert sum(c["may_spend"] for c in lab.state.claims) <= 64
    assert sprint.money_for_a_run(lab.state, at(hour=21)) < sprint.LEAST
    assert sprint.money_for_a_run(lab.state, at(2)) == 10.66


def test_a_days_seventh_start_makes_no_batch_too_small_to_test_with(
        lab, monkeypatch):
    """Six batches at about $9.90 leave $4: some 30 tries, and a change needs
    60. In the days that only make designs a small batch still makes some."""
    lab.change("waiting")
    for day in (1, 6):
        for h in (0, 1, 5, 9, 13, 17):
            lab.claim(at(day, h), scores=BASE, spent=9.9)
    monkeypatch.setattr(sprint, "_on_the_branch", lambda root: None)
    monkeypatch.setattr(sprint, "_decide_and_push",
                        lambda root, decide: decide()[0])
    monkeypatch.setattr(sprint, "change_problems", lambda *a: [])
    monkeypatch.setattr(sprint, "git", lambda *a, **k: subprocess.run(
        ["echo", "abc"], capture_output=True, text=True))
    got = sprint.start(lab.root, lambda: at(1, 21))
    assert (got["job"], got["run"]) == ("stop", None)
    assert "too little" in got["why"]
    got = sprint.start(lab.root, lambda: at(6, 21))
    assert got["job"] == "make" and 4.5 < got["may_spend"] <= 4.6


def test_the_least_money_for_a_learning_day_pays_for_60_tries():
    tries = sprint.FEWEST_TRIES / 2 * (0.086 + 0.138)
    assert tries + 0.7 + 0.45 < sprint.LEAST_TO_LEARN <= 8


def test_what_a_finished_run_did_not_spend_goes_to_the_later_ones(lab):
    lab.claim(at(), money=10.0, scores=BASE, spent=4.0)
    assert sprint.money_for_a_run(lab.state, at(hour=4)) == 12.0


def test_a_machine_that_disappeared_keeps_its_money_set_aside(lab):
    lab.claim(at(), money=10.0, spent=1.0)
    assert sprint.money_for_a_run(lab.state, at(hour=20)) == 10.8


# --- judging ---------------------------------------------------------------

def two_baselines(lab):
    lab.claim(at(), "baseline", scores=(100, 70, 6, 0.95))
    lab.claim(at(), "baseline", scores=(100, 70, 8, 0.95))


@pytest.mark.parametrize("scores, passed, why", [
    ((100, 70, 12, 0.95), True, None),
    ((100, 70, 11, 0.95), False, "hard share"),
    ((100, 65, 12, 0.95), True, None),
    ((100, 64, 16, 0.95), False, "kept share"),
    ((100, 70, 20, 0.90), True, None),
    ((100, 70, 20, 0.89), False, "variety")])
def test_the_bar(lab, scores, passed, why):
    two_baselines(lab)
    lab.change("c")
    lab.claim(at(hour=8), "first try", "c", ["c"], scores=scores)
    r = sprint.judge(lab.state, at(hour=14))["c"]
    assert r["batches"][0]["passed"] is passed
    # under the bar on HARD alone, the mix may still keep it (31 Dec 2026)
    assert r["kept"] is (None if passed or why == "hard share" else False)
    assert ("waits" in r) is (why == "hard share")
    if why:
        assert why in r["batches"][0]["why_not"][0]


def test_two_batches_over_the_bar_keep_a_change(lab):
    two_baselines(lab)
    lab.change("c")
    for d in (1, 2):
        lab.claim(at(d, 8), "first try", "c", ["c"], scores=(100, 70, 15, 1))
        for n, r in sprint.judge(lab.state, at(d, 14)).items():
            lab.result(n, **r)
        assert lab.state.best() == (["c"] if d == 2 else [])
    # its two batches are what the next change is compared with
    p = sprint.pool(lab.state, ["c"])
    assert (p["tries"], p["hard"]) == (200, 30)


def test_a_batch_is_compared_with_the_version_it_was_built_on(lab):
    two_baselines(lab)
    lab.claim(at(2), "best", version=["a"], scores=(100, 70, 20, 0.95))
    lab.change("a")
    lab.result("a", kept=True, place=1)
    lab.change("b")
    lab.claim(at(2, 4), "first try", "b", ["a", "b"],
              scores=(100, 70, 14, 0.95))
    r = sprint.judge(lab.state, at(2, 10))["b"]
    assert r["kept"] is False
    assert r["batches"][0]["compared_with"]["hard_share"] == 0.2


@pytest.mark.parametrize("scores, passed", [
    ((100, 65, 16, 0.90), True), ((100, 64, 16, 0.90), False),
    ((100, 65, 16, 0.89), False)])
def test_small_drops_do_not_add_up_over_kept_changes(lab, scores, passed):
    """Kept share and variety are held against the starting setup (70% and
    95%), however low the changes kept since have already gone."""
    two_baselines(lab)
    lab.change("a")
    lab.result("a", kept=True, place=1)
    lab.claim(at(2), "best", version=["a"], scores=(100, 66, 11, 0.91))
    lab.change("b")
    lab.claim(at(2, 4), "first try", "b", ["a", "b"], scores=scores)
    b = sprint.judge(lab.state, at(2, 10))["b"]["batches"][0]
    assert b["passed"] is passed, b["why_not"]
    assert b["compared_with"]["hard_share"] == 0.11
    assert b["starting_setup"]["kept_share"] == 0.7


def test_nothing_is_judged_while_a_baseline_is_still_being_made(lab):
    lab.claim(at(), "baseline", scores=BASE)
    lab.claim(at(hour=4), "baseline")
    lab.change("c")
    lab.claim(at(hour=5), "first try", "c", ["c"], scores=(100, 70, 20, 1))
    assert sprint.judge(lab.state, at(hour=9)) == {}
    assert "c" in sprint.judge(lab.state, at(hour=12))


def test_a_small_batch_is_not_a_test_of_anything(lab):
    two_baselines(lab)
    lab.change("c")
    lab.claim(at(hour=8), "first try", "c", ["c"], scores=(20, 15, 9, 1))
    assert sprint.judge(lab.state, at(hour=14)) == {}
    assert lab.job(at(hour=16)) == ("first try", "c", ["c"])


def two_that_say_nothing(lab, name, first=8):
    """One batch too small to judge, and one far from half and half."""
    return [lab.claim(at(1, first), "first try", name, [name],
                      scores=(20, 15, 9, 1), mix=(10, 10)),
            lab.claim(at(1, first + 4), "first try", name, [name],
                      scores=(80, 60, 20, 1), mix=(60, 20))]


def test_a_change_is_set_aside_after_two_batches_that_cannot_be_judged(lab):
    """Rishab, 30 Dec 2026: else it is tried again and again, at about $10
    each time, and no other change gets its turn."""
    two_baselines(lab)
    lab.change("c", order=1)
    lab.change("d", order=2)
    runs = two_that_say_nothing(lab, "c")
    assert lab.job(at(hour=16)) == ("first try", "d", ["d"])
    r = sprint.judge(lab.state, at(hour=16))["c"]
    assert r["kept"] is False and r["aside"] == runs and r["batches"] == []
    lab.result("c", **r)
    assert sprint.judge(lab.state, at(hour=20)) == {}
    assert lab.state.best() == []
    text = sprint.status(lab.state, at(hour=20))
    assert f"change c: set aside: no batch to judge from {runs[0]}, " \
           f"{runs[1]}" in text
    assert "20 tries: too few to judge" in text


def test_runs_that_spent_money_and_gave_no_batch_count_too(lab):
    """No design was kept, or the machine went: the money is gone as well."""
    two_baselines(lab)
    lab.change("c")

    def ended(hour, spent):
        run = lab.claim(at(1, hour), "first try", "c", ["c"], spent=spent)
        path = lab.root / f"synthlab/claims/{run}.json"
        sprint._write(path, {**sprint._json(path), "ended": "it broke"})
        return run
    ended(8, None)                          # broke before it asked anything
    ended(9, None)
    first = ended(10, 9.0)
    assert lab.job(at(hour=11)) == ("first try", "c", ["c"])
    gone = lab.claim(at(hour=11), "first try", "c", ["c"], spent=4.0)
    assert sprint.judge(lab.state, at(hour=12)) == {}       # still running
    assert sprint.judge(lab.state, at(hour=19))["c"]["aside"] == [first, gone]
    assert lab.job(at(hour=19))[1] is None


def test_a_change_that_cleared_the_bar_once_is_set_aside_as_well(lab):
    two_baselines(lab)
    lab.change("c")
    good = lab.claim(at(hour=6), "first try", "c", ["c"],
                     scores=(100, 70, 20, 1))
    lab.result("c", **sprint.judge(lab.state, at(hour=7))["c"])
    two_that_say_nothing(lab, "c")
    r = sprint.judge(lab.state, at(hour=20))["c"]
    assert r["kept"] is False and [b["run"] for b in r["batches"]] == [good]


def test_a_change_that_cleared_the_bar_twice_is_not_set_aside(lab):
    two_baselines(lab)
    lab.change("c")
    two_that_say_nothing(lab, "c", first=2)
    for h in (8, 12):
        lab.claim(at(1, h), "first try", "c", ["c"], scores=(100, 70, 20, 1))
    r = sprint.judge(lab.state, at(hour=20))["c"]
    assert r["kept"] is True and "aside" not in r


# --- batches cut short by the old scripts (31 Dec 2026) ----------------------
# Until then a run began its second half only if a whole one still fitted, so
# batches ended at 42 tries. They say nothing against the change they tested.

def cut_short(lab, name, first=8, n=2):
    return [lab.claim(at(1, first + 2 * i), "first try", name, [name],
                      scores=(42, 23, 12, 1), mix=(21, 21), old=True)
            for i in range(n)]


def test_batches_cut_short_by_the_old_scripts_set_no_change_aside(lab):
    two_baselines(lab)
    lab.change("c", order=1)
    cut_short(lab, "c", n=3)
    assert sprint.judge(lab.state, at(hour=16)) == {}
    assert lab.job(at(hour=16)) == ("first try", "c", ["c"])


def test_a_change_set_aside_for_such_batches_goes_back_in_line(lab):
    two_baselines(lab)
    lab.change("c", order=1)
    lab.change("d", order=2)
    runs = cut_short(lab, "c")
    lab.result("c", kept=False, batches=[], aside=runs, judged="x")
    assert lab.job(at(hour=16)) == ("first try", "c", ["c"])
    assert "change c: back in line" in sprint.status(lab.state, at(hour=16))
    r = sprint.judge(lab.state, at(hour=16))["c"]       # puts the file right
    assert r["kept"] is None and "aside" not in r
    lab.result("c", **r)
    assert sprint.judge(lab.state, at(hour=17)) == {}
    assert lab.job(at(hour=17)) == ("first try", "c", ["c"])


def test_back_in_line_it_keeps_the_batch_it_cleared(lab):
    two_baselines(lab)
    lab.change("c")
    good = lab.claim(at(hour=5), "first try", "c", ["c"],
                     scores=(100, 70, 20, 1))
    batches = sprint.judge(lab.state, at(hour=6))["c"]["batches"]
    lab.result("c", kept=False, batches=batches, aside=cut_short(lab, "c"))
    assert lab.job(at(hour=16)) == ("second try", "c", ["c"])
    r = sprint.judge(lab.state, at(hour=16))["c"]
    assert [b["run"] for b in r["batches"]] == [good] and r["kept"] is None


def test_two_batches_of_the_new_scripts_still_set_it_aside(lab):
    two_baselines(lab)
    lab.change("c")
    lab.result("c", kept=False, batches=[], aside=cut_short(lab, "c", 5))
    new = two_that_say_nothing(lab, "c", first=10)
    assert sprint.judge(lab.state, at(hour=18))["c"]["aside"] == new
    assert lab.job(at(hour=18))[1] is None


def test_a_change_that_failed_the_bar_does_not_come_back(lab):
    two_baselines(lab)
    lab.change("c")
    lab.claim(at(hour=5), "first try", "c", ["c"], scores=(100, 70, 7, 1))
    lab.result("c", **sprint.judge(lab.state, at(hour=6))["c"])
    cut_short(lab, "c")
    assert sprint.judge(lab.state, at(hour=16)) == {}
    assert lab.job(at(hour=16))[1] is None


def test_git_is_used_by_one_thread_at_a_time(lab, monkeypatch):
    """The spend log and an earlier run's second check are saved beside the
    making, each from a thread of its own."""
    inside, most = [], []
    monkeypatch.setattr(sprint, "_only_in_the_lab", lambda root: None)

    def commit(*a):
        inside.append(1)
        most.append(len(inside))
        time.sleep(0.02)
        inside.pop()
        return False
    monkeypatch.setattr(sprint, "_commit", commit)
    monkeypatch.setattr(sprint, "_push", lambda root: True)
    with ThreadPoolExecutor(4) as ex:
        list(ex.map(lambda i: sprint.save(lab.root, ["x"], "w"), range(4)))
    assert most == [1] * 4


def test_a_change_to_the_assume_ban_waits_for_rishab(lab):
    two_baselines(lab)
    lab.change("lift", batch=None, initiator={"rewords": [
        {"in": "SYSTEM_PROMPT", "old": "Never write `assume`.", "new": ""}]})
    for h in (8, 12):
        lab.claim(at(1, h), "first try", "lift", ["lift"],
                  scores=(100, 70, 20, 1))
    r = sprint.judge(lab.state, at(hour=20))["lift"]
    assert r["kept"] is None and "Rishab" in r["waits"]
    ok = lab.root / sprint.APPROVED
    ok.parent.mkdir(parents=True)
    ok.write_text("lift\n")
    assert not sprint.needs_ok(lab.root, "lift", lab.state.changes["lift"])


# --- several machines, one branch ------------------------------------------

def sh(cwd, *cmd):
    subprocess.run(cmd, cwd=cwd, check=True, capture_output=True)


@pytest.fixture(params=["everything", "only the newest commit of main"])
def github(request, tmp_path, monkeypatch):
    """A GitHub of our own with a main branch, and machines cloned from it.
    A cloud machine may get a copy that knows of no branch but main."""
    how = ["--depth", "1"] if request.param.startswith("only") else []
    monkeypatch.setenv("SYNTH_LAB", "1")
    # a cloud machine has none of the laptop's git settings (fetch.prune)
    monkeypatch.setenv("GIT_CONFIG_GLOBAL", os.devnull)
    monkeypatch.setattr(sprint, "change_problems", lambda *a: [])
    hub, seed = tmp_path / "hub.git", tmp_path / "seed"
    sh(tmp_path, "git", "init", "-q", "--bare", "-b", "main", str(hub))
    sh(tmp_path, "git", "init", "-q", "-b", "main", str(seed))
    lab = Lab(seed)
    for i in range(6):
        lab.change(f"idea{i}", order=i)
    (seed / ".gitignore").write_text("runs/\n")
    (seed / "synthlab/NOTES.md").write_text("notes\n")
    (seed / ".gitattributes").write_text("synthlab/NOTES.md merge=union\n")
    sh(seed, "git", "add", "-A")
    sh(seed, "git", "-c", "user.name=t", "-c", "user.email=t@t", "commit",
       "-qm", "setup")
    sh(seed, "git", "push", "-q", str(hub), "main")

    def machine(name):
        sh(tmp_path, "git", "clone", "-q", *how, f"file://{hub}", name)
        sh(tmp_path / name, "git", "config", "user.name", name)
        sh(tmp_path / name, "git", "config", "user.email", f"{name}@t")
        return tmp_path / name
    machine.hub = hub
    return machine


def test_runs_started_at_the_same_moment_take_different_jobs(
        github, monkeypatch):
    # cloud machines all commit under one name: two claims made in the same
    # second would be one and the same commit, which GitHub takes from both
    for who in ("AUTHOR", "COMMITTER"):
        monkeypatch.setenv(f"GIT_{who}_NAME", "Claude")
        monkeypatch.setenv(f"GIT_{who}_EMAIL", "c@c")
        monkeypatch.setenv(f"GIT_{who}_DATE", "2027-01-01T00:00:00Z")
    push, one_by_one = sprint._push, threading.Lock()

    def push_in_turn(root):
        with one_by_one:
            return push(root)
    monkeypatch.setattr(sprint, "_push", push_in_turn)
    places = [github(f"m{i}") for i in range(5)]
    all_looked, seen = threading.Barrier(5), set()

    def clock():            # nobody decides before everyone has looked
        if threading.get_ident() not in seen:
            seen.add(threading.get_ident())
            all_looked.wait(30)
        return at(hour=0)
    with ThreadPoolExecutor(5) as ex:
        got = list(ex.map(lambda p: sprint.start(p, clock), places))
    assert len({c["run"] for c in got}) == 5
    assert sorted((c["job"], c["change"] or "") for c in got) == [
        ("baseline", ""), ("baseline", ""), ("first try", "idea0"),
        ("first try", "idea1"), ("first try", "idea2")]
    assert sum(c["may_spend"] for c in got) <= sprint.DAY_CAP


def test_a_run_started_again_goes_on_with_its_job(github):
    m = github("m")
    assert sprint.start(m, lambda: at()) == sprint.start(m, lambda: at(3))


def test_two_runs_can_save_at_the_same_time(github):
    places = [github(f"m{i}") for i in range(3)]
    for p in places:
        sprint.start(p, lambda: at())
    for p in places:
        run = sprint.current(p)["run"]
        with open(p / "synthlab/NOTES.md", "a") as fh:
            fh.write(f"\n## {run}\nwhat happened\n")
        sprint._write(p / f"synthlab/batches/{run}/scores.json", {"tries": 1})
    with ThreadPoolExecutor(3) as ex:
        list(ex.map(lambda p: sprint.save(p, ["synthlab"], "saved"), places))
    last = github("reader")
    sprint._on_the_branch(last)
    notes = (last / "synthlab/NOTES.md").read_text()
    assert all(sprint.current(p)["run"] in notes for p in places)
    assert len(list(last.glob("synthlab/batches/*/scores.json"))) == 3


def test_a_new_machine_goes_on_from_the_branch_after_main_moved_on(github):
    first = sprint.start(github("m"), lambda: at())["run"]
    seed = github.hub.parent / "seed"
    (seed / "new.txt").write_text("new on main\n")
    sh(seed, "git", "add", "-A")
    sh(seed, "git", "-c", "user.name=t", "-c", "user.email=t@t", "commit",
       "-qm", "later")
    sh(seed, "git", "push", "-q", str(github.hub), "main")
    later = github("later")
    second = sprint.start(later, lambda: at(hour=4))["run"]
    assert [int(r.rsplit("_run", 1)[1]) for r in (first, second)] == [4, 5]
    assert len(sprint.State(later).claims) == 2


# --- the 7 days start again (30 Dec 2026) ----------------------------------

def old_branch(github):
    """The branch of the first three runs, as GitHub has it."""
    m = github("old")
    sh(m, "git", "switch", "-q", "-c", sprint.BRANCH)
    lab = Lab(m)
    for hour in (5, 8, 12):
        lab.claim(at(hour=hour))
    sh(m, "git", "add", "-A")
    sh(m, "git", "commit", "-qm", "the first three runs")
    sh(m, "git", "push", "-q", "origin", f"HEAD:refs/heads/{sprint.BRANCH}")


def test_nothing_starts_while_the_first_runs_still_have_the_branch(github):
    old_branch(github)
    m = github("m")
    for _ in range(2):      # nor on a second try: it never goes to the branch,
        with pytest.raises(sprint.NotHere, match="renamed"):   # whose scripts
            sprint.start(m, lambda: at(hour=20))               # are the old ones
    assert sprint.git(m, "branch", "--show-current").stdout.strip() == "main"
    assert sprint.current(m) is None


def test_once_it_is_renamed_the_7_days_start_again_from_main(github):
    old_branch(github)
    m = github("m")         # this machine's copy still knows the old branch
    sh(github.hub, "git", "branch", "-m", sprint.BRANCH,
       "synthlab-first-three-runs")
    now = at(hour=22)
    c = sprint.start(m, lambda: now)
    assert (c["run"], c["job"], c["day"], c["may_spend"]) == (
        "2026-12-30_run4", "baseline", 1, 10.66)
    assert [x["run"] for x in sprint.State(m).claims] == [c["run"]]
    # the next day's runs count from 1, as ever
    later = sprint.start(github("later"), lambda: at(2))
    assert (later["run"], later["day"]) == ("2026-12-31_run1", 1)
    assert sprint.git(m, "ls-remote", "origin",
                      "refs/heads/synthlab-first-three-runs").stdout


def test_a_change_that_no_longer_fits_is_dropped_and_the_next_taken(
        github, monkeypatch):
    monkeypatch.setattr(sprint, "change_problems", lambda root, n, v:
                        ["the words are gone"] if n == "idea0" else [])
    a, b, c = (github(x) for x in "abc")
    sprint.start(a, lambda: at())
    sprint.start(b, lambda: at())
    assert sprint.start(c, lambda: at())["change"] == "idea1"
    assert sprint.State(c).results["idea0"]["cannot"] == ["the words are gone"]


def test_a_run_with_a_new_change_tests_it_itself(github, monkeypatch):
    monkeypatch.setattr(sprint, "next_job", lambda s, n: sprint._job(
        "new change", [], "none waiting"))
    m = github("m")
    sprint.start(m, lambda: at())
    Lab(m).change("mine")
    claim = sprint.take("mine", m)
    assert (claim["change"], claim["version"]) == ("mine", ["mine"])
    other = github("other")
    sprint.start(other, lambda: at(hour=1))
    assert "mine" in sprint.State(other).changes


def test_a_job_given_up_is_free_again_and_its_money_too(github):
    m = github("m")
    c = sprint.start(m, lambda: at())
    sprint.end("the tools are not here", m)
    state = sprint.State(m)
    assert state.spent(state.claims[0]) == 0 and c["may_spend"] == 10.66
    assert sprint.next_job(state, at(hour=1))["job"] == "baseline"


def test_nothing_is_pushed_from_anywhere_but_the_lab(github, monkeypatch):
    m = github("m")
    monkeypatch.delenv("SYNTH_LAB")
    with pytest.raises(SystemExit, match="SYNTH_LAB=1"):
        sprint.start(m, lambda: at())
    monkeypatch.setenv("SYNTH_LAB", "1")
    with pytest.raises(SystemExit, match="not on synthlab-sprint"):
        sprint.save(m, ["synthlab"], "x")


def pushed(github):
    """Every commit the lab pushed, as git stores it."""
    names = subprocess.run(
        ["git", "rev-list", "main..synthlab-sprint"], cwd=github.hub,
        check=True, capture_output=True, text=True).stdout.split()
    return [subprocess.run(["git", "cat-file", "-p", n], cwd=github.hub,
                           check=True, capture_output=True, text=True).stdout
            for n in names]


def signs_as_claude(tmp_path, monkeypatch, place):
    """A cloud machine: it commits as Claude, and signs what it commits."""
    gpg = tmp_path / "gpg.sh"
    gpg.write_text("#!/bin/sh\ncat >/dev/null\n"
                   "printf '\\n[GNUPG:] SIG_CREATED x\\n' >&2\n"
                   "echo '-----BEGIN PGP SIGNATURE-----'\n"
                   "echo '-----END PGP SIGNATURE-----'\n")
    gpg.chmod(0o755)
    for who in ("AUTHOR", "COMMITTER"):
        monkeypatch.setenv(f"GIT_{who}_NAME", "Claude")
        monkeypatch.setenv(f"GIT_{who}_EMAIL", "noreply@anthropic.com")
    for k, v in {"user.name": "Claude", "user.email": "noreply@anthropic.com",
                 "commit.gpgsign": "true", "gpg.program": str(gpg)}.items():
        sh(place, "git", "config", k, v)


def test_no_pushed_commit_shows_which_machine_made_it(
        github, tmp_path, monkeypatch):
    a, b = github("a"), github("b")
    for m in (a, b):
        signs_as_claude(tmp_path, monkeypatch, m)
        sprint.start(m, lambda: at())
    for m in (a, b):            # b is behind by then, so its commit is redone
        run = sprint.current(m)["run"]
        sprint._write(m / f"synthlab/batches/{run}/scores.json", {"tries": 1})
        sprint.save(m, ["synthlab"], f"{run}: saved")
    got = pushed(github)
    assert len(got) == 4
    for commit in got:
        head = commit.split("\n\n")[0].splitlines()
        assert [x.rsplit(" ", 2)[0] for x in head if x[:2] in ("au", "co")] \
            == [f"{who} synthlab run <synthlab@localhost>"
                for who in ("author", "committer")]
        assert "gpgsig" not in commit


def test_a_commit_made_by_hand_in_the_lab_has_the_same_name(
        github, tmp_path, monkeypatch):
    m = github("m")
    signs_as_claude(tmp_path, monkeypatch, m)
    sprint.start(m, lambda: at())
    for who in ("AUTHOR", "COMMITTER"):
        monkeypatch.delenv(f"GIT_{who}_NAME")
        monkeypatch.delenv(f"GIT_{who}_EMAIL")
    sh(m, "git", "commit", "-q", "--allow-empty", "-m", "by hand")
    last = subprocess.run(["git", "cat-file", "-p", "HEAD"], cwd=m,
                          capture_output=True, text=True).stdout
    assert last.count("synthlab run <synthlab@localhost>") == 2
    assert "gpgsig" not in last


def test_a_message_keeps_its_first_line_and_names_no_tool(github):
    m = github("m")
    sprint.start(m, lambda: at())
    sprint._write(m / "synthlab/batches/x/scores.json", {})
    sprint.save(m, ["synthlab"], "notes by Claude Code (Opus 5.6)\n\n"
                "Co-Authored-By: Claude Opus 5.6 <noreply@anthropic.com>\n"
                "Claude-Session: https://claude.ai/code/session_1")
    assert pushed(github)[0].split("\n\n", 1)[1] == \
        "notes by the run (the run)\n"


def test_saved_notes_and_changes_name_no_tool(github):
    m = github("m")
    sprint.start(m, lambda: at())
    (m / "synthlab/NOTES.md").write_text(
        "notes\n- Next: Claude Opus 5.6 should retry, says Anthropic's page\n")
    Lab(m).change("mine", why="Claude saw 9 of 37")
    sprint.save(m, ["synthlab"], "notes")
    assert (m / "synthlab/NOTES.md").read_text() == \
        "notes\n- Next: the run should retry, says the run's page\n"
    text = (m / "synthlab/changes/mine/change.json").read_text()
    assert json.loads(text)["why"] == "the run saw 9 of 37"
    assert not sprint.git(m, "status", "--porcelain").stdout


def test_a_reason_to_give_up_names_no_tool(github):
    m = github("m")
    sprint.start(m, lambda: at())
    sprint.end("Claude could not find the tools", m)
    assert "laude" not in pushed(github)[0]
    assert "laude" not in "".join(
        p.read_text() for p in m.glob("synthlab/claims/*.json"))


def test_a_new_machine_is_asked_what_its_commits_show(tmp_path, monkeypatch):
    """The free test asks this before anything is pushed for real."""
    for who in ("AUTHOR", "COMMITTER"):
        monkeypatch.setenv(f"GIT_{who}_NAME", "Claude")
    assert sprint.commit_shows()[1]
    adds = tmp_path / "hooks/commit-msg"        # a machine that adds a line
    adds.parent.mkdir()
    adds.write_text("#!/bin/sh\necho 'Session: x' >> \"$1\"\n")
    adds.chmod(0o755)
    (tmp_path / "config").write_text(f"[core]\nhooksPath = {adds.parent}\n")
    monkeypatch.setenv("GIT_CONFIG_GLOBAL", str(tmp_path / "config"))
    commit, clean = sprint.commit_shows()
    assert "Session: x" in commit and not clean


# --- changes ---------------------------------------------------------------

def write(root, name, change, **files):
    sprint._write(root / f"synthlab/changes/{name}/change.json", change)
    for f, text in files.items():
        (root / f"synthlab/changes/{name}/{f}").write_text(text)


def test_changes_are_put_together_in_the_order_they_were_kept(tmp_path):
    write(tmp_path, "a", {"what": "a", "why": "a",
                          "initiator": {"extra": "First. "},
                          "extender": {"settings": {
                              "MOVE_WEIGHTS": {"PEER": 1}}}})
    write(tmp_path, "b", {"what": "b", "why": "b", "batch": {
        "hard_examples": 3}, "initiator": {"extra": "Second."},
        "extender": {"settings": {"MOVE_WEIGHTS": {"STORAGE": 9},
                                  "MULTIPLIER_RATE": 0.5}}})
    ask, batch = sprint.together(tmp_path, ["a", "b"])
    assert ask == {"initiator": {"extra": "First.\n\nSecond."},
                   "extender": {"settings": {
                       "DISTRACTOR_RATE": 0,
                       "MOVE_WEIGHTS": {"PEER": 1, "STORAGE": 9},
                       "MULTIPLIER_RATE": 0.5}}}
    assert batch == {"hard_examples": 3}


_DRAWS = """
import collections, json, random, sys
sys.path[:0] = ["extender", "."]
import batch
row = {"id": "g0_001", "generation": 0, "verilog": "module fifo;",
       "top_module": "fifo", "invariants": ["a == b"], "property": "a",
       "construct": "x", "metrics": {}}
rng = random.Random(5)
got = [batch.sample_task(rng, row, [row]) for _ in range(3000)]
print(json.dumps(collections.Counter(t["move"] or t["ext_type"]
                                     for t in got)))
"""


def steps_drawn(tmp_path, version):
    """The share of each kind among 3,000 steps the extender would take."""
    ask, _ = sprint.together(ROOT, version)
    (tmp_path / "asking.json").write_text(json.dumps(ask))
    r = subprocess.run(
        [sys.executable, "-c", _DRAWS], cwd=ROOT, capture_output=True,
        text=True, env={**__import__("os").environ,
                        "SYNTH_ASKING": str(tmp_path / "asking.json")})
    assert r.returncode == 0, r.stderr[-800:]
    return {k: n / 3000 for k, n in json.loads(r.stdout).items()}


def test_no_step_of_the_sprint_adds_logic_the_property_does_not_need(
        tmp_path):
    """30 Dec, Rishab: off before the baselines. Rule 4 never counts such a
    design, and none of the pilot's 21 was HARD."""
    assert sprint.together(ROOT, []) == (
        {"extender": {"settings": {"DISTRACTOR_RATE": 0}}}, {})
    drawn = steps_drawn(tmp_path, [])
    assert "distractor" not in drawn
    assert 0.33 < drawn["STORAGE"] < 0.42


def test_no_change_in_line_asks_for_more_steps_that_add_a_memory(tmp_path):
    """31 Dec 2026, Rishab: memory designs are to be 30 to 40% of the HARD
    ones, so add-a-memory-more-often left the line before its first try."""
    names = [p.parent.name for p in
             ROOT.glob("synthlab/changes/[!z]*/change.json")]
    assert "add-a-memory-more-often" not in names
    usual = steps_drawn(tmp_path, [])["STORAGE"]
    for name in names:
        if (sprint._json(ROOT / f"synthlab/changes/{name}/change.json").get(
                "extender") or {}).get("settings"):
            assert steps_drawn(tmp_path, [name])["STORAGE"] < usual + 0.03


def test_the_changes_rishab_chose_are_in_line_in_his_order():
    """On 31 Dec one more went to the front, and the plain
    tell-common-reasons behind everything, also what the runs write."""
    all_ = {p.parent.name: sprint._json(p)
            for p in ROOT.glob("synthlab/changes/[!z]*/change.json")}
    line = sorted(all_, key=lambda n: all_[n].get("order", 10))
    chosen = [n for n in line if all_[n].get("by") == "Rishab"]
    first = ["common-reasons-and-quick-proofs",
             "quick-proofs-for-the-starts-only", "show-hard-designs",
             "ask-for-bigger-designs"]
    assert line[:4] == chosen[:4] == first
    assert line[-1] == chosen[-1] == "tell-common-reasons"


def test_the_quick_proofs_change_is_the_plain_one_and_words_for_both():
    """It must do all that tell-common-reasons does, and reach both programs."""
    name = "common-reasons-and-quick-proofs"
    assert sprint.change_problems(ROOT, name, []) == []
    ask, batch = sprint.together(ROOT, [name])
    assert batch == sprint.together(ROOT, ["tell-common-reasons"])[1]
    assert ask["extender"]["settings"] == sprint.STARTING_SETUP
    for program in ("initiator", "extender"):
        assert set(ask[program]) <= {"extra", "settings"}
        assert "proof must also finish quickly" in ask[program]["extra"]
    assert not sprint.asking.touches_assume(ask)


@pytest.mark.parametrize("change, why", [
    ({"why": "y", "batch": {"common_reasons": True}}, "needs what"),
    ({"what": "w", "why": "y"}, "changes nothing"),
    ({"what": "w", "why": "y", "batch": {"mode": "fast"}}, "cannot be 'fast'"),
    ({"what": "w", "why": "y", "batch": {"tries": 500}}, "setting tries"),
    ({"what": "w", "why": "y", "patch": "x"}, "does not know patch"),
    ({"what": "w", "why": "y", "initiator": {"rewords": [
        {"in": "SYSTEM_PROMPT", "old": "not there", "new": ""}]}},
     "cannot be applied: .*not there"),
    ({"what": "w", "why": "y", "initiator": {"settings": {"MAX_TOKENS": 1}}},
     None),
])
def test_a_change_that_cannot_be_tested_is_refused(change, why):
    name = f"zz-only-for-a-test-{os.getpid()}"
    folder = ROOT / "synthlab/changes" / name
    try:
        write(ROOT, name, change)
        got = sprint.change_problems(ROOT, name, [])
        assert got if why is None else __import__("re").search(why, got[0])
    finally:
        for f in folder.glob("*"):
            f.unlink()
        folder.rmdir()
