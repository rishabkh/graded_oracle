"""The sprint's keep rule since 1 Jan 2027 (synthlab/done/sprint.py): a large
gain in HARD allows a larger loss of kept designs, Rishab's own decisions stand
over the rule, and a change can be tried in place of one that was kept."""
import json
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
sys.path[:0] = [str(ROOT / "synthlab" / "done"), str(ROOT / "tests")]
import gate                                                      # noqa: E402
import make_batch                                                # noqa: E402
import sprint                                                    # noqa: E402
from test_synthlab_sprint import Lab, at                         # noqa: E402

QUICK = "common-reasons-and-quick-proofs"
STARTS = "quick-proofs-for-the-starts-only"


@pytest.fixture
def lab(tmp_path):
    return Lab(tmp_path)


def baselines(lab, kept=70, hard=7):
    for _ in range(2):
        lab.claim(at(), "baseline", scores=(100, kept, hard, 1))


def tried(lab, day, kept, hard, name="c", version=None, tries=100):
    return lab.claim(at(day, 8), "first try", name, version or [name],
                     scores=(tries, kept, hard, 1))


def judged(lab, when, name="c"):
    got = sprint.judge(lab.state, when)
    if name in got:
        lab.result(name, **got[name])
        assert sprint.judge(lab.state, when) == {}      # settled once
    return lab.state.results[name]


def decide(lab, **more):
    sprint._write(lab.root / sprint.DECIDED, more)


def gate_says(lab, when):
    return gate.rule_problems(lab.state, lab.state.claims[-1], when)


# --- the kept share --------------------------------------------------------

@pytest.mark.parametrize("first, second, kept, why", [
    ((62, 20), (62, 20), True, None),       # 8 points under, HARD 13 up
    ((58, 20), (64, 20), True, None),       # 12 and 6 under: 9 together
    ((58, 20), (60, 20), False, "more than 10 points under"),
    ((62, 20), (70, 12), True, None),       # 4 under together
    ((60, 20), (66, 12), False, "more than 5 points under")])   # HARD 9 up
def test_a_large_gain_in_hard_allows_a_larger_loss_of_kept_designs(
        lab, first, second, kept, why):
    """Rishab, 1 Jan 2027: up to 10 points if HARD rises by at least 10, on
    both batches together."""
    lab.change("c")
    baselines(lab)
    tried(lab, 1, *first)
    r = judged(lab, at(1, 14))
    assert r["kept"] is None and r["batches"][0]["passed"]
    tried(lab, 2, *second)
    r = judged(lab, at(2, 14))
    assert r["kept"] is kept
    if why:
        assert why in r["why_not_together"][0]
        assert why in sprint.status(lab.state, at(2, 15))
    assert gate_says(lab, at(2, 14)) == []


def test_without_a_large_gain_five_points_stay_the_limit(lab):
    lab.change("c")
    baselines(lab)
    tried(lab, 1, 64, 16)                   # HARD 9 up, kept 6 under
    assert judged(lab, at(1, 14))["kept"] is False


def test_the_change_this_rule_was_made_for_is_kept_by_it(lab):
    """common-reasons-and-quick-proofs, by the real numbers. Its second batch
    alone is 10.8 points under, so a limit of 10 for each batch would have
    dropped it just the same."""
    lab.change("c")
    for scores in ((74, 49, 11, 1), (42, 33, 9, 1)):
        lab.claim(at(), "baseline", scores=scores)
    tried(lab, 1, 60, 32, tries=84)
    judged(lab, at(1, 14))
    lab.claim(at(2), "best", scores=(60, 47, 4, 1))
    tried(lab, 2, 40, 22, tries=64)
    assert judged(lab, at(2, 14))["kept"] is True


def test_a_later_change_that_loses_no_designs_is_not_dropped_for_it(lab):
    """What the best version has lost already is no fault of the next change;
    but all losses together stay within 10 points."""
    baselines(lab)
    lab.change("a")
    lab.result("a", kept=True, place=1)
    lab.claim(at(2), "best", version=["a"], scores=(100, 62, 25, 1))
    lab.change("c")
    tried(lab, 2, 62, 32, version=["a", "c"])
    assert judged(lab, at(2, 14))["batches"][0]["passed"]
    tried(lab, 3, 56, 32, version=["a", "c"])       # 59 together: 11 under
    assert judged(lab, at(3, 14))["kept"] is False


def test_a_change_the_old_rule_dropped_for_this_goes_back_in_line(lab):
    lab.change("c")
    baselines(lab)
    tried(lab, 1, 62, 20)
    r = sprint.judge(lab.state, at(1, 14))["c"]
    r["batches"][0].update(passed=False, why_not=["kept share 62.0%"])
    lab.result("c", **{**r, "kept": False})
    assert lab.state.results["c"]["kept"] is None
    r = judged(lab, at(1, 15))
    assert r["batches"][0]["passed"] and r["kept"] is None
    assert gate_says(lab, at(1, 15)) == []


