"""asking.py: the one door through which a synthlab run changes how GPT is
asked (29 Dec 2026). With nothing set, every question is what it was."""
import json
import os
import subprocess
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))
import asking                                                    # noqa: E402

PY = f"""
import sys, json
sys.path[:0] = [{str(ROOT)!r}, {str(ROOT / 'initiator')!r}, {str(ROOT / 'extender')!r}]
"""


def seen(code, change=None, tmp_path=None):
    env = {k: v for k, v in os.environ.items() if k != asking.ENV}
    if change is not None:
        f = tmp_path / "asking.json"
        f.write_text(json.dumps(change))
        env[asking.ENV] = str(f)
    r = subprocess.run([sys.executable, "-c", PY + code], env=env,
                       capture_output=True, text=True)
    assert r.returncode == 0, r.stderr[-600:]
    return json.loads(r.stdout.splitlines()[-1])


INITIATOR = "import run; print(json.dumps([run.SYSTEM_PROMPT, run.question_sha()]))"
EXTENDER = ("import extend, batch; print(json.dumps([extend.SYSTEM_PROMPT, "
            "extend.MOVES['STORAGE'], batch.SYSTEM_PROMPT, "
            "batch.MULTIPLIER_RATE, batch.MOVE_WEIGHTS]))")


def test_words_added_for_the_initiator_reach_its_question(tmp_path):
    plain, sha = seen(INITIATOR)
    more, sha2 = seen(INITIATOR, {"initiator": {"extra": "Prefer FIVE facts."}},
                      tmp_path)
    assert more == plain.rstrip("\n") + "\n\nPrefer FIVE facts.\n"
    assert sha != sha2


def test_words_added_for_one_program_leave_the_other_alone(tmp_path):
    change = {"initiator": {"extra": "Prefer FIVE facts."}}
    assert seen(EXTENDER) == seen(EXTENDER, change, tmp_path)


def test_the_extender_gets_its_words_and_its_settings(tmp_path):
    got = seen(EXTENDER, {"extender": {
        "extra": "Tie the parts together.",
        "rewords": [{"in": "MOVES.STORAGE", "old": "every valid entry holds",
                     "new": "each filled entry holds"}],
        "settings": {"MULTIPLIER_RATE": 0.6,
                     "MOVE_WEIGHTS": {"PEER": 1, "SUBUNIT": 9}}}}, tmp_path)
    assert got[0].endswith("\n\nTie the parts together.\n") and got[2] == got[0]
    assert "each filled entry holds" in got[1]
    assert got[3] == 0.6
    assert (got[4]["PEER"], got[4]["SUBUNIT"], got[4]["STORAGE"]) == (1, 9, 6)


def names():
    return {"A": "one two two", "B": {"x": "red"}, "N": 0.25, "f": len}


@pytest.mark.parametrize("change, why", [
    ({"rewords": [{"in": "A", "old": "three", "new": "x"}]}, "is not in A"),
    ({"rewords": [{"in": "A", "old": "two", "new": "x"}]}, "2 times in A"),
    ({"rewords": [{"in": "Z", "old": "a", "new": "x"}]}, "no text called Z"),
    ({"rewords": [{"in": "f", "old": "a", "new": "x"}]}, "no text called f"),
    ({"settings": {"MAX_FACTS": 3}}, "may not be changed"),
    ({"settings": {"MULTIPLIER_RATE": 1.5}}, "between 0 and 1"),
    ({"settings": {"MOVE_WEIGHTS": {"NEW": 2}}}, "no step called NEW"),
    ({"settings": {"MOVE_WEIGHTS": {"PEER": -2}}}, "whole number"),
    ({"code": "x"}, "does not know code"),
])
def test_what_cannot_be_applied_stops_before_any_call(change, why):
    got = names()
    with pytest.raises(asking.CannotApply, match=why):
        asking.apply_to(got, change, settings={"MULTIPLIER_RATE": 0.25,
                                               "MOVE_WEIGHTS": {"PEER": 3}})


def test_every_log_line_can_say_how_it_was_asked(tmp_path):
    code = "import asking; print(json.dumps(asking.sha()))"
    assert seen(code) is None
    assert len(seen(code, {"initiator": {"extra": "a"}}, tmp_path)) == 12


def test_a_mention_of_the_assume_ban_is_seen():
    assert asking.touches_assume({"initiator": {"extra": "You may ASSUME x."}})
    assert asking.touches_assume({"extender": {"rewords": [
        {"in": "A", "old": "Do not add assume", "new": "Do not add"}]}})
    assert not asking.touches_assume({"initiator": {"extra": "Use facts."}})
