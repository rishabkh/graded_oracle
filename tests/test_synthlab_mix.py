"""The mix of kinds (synthlab/done/mix.py): memory designs are to be 30 to 40%
of the HARD and of the kept designs, the others spread over many kinds; and
what the keep rule makes of it (31 Dec 2026, Rishab)."""
import json
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
sys.path[:0] = [str(ROOT / "synthlab" / "done"), str(ROOT / "tests")]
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