# --- what Rishab decided ---------------------------------------------------

def dropped(lab):
    """A change the rule dropped after two batches."""
    lab.change("c")
    baselines(lab)
    tried(lab, 1, 58, 20)
    judged(lab, at(1, 14))
    tried(lab, 2, 58, 20)
    assert judged(lab, at(2, 14))["kept"] is False


def test_a_change_rishab_puts_back_is_the_best_version(lab):
    dropped(lab)
    assert gate_says(lab, at(2, 14)) == [] and lab.state.best() == []
    decide(lab, kept={"c": {"on": "2027-01-01", "why": "HARD doubled"}})
    assert lab.state.best() == ["c"]
    r = judged(lab, at(2, 15))              # puts the file right
    assert r["kept"] is True and r["place"] == 1
    assert "Rishab" in sprint.verdict(r) and "2027-01-01" in sprint.verdict(r)
    assert gate_says(lab, at(2, 16)) == []
    lab.change("next", order=1)
    lab.claim(at(3), "best", version=["c"], scores=(100, 60, 20, 1))
    assert lab.job(at(3, 4)) == ("first try", "next", ["c", "next"])


def test_it_keeps_its_place_when_others_are_kept_after_it(lab):
    dropped(lab)
    lab.change("later")
    decide(lab, kept={"c": {"on": "2027-01-01", "why": "HARD doubled"}})
    judged(lab, at(2, 15))
    lab.result("later", kept=True, place=2)
    assert lab.state.best() == ["c", "later"]


def test_a_change_on_hold_gets_no_turn_until_rishab_lets_it_go(lab):
    for n, name in enumerate(("one", "two")):
        lab.change(name, order=n)
    baselines(lab)
    decide(lab, held={"one": {"on": "2027-01-01", "why": "the mix"}})
    assert lab.job(at(hour=8))[1] == "two"
    text = sprint.status(lab.state, at(hour=8))
    assert "change one: on hold (Rishab, 2027-01-01): the mix" in text
    decide(lab)
    assert lab.job(at(hour=8))[1] == "one"


def test_a_change_on_hold_gets_no_second_batch_either(lab):
    lab.change("c")
    baselines(lab)
    tried(lab, 1, 70, 20)
    judged(lab, at(1, 14))
    lab.claim(at(2), "best", scores=(100, 70, 7, 1))
    assert lab.job(at(2, 4))[1] == "c"
    decide(lab, held={"c": {"on": "2027-01-01", "why": "the mix"}})
    assert lab.job(at(2, 4)) == ("new change", None, [])


def test_what_the_best_version_does_already_gets_no_turn(lab):
    lab.change("both", batch={"common_reasons": True},
               initiator={"extra": "Be quick."})
    lab.change("plain", batch={"common_reasons": True}, initiator={})
    baselines(lab)
    lab.claim(at(hour=8), "first try", "both", ["both"],
              scores=(100, 70, 20, 1))
    assert lab.job(at(hour=9))[1] == "plain"
    lab.result("both", kept=True, place=1)
    assert lab.job(at(hour=9)) == ("new change", None, ["both"])


def test_status_says_so_even_when_it_has_results(lab):
    """As with the plain tell-common-reasons, whose batches were cut short."""
    lab.change("old", initiator={"extra": "x"}, batch={"common_reasons": True})
    lab.result("old", kept=True, place=1)
    lab.change("plain", batch={"common_reasons": True}, initiator={})
    lab.result("plain", kept=None, back_in_line=["r"])
    line = next(x for x in sprint.status(lab.state, at(3)).splitlines()
                if "change plain" in x)
    assert line.endswith("nothing to try: the best version does this already")


# --- one change in place of another ----------------------------------------

def best_is_old(lab):
    """"old" is the best version: 36% HARD, 68% kept; "new" is to replace
    it."""
    baselines(lab)
    lab.change("old")
    said = {"on": "2027-01-01", "why": "HARD doubled"}
    decide(lab, kept={"old": said})
    lab.result("old", kept=True, place=1, decided=said)
    lab.claim(at(1, 8), "second try", "old", ["old"], scores=(100, 68, 36, 1))
    lab.change("new", order=1, instead_of="old")


@pytest.mark.parametrize("first, second, kept, why", [
    ((78, 33), (78, 33), True, None),       # HARD 3 points lower, 10 kept more
    ((70, 27), (80, 35), True, None),       # 5 lower, 7 more: just enough
    ((78, 28), (78, 32), False, "hard share"),      # 6 points lower
    ((72, 40), (70, 40), False, "kept share")])     # 3 points more
