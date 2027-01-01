"""The mix of kinds (synthlab/done/mix.py): memory designs are to be 30 to 40%
of the HARD and of the kept designs, the others spread over many kinds; and
what the keep rule makes of it (31 Dec 2026, Rishab)."""
import json
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
sys.path[:0] = [str(ROOT / "synthlab" / "done"), str(ROOT / "tests")]
import gate                                                      # noqa: E402
import leans_on                                                  # noqa: E402
import mix                                                       # noqa: E402
import sprint                                                    # noqa: E402
from test_synthlab_sprint import Lab, at                         # noqa: E402


@pytest.fixture
def lab(tmp_path):
    return Lab(tmp_path)


def batch(lab, run, hard, kept, answered=1.0, kinds=None, parents=None):
    """Give a run's batch designs. hard, kept: (memory ones, all), the HARD
    ones being the first of each sort."""
    folder = lab.root / "synthlab/batches" / run
    m_hard, n_hard = hard
    m_kept, n_kept = kept
    rows = [("memory", n < m_hard) for n in range(m_kept)] + [
        ("other", n < n_hard - m_hard) for n in range(n_kept - m_kept)]
    s = json.loads((folder / "scores.json").read_text())
    s["designs"], designs, answers = {}, [], []
    for n, (what, is_hard) in enumerate(rows):
        i = f"{run}_d{n:03d}"
        s["designs"][i] = {"hard": is_hard}
        designs.append({"id": i, "construct": (kinds or {}).get(
            n, f"Gadget {n}: does"), "parent": (parents or {}).get(n) is not
            None and f"{run}_d{parents[n]:03d}" or None})
        if n < answered * len(rows):
            answers.append({"key": i, "leans_on": what,
                            "wording": leans_on.wording()})
    sprint._write(folder / "scores.json", s)
    for name, lines in (("designs", designs), ("leans_on", answers)):
        (folder / f"{name}.jsonl").write_text(
            "".join(json.dumps(r) + "\n" for r in lines))


def test_the_mix_counts_what_the_proofs_lean_on(lab):
    a = lab.claim(at(), "baseline", scores=(100, 50, 10, 1))
    b = lab.claim(at(), "baseline", scores=(100, 50, 10, 1))
    batch(lab, a, (4, 10), (20, 50))
    batch(lab, b, (8, 10), (10, 50))
    got = mix.of(lab.root, [a, b], lab.state.scores)
    assert (got["hard"]["memory"], got["hard"]["designs"]) == (12, 20)
    assert got["hard"]["share"] == 0.6 and got["kept"]["share"] == 0.3


def test_a_share_is_known_only_when_nearly_all_have_an_answer(lab):
    a = lab.claim(at(), "baseline", scores=(100, 50, 10, 1))
    batch(lab, a, (4, 10), (20, 50), answered=0.5)
    got = mix.of(lab.root, [a], lab.state.scores)
    assert got["kept"]["share"] is None
    assert "not known yet" in mix.words(got)


def test_the_spread_goes_by_the_kind_the_design_began_as(lab):
    a = lab.claim(at(), "baseline", scores=(10, 6, 3, 1))
    fifo, spi = "Synchronous FIFO: a queue", "SPI master: shifts words"
    batch(lab, a, (3, 3), (3, 6), kinds={0: fifo, 1: "x: grown", 2: "y: grown",
                                         3: spi, 4: spi, 5: "Whatsit: does"},
          parents={1: 0, 2: 1, 4: 3})
    got = mix.of(lab.root, [a], lab.state.scores)
    assert got["kept"]["kinds"] == 3 and got["hard"]["kinds"] == 1
    assert got["kept"]["most_from_one_start"] == 3
    assert got["kept"]["biggest"] == ["memory", 3]
    assert "the kept ones began as 3 kinds, 50% of them storage blocks, and " \
        "at most 3 grew from one start" in mix.words(got)


def test_the_real_kinds_get_a_family():
    kinds = [l for l in (ROOT / "initiator/catalog/kinds_reusable_911_even_"
                         "2026-11-16.txt").read_text().splitlines() if l]
    named = [mix.family(k) for k in kinds]
    assert named.count("other") < 0.12 * len(kinds)
    assert 0.1 < named.count("memory") / len(kinds) < 0.35


# --- the keep rule ---------------------------------------------------------

@pytest.mark.parametrize("hard, kept, dropped", [
    # the starting setup: HARD 60% (20 points outside), kept 35% (inside)
    ((24, 40), (35, 100), None),            # as the starting setup
    ((14, 40), (35, 100), None),            # inside the range
    ((27, 40), (35, 100), None),            # 7.5 points further out
    ((29, 40), (35, 100), "HARD"),          # 12.5 points further out
    ((14, 40), (44, 100), None),            # 4 points outside
    ((14, 40), (46, 100), "kept"),          # 6 points outside
    ((14, 40), (24, 100), "kept"),          # too few is outside as well
    ((8, 40), (35, 100), None),             # 10 points under
    ((7, 40), (35, 100), "HARD"),           # 12.5 points under
    ((2, 40), (35, 100), "HARD")])          # that it was 20 over is no excuse
