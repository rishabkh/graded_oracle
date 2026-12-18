"""Every training answer re-checked with the scoring rule and trimmed to
the facts it needs (18 Dec 2026, from the training-data review he pasted:
"re-check every training answer with the 1-step check" and "train on the
smallest set of facts that still proves the property").

The 1-step proof is faked here, except in the last test, which needs sby.
"""
import json
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))
sys.path.insert(0, str(ROOT / "training"))
sys.path.insert(0, str(ROOT / "initiator"))
sys.path.insert(0, str(ROOT / "extender"))

import trim_answers as ta                                        # noqa: E402
from all_designs import key_of                                   # noqa: E402
from oracle.sby import sby_available                             # noqa: E402
from solver_baseline import SOLVER_PROMPT                        # noqa: E402

V = """module top(input clk, input rst, output reg [1:0] s);
    reg [1:0] t;
    initial begin s = 2'd0; t = 2'd0; end
    always @(posedge clk) begin s <= s + 2'd1; t <= t + 2'd1; end
    always @(posedge clk) assert (s == t);
endmodule
"""


class FakeProve:
    """The 1-step check: INDUCTIVE when the facts hold every fact in
    `need` (or in any one of several sets); `tier` overrides for a given
    set of facts."""

    def __init__(self, need, tiers=None):
        self.needs = need if isinstance(need, list) else [need]
        self.tiers = tiers or {}
        self.calls = []

    def __call__(self, row, invariants, work, depth=1, name=None):
        assert depth == 1
        facts = frozenset(invariants)
        self.calls.append(sorted(facts))
        if facts in self.tiers:
            return {"tier": self.tiers[facts]}
        ok = any(set(n) <= facts for n in self.needs)
        return {"tier": "INDUCTIVE" if ok else "NOT_INDUCTIVE"}


def _row():
    return {"verilog": V, "top_module": "top"}


def test_the_spinner_takes_a_status_line_that_changes():
    # 18 Dec 2026: distractor.Spinner takes fixed text only; given a
    # function, its drawing thread failed in a terminal (a log hid it)
    assert ta.Spinner(lambda: "trimming answers: 3/9").text() == \
        "trimming answers: 3/9"


def test_the_design_comes_back_from_the_question():
    assert ta.design_of(SOLVER_PROMPT.format(verilog=V)) == V
    with pytest.raises(ValueError):
        ta.design_of("some other question\n" + V)


def test_unneeded_facts_go_longest_first(tmp_path):
    prove = FakeProve({"a"})
    got = ta.trim(_row(), ["a", "bb", "ccc"], tmp_path, prove)
    assert got["status"] == "passes"
    assert got["kept"] == ["a"] and got["dropped"] == ["ccc", "bb"]
    # the whole answer first, then one try per fact that could go
    assert prove.calls[0] == ["a", "bb", "ccc"]


def test_facts_needed_together_stay_in_their_order(tmp_path):
    got = ta.trim(_row(), ["b", "x", "a"], tmp_path, FakeProve({"a", "b"}))
    assert got["kept"] == ["b", "a"] and got["dropped"] == ["x"]


def test_a_fact_freed_by_another_drop_goes_in_a_second_round(tmp_path):
    # long_fact cannot go while carry is there ({a, carry} fails), so the
    # first round keeps it and drops carry; with carry gone, the second
    # round drops long_fact too
    prove = FakeProve([{"a"}], tiers={frozenset({"a", "carry"}):
                                      "NOT_INDUCTIVE"})
    got = ta.trim(_row(), ["a", "carry", "long_fact"], tmp_path, prove)
    assert got["kept"] == ["a"]
    assert sorted(got["dropped"]) == ["carry", "long_fact"]


def test_a_repeated_fact_keeps_one_copy(tmp_path):
    got = ta.trim(_row(), ["a", "bb", "a"], tmp_path, FakeProve({"a"}))
    assert got["kept"] == ["a"] and sorted(got["dropped"]) == ["a", "bb"]


def test_the_last_fact_always_stays(tmp_path):
    got = ta.trim(_row(), ["aa", "b"], tmp_path, FakeProve(set()))
    assert got["kept"] == ["b"] and got["dropped"] == ["aa"]