def test_it_replaces_the_old_one_when_hard_stays_and_more_is_kept(
        lab, first, second, kept, why):
    best_is_old(lab)
    lab.claim(at(2), "best", version=["old"], scores=(100, 68, 36, 1))
    assert lab.job(at(2, 4)) == ("first try", "new", ["new"])
    tried(lab, 2, *first, name="new")
    r = judged(lab, at(2, 14), "new")
    assert r["kept"] is None and r["batches"][0]["passed"]
    assert r["batches"][0]["compared_with"]["hard_share"] == 0.36
    lab.claim(at(3), "best", version=["old"], scores=(100, 68, 36, 1))
    assert lab.job(at(3, 4)) == ("second try", "new", ["new"])
    tried(lab, 3, *second, name="new")
    r = judged(lab, at(3, 14), "new")
    assert r["kept"] is kept
    assert lab.state.best() == (["new"] if kept else ["old"])
    assert gate_says(lab, at(3, 14)) == []
    if kept:
        assert sprint.verdict(r, lab.state.changes["new"]) == \
            "kept, in place of old"
    else:
        assert why in r["why_not_together"][0]


@pytest.mark.parametrize("kept, hard, why", [
    (78, 25, "hard share"), (68, 40, "kept share")])
def test_a_first_batch_far_off_ends_it(lab, kept, hard, why):
    best_is_old(lab)
    tried(lab, 2, kept, hard, name="new")
    r = judged(lab, at(2, 14), "new")
    assert r["kept"] is False and why in r["batches"][0]["why_not"][0]
    assert gate_says(lab, at(2, 14)) == []


def test_it_takes_the_place_of_the_old_one_and_of_nothing_else(lab):
    best_is_old(lab)
    lab.change("other")
    lab.result("other", kept=True, place=2)
    lab.claim(at(2), "best", version=["old", "other"],
              scores=(100, 68, 36, 1))
    assert lab.job(at(2, 4)) == ("first try", "new", ["other", "new"])
    run = tried(lab, 2, 78, 35, name="new", version=["other", "new"])
    r = judged(lab, at(2, 14), "new")
    assert r["batches"][0]["run"] == run
    assert r["batches"][0]["compared_with"]["tries"] == 100


def test_it_has_no_turn_while_the_old_one_is_not_in_the_best_version(lab):
    best_is_old(lab)
    decide(lab)
    lab.result("old", kept=False)
    assert lab.job(at(1, 12)) == ("new change", None, [])


def test_the_gate_sees_one_that_did_not_earn_the_place(lab):
    best_is_old(lab)
    for d in (2, 3):
        tried(lab, d, 78, 33, name="new")
        r = judged(lab, at(d, 14), "new")
    assert r["kept"] is True and gate_says(lab, at(3, 14)) == []
    lab.result("new", **{**r, "batches": r["batches"][:1]})
    assert any("new is kept" in w for w in gate_says(lab, at(3, 14)))


# --- the real files --------------------------------------------------------

def test_the_reasons_can_be_told_to_the_initiator_alone(tmp_path):
    sprint._write(tmp_path / "synthlab/changes/r/change.json", {
        "what": "w", "why": "y", "batch": {"common_reasons": "initiator"}})
    sprint._write(tmp_path / "synthlab/batches/a/scores.json", {
        "tries": 100, "kept": 70, "hard": 7, "variety": 1,
        "not_hard_because": {"labeled": 5}})
    make_batch.what_is_asked(tmp_path, "2027-01-02_run1", ["r"],
                             tmp_path / "w")
    ask = json.loads((tmp_path / "w/asking.json").read_text())
    assert "labeled wrong" in ask["initiator"]["extra"]
    assert ask["extender"] == {"settings": sprint.STARTING_SETUP}


def test_the_starts_only_change_has_the_same_words_for_the_initiator():
    """Rishab, 1 Jan 2027: nearly all of the gain was in the starts, all of
    the loss in the extender's steps."""
    change = sprint._json(ROOT / f"synthlab/changes/{STARTS}/change.json")
    assert change["instead_of"] == QUICK
    assert sprint.change_problems(ROOT, STARTS, [QUICK]) == []
    old, had = sprint.together(ROOT, [QUICK])
    new, has = sprint.together(ROOT, [STARTS])
    assert new["initiator"] == old["initiator"]
    assert new["extender"] == {"settings": sprint.STARTING_SETUP}
    assert (had, has) == ({"common_reasons": True},
                          {"common_reasons": "initiator"})


def test_what_rishab_decided_names_real_changes():
    got = sprint._json(ROOT / sprint.DECIDED)
    assert set(got) == {"kept", "held"}
    assert set(got["kept"]) == {QUICK}
    assert set(got["held"]) == {"relations-for-kinds-without-a-memory",
                                "sub-units-that-are-not-queues"}
    for part in got.values():
        for name, d in part.items():
            assert (ROOT / f"synthlab/changes/{name}/change.json").exists()
            assert set(d) == {"on", "why"} and d["why"].endswith(".")
