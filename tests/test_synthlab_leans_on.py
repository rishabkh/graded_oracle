"""The question that says whether a design's proof leans on stored data
(synthlab/done/leans_on.py), and its check against designs read one by one
(31 Dec 2026). GPT is a stand-in here."""
import json
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "synthlab" / "done"))
import leans_on                                                  # noqa: E402


def design(i, hard=True, **more):
    return {"id": i, "verilog": f"module m_{i}; endmodule", "top_module": "m",
            "property": ["a == b"], "invariants": ["a < 4", "b < 4", "c == a"],
            "construct": "Widget FIFO: a queue", **more}


def answer(what="memory", stored=2, other=1):
    return json.dumps({"stored_facts": stored, "other_facts": other,
                       "why": "its queue", "leans_on": what})


class Gpt:
    def __init__(self, say=lambda user: "memory"):
        self.say, self.asked = say, []

    def __call__(self, *, user, **more):
        self.asked.append(user)
        got = self.say(user)
        return (answer(got) if got else None), {"input": 10, "output": 5}, "ok"


def test_the_question_shows_the_design_its_property_and_the_facts_needed():
    q = leans_on.question(design("d1"), ["a < 4"])
    assert "module m_d1" in q and "- a == b" in q and "- a < 4" in q
    assert "c == a" not in q                 # the proof does without it
    assert "- c == a" in leans_on.question(design("d1"))
    # Rishab's definition, 31 Dec, and not the kind the design began from
    assert "that alone does not count" in q
    assert "Widget FIFO" not in q


def test_each_design_is_asked_once_and_again_only_without_an_answer(tmp_path):
    out = tmp_path / "leans_on.jsonl"
    rows = [design("d1"), design("d2")]
    gpt = Gpt(lambda user: None if "m_d2" in user else "other")
    leans_on.ask_all(rows, {}, out, call=gpt)
    assert len(gpt.asked) == 2 and leans_on.read(out) == {"d1": "other"}
    gpt = Gpt()
    leans_on.ask_all(rows, {}, out, call=gpt)
    assert len(gpt.asked) == 1
    assert leans_on.read(out) == {"d1": "other", "d2": "memory"}


def test_answers_to_another_wording_of_the_question_do_not_count(
        tmp_path, monkeypatch):
    out = tmp_path / "leans_on.jsonl"
    leans_on.ask_all([design("d1")], {}, out, call=Gpt())
    monkeypatch.setattr(leans_on, "RUBRIC", leans_on.RUBRIC + "More.\n")
    assert leans_on.read(out) == {}


def test_one_call_that_breaks_does_not_stop_the_others(tmp_path):
    out = tmp_path / "leans_on.jsonl"

    def call(user, **more):
        if "m_d1" in user:
            raise RuntimeError("the line dropped")
        return answer(), {"input": 1, "output": 1}, "ok"
    leans_on.ask_all([design("d1"), design("d2")], {}, out, call=call)
    assert leans_on.read(out) == {"d2": "memory"}


# --- the check against the designs read one by one -------------------------

@pytest.fixture
def lab(tmp_path, monkeypatch):
    """40 designs that were read, 20 of them memory, and 5 more."""
    (tmp_path / "synthlab/done").mkdir(parents=True)
    read = {f"r{n:02d}": "memory" if n < 20 else "other" for n in range(40)}
    (tmp_path / leans_on.READ).write_text(json.dumps({"designs": read}))
    rows = [design(i) for i in [*read, *(f"x{n}" for n in range(5))]]
    monkeypatch.setattr(leans_on, "sprint_designs", lambda root: (rows, {}))
    return tmp_path


def says(read, wrong=()):
    def say(user):
        i = user.split("module m_")[1].split(";")[0]
        got = read.get(i, "other")
        return {"memory": "other", "other": "memory"}[got] if i in wrong \
            else got
    return Gpt(say)


@pytest.mark.parametrize("wrong, passed", [(4, True), (5, False)])
def test_the_question_is_used_only_when_9_in_10_answers_agree(
        lab, wrong, passed, capsys):
    read = json.loads((lab / leans_on.READ).read_text())["designs"]
    assert not leans_on.is_checked(lab)
    gpt = says(read, wrong=[f"r{n:02d}" for n in range(wrong)])
    assert leans_on.check(lab, call=gpt) is passed
    assert leans_on.is_checked(lab) is passed
    # the others are paid for only once the question is known to work
    assert len(gpt.asked) == (45 if passed else 40)
    said = capsys.readouterr().out
    assert f"{40 - wrong} of 40" in said and "r00" in said
    saved = json.loads((lab / leans_on.CHECKED).read_text())
    assert (saved["agree"], saved["read"]) == (40 - wrong, 40)


def test_a_design_without_an_answer_fails_the_check(lab):
    read = json.loads((lab / leans_on.READ).read_text())["designs"]
    gpt = says(read)
    say = gpt.say
    gpt.say = lambda user: None if "m_r3" in user else say(user)
    assert leans_on.check(lab, call=gpt) is False


def test_another_wording_has_to_be_checked_again(lab, monkeypatch):
    read = json.loads((lab / leans_on.READ).read_text())["designs"]
    leans_on.check(lab, call=says(read))
    assert leans_on.is_checked(lab)
    monkeypatch.setattr(leans_on, "RUBRIC", leans_on.RUBRIC + "More.\n")
    assert not leans_on.is_checked(lab)


def test_the_answers_of_every_batch_are_read_together(tmp_path):
    for name in (leans_on.EARLIER, "synthlab/batches/run9/leans_on.jsonl"):
        (tmp_path / name).parent.mkdir(parents=True, exist_ok=True)
    leans_on.ask_all([design("a")], {}, tmp_path / leans_on.EARLIER, Gpt())
    leans_on.ask_all([design("b")], {}, tmp_path /
                     "synthlab/batches/run9/leans_on.jsonl",
                     Gpt(lambda user: "other"))
    assert leans_on.known(tmp_path) == {"a": "memory", "b": "other"}


def test_the_45_designs_read_one_by_one():
    read = json.loads((ROOT / leans_on.READ).read_text())["designs"]
    first = {i: v for i, v in read.items() if "12-31_run4" not in i}
    assert (len(first), list(first.values()).count("memory")) == (39, 22)
    assert len(read) == 45