def test_an_answer_failing_the_one_step_check_is_marked(tmp_path):
    got = ta.trim(_row(), ["a"], tmp_path, FakeProve({"z"}))
    assert got["status"] == "fails" and got["full"] == "NOT_INDUCTIVE"
    assert got["kept"] == ["a"]


def test_an_undecided_check_changes_nothing(tmp_path):
    whole = ta.trim(_row(), ["a", "b"], tmp_path,
                    FakeProve({"a"}, {frozenset({"a", "b"}): "TIMEOUT"}))
    assert (whole["status"], whole["kept"]) == ("undecided", ["a", "b"])
    # a drop whose check ran out of time is not made
    one = ta.trim(_row(), ["a", "bb"], tmp_path,
                  FakeProve({"a"}, {frozenset({"a"}): "TIMEOUT"}))
    assert (one["status"], one["kept"]) == ("passes", ["a", "bb"])
    assert one["undecided_drops"] == 1


def test_copy_facts():
    regs = {"a", "b", "c"}
    assert ta.copy_fact("a == b", regs)
    assert ta.copy_fact("(a[3:0] == b[3:0])", regs)
    assert ta.copy_fact("a == ~b", regs)
    assert not ta.copy_fact("a == b + 1'b1", regs)
    assert not ta.copy_fact("a == 4'd3", regs)
    assert not ta.copy_fact("a == w", regs)          # w is not a register
    assert not ta.copy_fact("a <= b", regs)


def test_only_copies_is_flagged():
    assert ta.only_copies(["s == t"], V)
    assert not ta.only_copies(["s == t", "s <= 2'd3"], V)


def _files(tmp_path, answers, holdouts=None):
    pairs = tmp_path / "pairs.jsonl"
    holdouts = holdouts or [False] * len(answers)
    pairs.write_text("".join(
        json.dumps({"prompt": SOLVER_PROMPT.format(verilog=v),
                    "completion": json.dumps({"invariants": facts}),
                    "holdout": h}) + "\n"
        for (v, facts), h in zip(answers, holdouts)))
    corpus = tmp_path / "corpus.jsonl"
    corpus.write_text("".join(
        json.dumps({"id": f"d{i}", "verilog": v, "top_module": "top",
                    "invariants": facts}) + "\n"
        for i, (v, facts) in enumerate(answers)))
    return pairs, corpus


def _argv(tmp_path, pairs, corpus):
    return ["--pairs", str(pairs), "--corpus", str(corpus),
            "--out", str(tmp_path / "trimmed.jsonl"),
            "--log", str(tmp_path / "log.jsonl"), "--workers", "2"]


def _read(path):
    return [json.loads(l) for l in Path(path).read_text().splitlines()]


V2 = V.replace("output reg [1:0] s", "output reg [1:0] s, output wire u")
V3 = V.replace("assert (s == t)", "assert (t == s)")


def test_cli_writes_the_trimmed_file(tmp_path, monkeypatch, capsys):
    need = {key_of(V): {"s == t"}, key_of(V2): {"z"}, key_of(V3): {"q"}}
    tiers = {}

    def prove(row, invariants, work, depth=1, name=None):
        facts = set(invariants)
        if key_of(row["verilog"]) == key_of(V3) and facts == {"q", "r"}:
            return {"tier": "TIMEOUT"}
        return {"tier": "INDUCTIVE" if need[key_of(row["verilog"])] <= facts
                else "NOT_INDUCTIVE"}
    monkeypatch.setattr(ta, "prove", prove)
    pairs, corpus = _files(tmp_path, [(V, ["s <= 2'd3", "s == t"]),
                                      (V2, ["a"]), (V3, ["q", "r"])],
                           holdouts=[False, False, True])
    assert ta.main(_argv(tmp_path, pairs, corpus)) == 0
    out = _read(tmp_path / "trimmed.jsonl")
    # the failing answer is left out; the others keep order and holdout
    assert [json.loads(r["completion"])["invariants"] for r in out] == \
        [["s == t"], ["q", "r"]]
    assert [r["holdout"] for r in out] == [False, True]
    assert out[0]["prompt"] == SOLVER_PROMPT.format(verilog=V)
    log = {r["index"]: r for r in _read(tmp_path / "log.jsonl")}
    assert (log[0]["status"], log[0]["only_copies"]) == ("passes", True)
    assert log[1]["status"] == "fails" and log[2]["status"] == "undecided"
    text = capsys.readouterr().out
    assert "1 fail" in text and "left out" in text
    assert "1 ran out of time" in text and "0 broke" in text


