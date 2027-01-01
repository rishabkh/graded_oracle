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
    assert ("A design counts as memory only when its property rests most "
            "directly on stored entries or a queue's pointers and counts.") in q
    assert "that alone does not count" in q and "a queue only on the side" in q
    assert "not by the two counts" in q
    assert "Widget FIFO" not in q


def test_a_property_that_rests_on_both_is_not_memory():
    """Rishab, 31 Dec 2026, after the second check: "when neither clearly
    dominates, it's other"."""
    q = leans_on.question(design("d1"))
    assert "stored facts clearly dominate" in q
    assert "when neither clearly dominates, it is \"other\"" in q
    for also in ("a deadline", "a countdown", "arithmetic on registers"):
        assert also in q.split("Then decide")[1]
    assert "more than half of them" in q     # with several properties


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
    """40 designs that were read, 20 of them memory: 30 of the sprint and 10
    from a file of older ones. And 5 more of the sprint."""
    (tmp_path / "synthlab/done").mkdir(parents=True)
    read = {f"r{n:02d}": {"leans_on": "memory" if n < 20 else "other",
                          "why": "its queue"} for n in range(40)}
    old = [i for i in read if i >= "r30"]
    for i in old:
        read[i]["facts"] = ["b < 4"]
    write_read(tmp_path, read)
    (tmp_path / "older.jsonl").write_text("".join(
        json.dumps(design(i)) + "\n" for i in [*old, "never_read"]))
    rows = [design(i) for i in [*(i for i in read if i not in old),
                                *(f"x{n}" for n in range(5))]]
    monkeypatch.setattr(leans_on, "sprint_designs",
                        lambda root: (rows, {"r00": ["a < 4"]}))
    return tmp_path


def write_read(root, designs, wording=None):
    (root / leans_on.READ).write_text(json.dumps(
        {"wording": wording or leans_on.wording(), "from": "older.jsonl",
         "designs": designs}))


def was_read(root):
    return {i: d["leans_on"] for i, d in json.loads(
        (root / leans_on.READ).read_text())["designs"].items()}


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
    read = was_read(lab)
    assert not leans_on.is_checked(lab)
    gpt = says(read, wrong=[f"r{n:02d}" for n in range(wrong)])
    assert leans_on.check(lab, call=gpt) is passed
    assert leans_on.is_checked(lab) is passed
    # the others are paid for only once the question is known to work
    assert len(gpt.asked) == (45 if passed else 40)
    assert not any("never_read" in q for q in gpt.asked)
    said = capsys.readouterr().out
    assert f"{40 - wrong} of 40" in said and "r00" in said
    saved = json.loads((lab / leans_on.CHECKED).read_text())
    assert (saved["agree"], saved["read"]) == (40 - wrong, 40)


def test_a_design_without_an_answer_fails_the_check(lab):
    read = was_read(lab)
    gpt = says(read)
    say = gpt.say
    gpt.say = lambda user: None if "m_r3" in user else say(user)
    assert leans_on.check(lab, call=gpt) is False


def test_another_wording_has_to_be_checked_again(lab, monkeypatch):
    read = was_read(lab)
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


def test_the_older_designs_are_asked_about_with_the_facts_they_need(lab):
    gpt = says(was_read(lab))
    leans_on.check(lab, call=gpt)
    old = next(q for q in gpt.asked if "m_r30;" in q)
    assert "can't do without:\n- b < 4\n" in old and "a < 4" not in old
    new = next(q for q in gpt.asked if "m_r00;" in q)
    assert "can't do without:\n- a < 4\n" in new


def test_designs_read_before_the_question_was_reworded_are_no_check(lab):
    """Rishab, 31 Dec 2026: a fair test needs designs read with the question
    as it is, and that GPT was not asked about."""
    write_read(lab, {"r00": {"leans_on": "memory", "why": "x"}}, "older")
    gpt = Gpt()
    with pytest.raises(SystemExit, match="reworded"):
        leans_on.check(lab, call=gpt)
    assert not gpt.asked and not (lab / leans_on.CHECKED).exists()


def test_designs_of_the_sprint_alone_need_no_other_file(lab):
    read = {f"r{n:02d}": {"leans_on": "memory", "why": "x"} for n in range(9)}
    write_read(lab, read)
    given = json.loads((lab / leans_on.READ).read_text())
    del given["from"]
    (lab / leans_on.READ).write_text(json.dumps(given))
    assert leans_on.check(lab, call=says(was_read(lab))) is True


def test_without_a_key_the_check_stops_and_writes_nothing(lab, monkeypatch):
    """On 31 Dec 2026 it wrote 45 lines that said there was no key, and that
    the question had failed."""
    for k in ("OPENAI_API_KEY", "OPENAI_KEY_FROM_NETWORK"):
        monkeypatch.delenv(k, raising=False)
    monkeypatch.setattr(leans_on.llm_client, "_oa_client", None)
    with pytest.raises(SystemExit, match="no OpenAI key"):
        leans_on.check(lab)
    assert not (lab / leans_on.CHECKED).exists()
    assert not (lab / leans_on.EARLIER).exists()


def test_the_58_designs_read_one_by_one():
    got = json.loads((ROOT / leans_on.READ).read_text())
    read = got["designs"]
    ways = [d["leans_on"] for d in read.values()]
    assert (ways.count("memory"), ways.count("other")) == (13, 45)
    assert all(d["why"].endswith(".") for d in read.values())
    # read with the question as it is now, or the check stops at once
    assert got["wording"] == leans_on.wording()
    # every HARD design of three batches on the sprint's branch
    assert "from" not in got and not any("facts" in d for d in read.values())
    batches = [i.rsplit("_d", 1)[0] for i in read]
    assert {b: batches.count(b) for b in batches} == {
        "2026-12-31_run6": 32, "2027-01-01_run1": 4, "2027-01-01_run2": 22}