def test_a_change_may_not_move_the_mix_away_from_the_range(
        lab, hard, kept, dropped):
    lab.change("c")
    for d in (1, 1):
        run = lab.claim(at(d), "baseline", scores=(100, 50, 10, 1))
        batch(lab, run, (6, 10), (18, 50) if lab.n % 2 else (17, 50))
    runs = []
    for d in (1, 2):
        runs.append(lab.claim(at(d, 8), "first try", "c", ["c"],
                              scores=(100, 50, 20, 1)))
        batch(lab, runs[-1], (hard[0] // 2 + (d == 1) * (hard[0] % 2), 20),
              (kept[0] // 2, 50))
    r = sprint.judge(lab.state, at(2, 14))["c"]
    assert all(b["passed"] for b in r["batches"])
    assert r["kept"] is (dropped is None)
    if dropped:
        assert any(dropped in w for w in r["why_not_the_mix"])
        lab.result("c", **r)
        assert "30 to 40%" in sprint.status(lab.state, at(2, 15))


@pytest.mark.parametrize("was, now, dropped", [
    (0.75, 0.86, "over"), (0.75, 0.84, None), (0.75, 0.21, None),
    (0.75, 0.19, "under"),
    # where the starting setup is under the range itself, only further counts
    (0.10, 0.02, None), (0.15, 0.04, "under"), (0.10, 0.49, None),
    (0.10, 0.51, "over")])
def test_the_guard_works_both_ways(was, now, dropped):
    """31 Dec 2026, Rishab: under 30% is watched like over 40%."""
    def m(hard):
        return {"hard": {"share": hard}, "kept": {"share": 0.35}}
    why = mix.too_far(m(now), m(was))
    assert [dropped in w for w in why] == [True] * (dropped is not None)


def test_the_mix_is_judged_on_two_batches_never_on_one(lab):
    lab.change("c")
    for _ in range(2):
        batch(lab, lab.claim(at(), "baseline", scores=(100, 50, 10, 1)),
              (4, 10), (18, 50))
    run = lab.claim(at(1, 8), "first try", "c", ["c"],
                    scores=(100, 50, 20, 1))
    batch(lab, run, (20, 20), (45, 50))
    r = sprint.judge(lab.state, at(1, 14))["c"]
    assert r["kept"] is None and r["batches"][0]["passed"]


def test_without_answers_a_change_is_judged_as_before(lab):
    """The question has not passed its check, or its calls were lost."""
    lab.change("c")
    for _ in range(2):
        batch(lab, lab.claim(at(), "baseline", scores=(100, 50, 10, 1)),
              (4, 10), (18, 50), answered=0)
    for d in (1, 2):
        batch(lab, lab.claim(at(d, 8), "first try", "c", ["c"],
                             scores=(100, 50, 20, 1)), (20, 20), (45, 50))
    r = sprint.judge(lab.state, at(2, 14))["c"]
    assert r["kept"] is True and "not known" in r["mix"]


def test_the_status_tells_the_mix_of_each_batch_and_of_all(lab):
    a = lab.claim(at(), "baseline", scores=(100, 50, 10, 1))
    b = lab.claim(at(), "best", scores=(100, 50, 10, 1))
    batch(lab, a, (4, 10), (20, 50))
    batch(lab, b, (8, 10), (10, 50))
    text = sprint.status(lab.state, at(1, 8))
    assert "memory 4 of 10 HARD (40%), 20 of 50 kept (40%)" in text
    assert "all batches: memory 12 of 20 HARD (60%), 30 of 100 kept (30%)" \
        in text


# --- kept for the mix (31 Dec 2026, Rishab) ----------------------------------
# A change that does not get HARD up by 5 points is still kept when HARD on
# its two batches together is not lower than before, and the memory share of
# the HARD designs is at least 15 points closer to 30 to 40%. Its second batch
# is paid for only when the first alone is 10 points closer (1 Jan 2027).

def baselines(lab, hard=(15, 20), answered=1.0):
    """20% HARD, 75% of it memory: 35 points over the range."""
    for _ in range(2):
        batch(lab, lab.claim(at(), "baseline", scores=(100, 50, 20, 1)),
              hard, (18, 50), answered=answered)


def tried(lab, day, hard, kept=50, answered=1.0, variety=1):
    """A batch of the change "c": hard = (memory ones, all of 100 tries)."""
    run = lab.claim(at(day, 8), "first try", "c", ["c"],
                    scores=(100, kept, hard[1], variety))
    batch(lab, run, hard, (max(18, hard[0]), kept), answered=answered)
    return run


def judged(lab, when):
    got = sprint.judge(lab.state, when)
    if "c" in got:
        lab.result("c", **got["c"])
        assert sprint.judge(lab.state, when) == {}      # settled once
    return lab.state.results["c"]


@pytest.mark.parametrize("first, second, kept, why", [
    ((8, 20), (8, 20), True, None),         # HARD the same, memory 40%
    ((8, 16), (10, 24), True, None),        # 4 under, then 4 over
    ((8, 22), (6, 19), True, None),         # a little up, not 5 points
    ((8, 20), (8, 19), False, "lower"),     # HARD a little lower
    ((12, 20), (12, 20), True, None),       # memory 60%: 15 points closer
    ((12, 20), (13, 20), False, "closer"),  # 62.5%: 12.5 points closer
    ((3, 20), (3, 20), False, "under 30%")])    # far out on the other side
def test_a_change_that_brings_the_mix_closer_is_kept(
        lab, first, second, kept, why):
    lab.change("c")
    baselines(lab)
    tried(lab, 1, first)
    r = judged(lab, at(1, 14))
    assert r["kept"] is None and not r["batches"][0]["passed"]
    assert "may still be kept for the mix" in sprint.verdict(r)
    assert lab.job(at(2, 1))[0] == "best"
    lab.claim(at(2, 1), scores=(100, 50, 20, 1))
    batch(lab, lab.state.claims[-1]["run"], (15, 20), (18, 50))
    assert lab.job(at(2, 2)) == ("second try", "c", ["c"])
    assert "for the mix" in sprint.next_job(lab.state, at(2, 2))["why"]
    tried(lab, 2, second)
    r = judged(lab, at(2, 14))
    assert r["kept"] is kept
    if kept:
        assert sprint.verdict(r) == "kept for the mix"
        assert lab.state.best() == ["c"]
        assert r["memory_of_hard"][0] == 0.75
    else:
        assert any(why in w for w in r["why_not_the_mix"])
        assert why in sprint.status(lab.state, at(2, 15))
        assert lab.state.best() == []


@pytest.mark.parametrize("first, goes_on", [
    ((15, 20), False),                      # memory 75%: nothing moved
    ((16, 24), False),                      # 67%: 8 points closer
    ((13, 20), True),                       # 65%: 10 points closer
    ((0, 20), False),                       # as far under as it was over
    ((19, 25), True)])                      # 5 points more HARD: no matter
def test_a_second_batch_for_the_mix_needs_a_first_one_that_is_closer(
        lab, first, goes_on):
    """Rishab, 1 Jan 2027: a change that does nothing should not cost a
    second batch."""
    lab.change("c")
    baselines(lab)
    tried(lab, 1, first)
    r = judged(lab, at(1, 14))
    assert lab.job(at(1, 15)) == (("second try", "c", ["c"]) if goes_on
                                  else ("new change", None, []))
    if goes_on:
        assert r["kept"] is None
    else:
        assert r["kept"] is False
        assert "less than 10 points closer" in r["why_not_the_mix"][0]
        assert "first batch" in sprint.status(lab.state, at(1, 15))


def test_a_first_batch_without_answers_waits_for_them(lab):
    lab.change("c")
    baselines(lab)
    run = tried(lab, 1, (15, 20), answered=0)
    r = judged(lab, at(1, 14))
    assert r["kept"] is None and "not known yet" in sprint.verdict(r)
    assert lab.job(at(1, 15))[1] is None        # no second batch meanwhile
    batch(lab, run, (15, 20), (18, 50))
    assert judged(lab, at(1, 16))["kept"] is False


@pytest.mark.parametrize("batch_", [
    {"hard": (4, 14)},                      # HARD 6 points under
    {"hard": (8, 20), "kept": 44},          # kept share 6 points under
    {"hard": (8, 20), "variety": 0.9}])     # variety 10 points under
def test_a_first_batch_too_far_down_ends_a_change_as_before(lab, batch_):
    lab.change("c")
    baselines(lab)
    tried(lab, 1, **batch_)
    assert judged(lab, at(1, 14))["kept"] is False


def test_a_second_batch_must_keep_enough_designs_as_well(lab):
    lab.change("c")
    baselines(lab)
    tried(lab, 1, (8, 20))
    judged(lab, at(1, 14))
    tried(lab, 2, (8, 20), kept=44)
    assert judged(lab, at(2, 14))["kept"] is False


def test_where_the_mix_is_nearly_right_nothing_is_kept_for_it(lab):
    """No second batch is paid for that could not keep the change."""
    lab.change("c")
    baselines(lab, hard=(10, 20))           # 50%: 10 points over
    tried(lab, 1, (8, 20))
    r = judged(lab, at(1, 14))
    assert r["kept"] is False
    assert "less than 15 points" in r["why_not_the_mix"][0]


def test_two_batches_over_the_bar_need_no_better_mix(lab):
    lab.change("c")
    baselines(lab)
    for d in (1, 2):
        tried(lab, d, (19, 25))
        r = judged(lab, at(d, 14))
    assert r["kept"] is True and sprint.verdict(r) == "kept"


def test_while_the_mix_is_not_known_such_a_change_waits(lab):
    """Before the question has passed its check: no second batch is paid for,
    the changes after it go on, and its turn comes once the mix is known."""
    lab.change("c", order=1)
    lab.change("d", order=2)
    baselines(lab, answered=0)
    run = tried(lab, 1, (8, 20), answered=0)
    r = judged(lab, at(1, 14))
    assert r["kept"] is None and "not known yet" in sprint.verdict(r)
    assert lab.job(at(1, 15))[1] == "d"
    for c in lab.state.claims:
        hard = (8, 20) if c["run"] == run else (15, 20)
        batch(lab, c["run"], hard, (18, 50))
    assert lab.job(at(1, 15))[1] == "d"         # day 1: first tries first
    lab.result("d", kept=False)
    assert lab.job(at(1, 15)) == ("second try", "c", ["c"])


def test_two_batches_wait_for_the_mix_and_get_no_third(lab):
    lab.change("c")
    baselines(lab)
    tried(lab, 1, (8, 20))
    judged(lab, at(1, 14))
    run = tried(lab, 1, (8, 20), answered=0)
    r = judged(lab, at(1, 20))
    assert r["kept"] is None and "not known yet" in sprint.verdict(r)
    assert lab.job(at(1, 21))[1] is None
    batch(lab, run, (8, 20), (18, 50))          # a later run asked for it
    assert judged(lab, at(2, 1))["kept"] is True


def test_a_change_the_old_rule_dropped_for_this_gets_its_chance(lab):
    """The run of 20:10 on 31 Dec 2026 judged with the scripts it began
    with."""
    lab.change("c")
    baselines(lab)
    tried(lab, 1, (8, 20))
    r = sprint.judge(lab.state, at(1, 14))["c"]
    r.pop("why_not_the_mix", None)
    lab.result("c", **{**r, "kept": False})
    assert lab.job(at(1, 15)) == ("second try", "c", ["c"])
    assert judged(lab, at(1, 15))["kept"] is None
    # but not one that was dropped for good
    lab.result("c", **{**r, "kept": False, "why_not_the_mix": ["x"]})
    assert sprint.judge(lab.state, at(1, 16)) == {}
    lab.result("c", **{**r, "kept": False, "cannot": ["x"]})
    assert sprint.judge(lab.state, at(1, 16)) == {}


def test_a_change_to_the_assume_ban_kept_for_the_mix_still_waits(lab):
    lab.change("c", initiator={"rewords": [
        {"in": "SYSTEM_PROMPT", "old": "Never write `assume`.", "new": ""}]})
    baselines(lab)
    for d in (1, 2):
        tried(lab, d, (8, 20))
        r = judged(lab, at(d, 14))
    assert r["kept"] is None and "Rishab" in sprint.verdict(r)


@pytest.mark.parametrize("wrong, seen", [
    ({}, False),
    ({"memory_of_hard": None}, True),           # no reason is given
    ({"memory_of_hard": [0.75, 0.61]}, True),   # not 15 points closer
    ({"memory_of_hard": [0.95, 0.75]}, True),   # not what its batches say
    ({"batches": 1}, True)])                    # one batch is not enough
def test_the_gate_sees_whether_it_was_rightly_kept_for_the_mix(
        lab, wrong, seen):
    lab.change("c")
    baselines(lab)
    for d in (1, 2):
        tried(lab, d, (8, 20))
        r = judged(lab, at(d, 14))
    assert r["kept"] is True
    if "batches" in wrong:
        wrong = {"batches": r["batches"][:1]}
    lab.result("c", **{**r, **wrong})
    out = gate.rule_problems(lab.state, lab.state.claims[-1], at(2, 14))
    assert any("not for the mix either" in w for w in out) is seen


def test_a_few_answers_that_come_in_later_change_nothing(lab):
    lab.change("c")
    baselines(lab)
    for d in (1, 2):
        run = tried(lab, d, (8, 20), answered=0.96)
        judged(lab, at(d, 14))
    batch(lab, run, (9, 20), (18, 50))
    assert gate.rule_problems(lab.state, lab.state.claims[-1],
                              at(2, 14)) == []
