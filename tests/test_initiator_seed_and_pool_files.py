"""The initiator gets a seed, settable rule-type and example files, and a
fingerprint of its question (task A7 of the harder-starting-designs plan,
14 Dec 2026).

Step 6 of that plan runs 50 starts with today's examples and 50 with a new
example pool under the same seed, and compares them try by try. That works
only if the seed deals the same kinds, rule types, scopes, styles, traits,
sizes and themes whatever the example pool, and only if every row says
which files and which question made it. Planning makes no model call."""
import json
import random
import re
import sys
from collections import Counter
from pathlib import Path
from types import SimpleNamespace

import pytest

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))
sys.path.insert(0, str(ROOT / "initiator"))

import run as R                                                  # noqa: E402
from oracle import NecessityVerdict                              # noqa: E402

SCALES = ROOT / "initiator" / "scales_real_hardware.txt"
EXAMPLES = ROOT / "initiator" / "exemplars.json"
# Everything the seed deals apart from the worked example.
PICKS = ("readme_id", "construct", "pattern", "scope", "style", "trait",
         "scale")


@pytest.fixture(autouse=True)
def no_model(monkeypatch):
    def no_call(*a, **kw):
        raise AssertionError("planning a run must not call the model")
    monkeypatch.setattr(R, "call_model", no_call)
    monkeypatch.delenv("OPENROUTER_BASE_URL", raising=False)


@pytest.fixture
def keep_random_state():
    """These tests set the shared random state; put it back afterwards."""
    state = random.getstate()
    yield
    random.setstate(state)


def _plan(n, **kw):
    kw.setdefault("constructs_path", None)
    kw.setdefault("scales_path", None)
    kw.setdefault("even_seeds", False)
    _, _, plans = R.plan_attempts(n, cmd="test", grade=False, model=R.MODEL,
                                  **kw)
    return plans


def _picks(plans, keys=PICKS):
    return [tuple(record.get(k) for k in keys) for record, *_ in plans]


def _examples_file(tmp_path, n):
    """Today's 4 examples, topped up to n with renamed copies."""
    real = json.loads(EXAMPLES.read_text())
    pool, k = {}, 0
    while len(pool) < n:
        for name, example in real.items():
            if len(pool) < n:
                pool[name if k == 0 else f"{name}_copy{k}"] = example
        k += 1
    path = tmp_path / f"exemplars_{n}.json"
    path.write_text(json.dumps(pool))
    return path


def test_same_seed_same_plan(keep_random_state):
    """Two plans with seed 7 deal the same seeds and ask the same
    questions, whatever the shared random state was before each; seed 8
    deals differently."""
    random.seed(1)
    first = _plan(40, seed=7, scales_path=SCALES)
    random.seed(2)
    second = _plan(40, seed=7, scales_path=SCALES)
    with_example = PICKS + ("exemplar_id",)
    assert _picks(first, with_example) == _picks(second, with_example)
    assert [m for _, m, *_ in first] == [m for _, m, *_ in second]
    random.seed(1)
    assert _picks(_plan(40, seed=8, scales_path=SCALES)) != _picks(first)


def test_without_a_seed_the_shared_random_state_decides(keep_random_state):
    """Without --seed, behaviour is as today: the draws come from the
    shared random state, so the same state gives the same plan."""
    random.seed(3)
    first = _plan(40, scales_path=SCALES)
    random.seed(3)
    again = _plan(40, scales_path=SCALES)
    random.seed(4)
    other = _plan(40, scales_path=SCALES)
    assert _picks(first) == _picks(again)
    assert _picks(first) != _picks(other)


def test_other_example_pool_keeps_other_picks(tmp_path):
    """Seed 7 with 4 examples and with 12: every try gets the same kind,
    rule type, scope, style, trait, size and theme; only the example
    differs, and the 12-example run really draws from all 12."""
    four = _plan(40, seed=7, scales_path=SCALES,
                 exemplars_path=_examples_file(tmp_path, 4))
    twelve = _plan(40, seed=7, scales_path=SCALES,
                   exemplars_path=_examples_file(tmp_path, 12))
    assert _picks(four) == _picks(twelve)
    assert len({r["exemplar_id"] for r, *_ in four}) == 4
    assert len({r["exemplar_id"] for r, *_ in twelve}) == 12


def test_patterns_file_weights_kept_with_even(tmp_path):
    """--even-seeds flattens the default files only: a --patterns file
    with Universality 5 times and five others once keeps its weights
    (about half Universality), while styles and scopes are still dealt
    evenly."""
    distinct = list(dict.fromkeys(R._pool(ROOT / "initiator"
                                          / "patterns.txt")))
    universality = next(p for p in distinct if p.startswith("Universality"))
    others = [p for p in distinct if p != universality]
    assert len(others) == 5
    path = tmp_path / "patterns_universality_half_test.txt"
    path.write_text("# weights from our own pilot (a test file)\n"
                    + "\n".join([universality] * 5 + others) + "\n")
    plans = _plan(2000, even_seeds=True, patterns_path=path)
    drawn = Counter(record["pattern"] for record, *_ in plans)
    assert abs(drawn[universality] - 1000) <= 60
    for key in ("style", "scope"):
        counts = Counter(record[key] for record, *_ in plans)
        assert max(counts.values()) - min(counts.values()) <= 1, key


