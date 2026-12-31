"""The two changes that make other kinds than memories come out HARD more
often (31 Dec 2026, Rishab)."""
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
sys.path[:0] = [str(ROOT / "synthlab" / "done"), str(ROOT / "tests")]
import sprint                                                    # noqa: E402
from test_synthlab_sprint import steps_drawn                     # noqa: E402

KINDS = "relations-for-kinds-without-a-memory"
STEPS = "sub-units-that-are-not-queues"
QUICK = "common-reasons-and-quick-proofs"


@pytest.mark.parametrize("name", [KINDS, STEPS])
@pytest.mark.parametrize("kept", [[], [QUICK]])
def test_they_fit_with_and_without_the_quick_proofs_change(name, kept):
    assert sprint.change_problems(ROOT, name, kept) == []
    ask, _ = sprint.together(ROOT, [*kept, name])
    assert not sprint.asking.touches_assume(ask)


def test_they_come_after_the_changes_chosen_first():
    line = sorted((sprint._json(p).get("order", 10), p.parent.name)
                  for p in ROOT.glob("synthlab/changes/[!z]*/change.json"))
    names = [n for _, n in line]
    assert names[names.index("ask-for-bigger-designs") + 1:][:2] == \
        [KINDS, STEPS]


def test_the_words_for_other_kinds_leave_the_memory_kinds_as_they_are():
    ask, batch = sprint.together(ROOT, [KINDS])
    assert "nothing changes" in ask["initiator"]["extra"] and not batch
    assert ask["extender"] == {"settings": sprint.STARTING_SETUP}


def test_the_four_relations_are_examples_not_the_whole_list():
    ask, _ = sprint.together(ROOT, [KINDS])
    assert "They are examples, not the whole list." in ask["initiator"]["extra"]
    assert "another relation of the same sort" in ask["initiator"]["extra"]


def test_a_small_queue_stays_one_choice_among_the_sub_units():
    ask, _ = sprint.together(ROOT, [STEPS])
    new, = [r["new"] for r in ask["extender"]["rewords"]]
    assert "Do not add a queue" not in new
    assert "or a small request queue in front of an existing input." in new
    assert new.index("a timer") < new.index("queue")


def test_the_tries_that_combined_two_designs_become_sub_units(tmp_path):
    """6 of the first 121 steps combined two designs."""
    ask, batch = sprint.together(ROOT, [STEPS])
    assert batch == {"most_from_one_start": 3}
    assert ask["extender"]["settings"]["MULTIPLIER_RATE"] == 0
    # drawn here with no partner to combine with, so the shares of the others
    usual, now = steps_drawn(tmp_path, []), steps_drawn(tmp_path, [STEPS])
    combined = 6 / 121
    for step, more in (("SUBUNIT", combined), ("STORAGE", 0), ("PEER", 0)):
        assert abs(now[step] - usual[step] * (1 - combined) - more) < 0.03