def test_cli_checks_a_broken_check_again_on_a_rerun(tmp_path, monkeypatch,
                                                     capsys):
    tools = {"work": False}

    def prove(row, invariants, work, depth=1, name=None):
        return {"tier": "INDUCTIVE" if tools["work"] else "ERROR"}
    monkeypatch.setattr(ta, "prove", prove)
    pairs, corpus = _files(tmp_path, [(V, ["s == t", "s <= 2'd3"])])
    argv = _argv(tmp_path, pairs, corpus)
    assert ta.main(argv) == 0
    assert "1 broke" in capsys.readouterr().out
    (tmp_path / "trimmed.jsonl").unlink()
    tools["work"] = True
    assert ta.main(argv) == 0
    out = _read(tmp_path / "trimmed.jsonl")
    assert json.loads(out[0]["completion"])["invariants"] == ["s == t"]


def test_cli_check_only_keeps_every_fact(tmp_path, monkeypatch):
    monkeypatch.setattr(ta, "prove", lambda row, inv, work, depth=1, name=None:
                        {"tier": "INDUCTIVE" if "s == t" in inv
                         else "NOT_INDUCTIVE"})
    pairs, corpus = _files(tmp_path, [(V, ["s <= 2'd3", "s == t"]),
                                      (V2, ["a"])])
    argv = _argv(tmp_path, pairs, corpus)
    assert ta.main(argv + ["--check-only"]) == 0
    out = _read(tmp_path / "trimmed.jsonl")
    assert [json.loads(r["completion"])["invariants"] for r in out] == \
        [["s <= 2'd3", "s == t"]]
    # the same log without --check-only: the answers are trimmed this time
    (tmp_path / "trimmed.jsonl").unlink()
    assert ta.main(argv) == 0
    out = _read(tmp_path / "trimmed.jsonl")
    assert json.loads(out[0]["completion"])["invariants"] == ["s == t"]


def test_cli_resumes_and_never_writes_over(tmp_path, monkeypatch):
    calls = []

    def prove(row, invariants, work, depth=1, name=None):
        calls.append(1)
        return {"tier": "INDUCTIVE"}
    monkeypatch.setattr(ta, "prove", prove)
    pairs, corpus = _files(tmp_path, [(V, ["s == t"]), (V2, ["s == t"])])
    argv = _argv(tmp_path, pairs, corpus)
    assert ta.main(argv) == 0
    n = len(calls)
    assert ta.main(argv) == 2                   # --out exists: refused
    (tmp_path / "trimmed.jsonl").unlink()
    assert ta.main(argv) == 0                   # every pair is in the log
    assert len(calls) == n


def test_cli_stops_on_a_design_it_cannot_find(tmp_path, monkeypatch):
    monkeypatch.setattr(ta, "prove", lambda *a, **k: pytest.fail("checked"))
    pairs, _ = _files(tmp_path, [(V, ["s == t"])])
    other = tmp_path / "other_corpus.jsonl"
    other.write_text(json.dumps({"id": "x", "verilog": V2,
                                 "top_module": "top"}) + "\n")
    assert ta.main(_argv(tmp_path, pairs, other)) == 2
    assert not (tmp_path / "trimmed.jsonl").exists()


# --- the real 1-step check (run after hwtools) ---

@pytest.mark.skipif(not sby_available(),
                    reason="sby not on PATH - activate hwtools first")
def test_a_true_but_unneeded_fact_is_trimmed_by_the_real_check(tmp_path):
    got = ta.trim(_row(), ["s <= 2'd3", "s == t"], tmp_path, ta.prove)
    assert got["status"] == "passes"
    assert got["kept"] == ["s == t"] and got["dropped"] == ["s <= 2'd3"]