def test_default_pools_unchanged_with_even():
    """Without a --patterns file, --even-seeds keeps each of the 6 rule
    types once, as before."""
    patterns = R.load_pools(even=True, patterns_path=None)[4]
    assert len(patterns) == 6 == len(set(patterns))
    weighted = R.load_pools()[4]
    assert patterns == list(dict.fromkeys(weighted))
    assert len(weighted) > 6


def test_rows_record_files_seed_and_question_sha(tmp_path, monkeypatch):
    """Every row names its seed and the files it drew from (today's
    defaults when none was given), and carries a 12-character fingerprint
    of the question's fixed text: the same for every row, unchanged by
    the seed or the files, changed by any edit to what is sent."""
    plain = _plan(3)
    for record, *_ in plain:
        assert record["seed"] is None
        assert record["patterns_file"] == "patterns.txt"
        assert record["exemplars_file"] == "exemplars.json"
        assert record["traits_file"] == "design_traits.txt"
        assert record["scales_file"] is None
    shas = {record["question_sha"] for record, *_ in plain}
    assert len(shas) == 1
    sha = shas.pop()
    assert re.fullmatch(r"[0-9a-f]{12}", sha)

    patterns = tmp_path / "patterns_given.txt"
    patterns.write_text("Absence: two conditions are never true at once\n")
    traits = tmp_path / "traits_given.txt"
    traits.write_text("plain synchronous style\n")
    given = _plan(3, seed=7, patterns_path=patterns,
                  exemplars_path=_examples_file(tmp_path, 4),
                  traits_path=traits, scales_path=SCALES)
    for record, *_ in given:
        assert (record["seed"], record["patterns_file"],
                record["exemplars_file"], record["traits_file"],
                record["scales_file"]) == (
            7, "patterns_given.txt", "exemplars_4.json", "traits_given.txt",
            "scales_real_hardware.txt")
        assert record["question_sha"] == sha

    for name in ("SYSTEM_PROMPT", "USER_TEMPLATE", "TRAIT_SECTION",
                 "REPAIR_TEMPLATE"):
        before = getattr(R, name)
        monkeypatch.setattr(R, name, before + "\nOne more line.")
        assert _plan(1)[0][0]["question_sha"] != sha, name
        monkeypatch.setattr(R, name, before)
    assert _plan(1)[0][0]["question_sha"] == sha


def test_check_exemplars_reads_given_file(tmp_path, monkeypatch, capsys):
    """check-exemplars grades the pool in --exemplars (the checker is
    faked here); without it, today's exemplars.json as before."""
    real = json.loads(EXAMPLES.read_text())
    path = tmp_path / "exemplars_given.json"
    path.write_text(json.dumps({"X_given": real["B_onehot"],
                                "Y_given": real["A_fifo"]}))
    graded = []

    def fake_grade(text, **kw):
        graded.append(json.loads(text))
        return SimpleNamespace(verdict=NecessityVerdict.NECESSARY, reason="")
    monkeypatch.setattr(R, "grade_triple_generated", fake_grade)

    monkeypatch.setattr(sys, "argv", ["run.py", "check-exemplars",
                                      "--exemplars", str(path)])
    R.main()
    assert graded == [real["B_onehot"], real["A_fifo"]]
    out = capsys.readouterr().out
    assert "exemplar X_given: NECESSARY" in out
    assert "exemplar pool ok (2)" in out

    graded.clear()
    monkeypatch.setattr(sys, "argv", ["run.py", "check-exemplars"])
    R.main()
    assert graded == list(real.values())


class Planned(Exception):
    """Stops a run right after it asks for its plan."""


@pytest.mark.parametrize("run_path", ["run_attempts", "run_batch",
                                      "run_pipeline"])
def test_every_run_path_passes_the_seed_and_files_on(monkeypatch, run_path):
    seen = {}

    def fake_plan(n, **kw):
        seen.update(kw)
        raise Planned
    monkeypatch.setattr(R, "plan_attempts", fake_plan)
    with pytest.raises(Planned):
        getattr(R, run_path)(2, seed=7, patterns_path="p.txt",
                             exemplars_path="e.json")
    assert (seen["seed"], seen["patterns_path"],
            seen["exemplars_path"]) == (7, "p.txt", "e.json")


def test_pilot_takes_seed_patterns_and_exemplars(monkeypatch):
    seen = {}
    monkeypatch.setattr(R, "run_attempts",
                        lambda n, **kw: seen.update(n=n, **kw))
    monkeypatch.setattr(sys, "argv", [
        "run.py", "pilot", "--n", "2", "--seed", "7", "--patterns", "p.txt",
        "--exemplars", "e.json"])
    R.main()
    assert (seen["seed"], seen["patterns_path"],
            seen["exemplars_path"]) == (7, "p.txt", "e.json")
