"""The judge's refused tries turned into repair examples (18 Dec 2026,
from the training-data review he pasted: "turn repair-loop runs into
training examples (wrong facts + counterexample -> fixed facts)").

The proofs are faked here, except in the last test, which needs sby.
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

import repair_pairs_from_judge_tries as rp                       # noqa: E402
from all_designs import key_of                                   # noqa: E402
from build_sft import REPAIR_PROMPT                              # noqa: E402
from oracle.sby import sby_available                             # noqa: E402
from solver_baseline import SOLVER_PROMPT                        # noqa: E402

# the property (s == 3 means t == 3) needs the fact s == t
V = """module top(input clk, output reg [1:0] s);
    reg [1:0] t;
    initial begin s = 2'd0; t = 2'd0; end
    always @(posedge clk) begin s <= s + 2'd1; t <= t + 2'd1; end
    always @(posedge clk) assert (s != 2'd3 || t == 2'd3);
endmodule
"""
W = V.replace("output reg [1:0] s", "output reg [1:0] s, output wire u")
RIGHT = ["s == t"]
FALSE_FACT = ["t == 2'd0"]
WEAK = ["s <= 2'd3"]


def _design(i, v, facts=RIGHT):
    return {"id": i, "verilog": v, "top_module": "top", "invariants": facts}


def _try(i, v, t, facts, tier):
    return {"id": i, "key": key_of(v), "try": t, "solver_invariants": facts,
            "tier": tier, "solved": tier == "PROVEN"}


class Fake:
    """prove_true answers by the facts, as the real checks do: a fact
    false from step 1 on is FALSE only when the run from reset is longer
    than 1 step (at depth 1 the step check catches it); prove passes
    `good` answers."""

    def __init__(self, good=(tuple(RIGHT),), true=None):
        self.good = {tuple(g) for g in good}
        self.true = true or {}
        self.calls = []

    def prove_true(self, row, invariants, work, depth=1, name=None):
        self.calls.append(("prove_true", depth, list(invariants)))
        got = self.true.get(tuple(invariants))
        if got:
            return dict(got, trace=got.get("trace"))
        if invariants == FALSE_FACT:
            return {"tier": "FALSE" if depth > 1 else "NOT_INDUCTIVE",
                    "fact": "t == 2'd0",
                    "trace": "step 0: s=0 t=0\nstep 1: s=1 t=1"}
        if invariants == WEAK and depth == 1:
            return {"tier": "NOT_INDUCTIVE", "fact": None,
                    "trace": "step 0: s=2 t=0\nstep 1: s=3 t=1"}
        return {"tier": "PROVEN", "fact": None, "trace": None}

    def prove(self, row, invariants, work, depth=1, name=None):
        self.calls.append(("prove", list(invariants)))
        assert depth == 1
        return {"tier": "INDUCTIVE" if tuple(invariants) in self.good
                else "NOT_INDUCTIVE"}


def _files(tmp_path, designs, tries):
    corpus, log = tmp_path / "corpus.jsonl", tmp_path / "tries.jsonl"
    corpus.write_text("".join(json.dumps(d) + "\n" for d in designs))
    log.write_text("".join(json.dumps(t) + "\n" for t in tries))
    return corpus, log


def _run(tmp_path, monkeypatch, fake, designs, tries, *extra):
    monkeypatch.setattr(rp, "prove_true", fake.prove_true)
    monkeypatch.setattr(rp, "prove", fake.prove)
    corpus, log = _files(tmp_path, designs, tries)
    out = tmp_path / "repairs.jsonl"
    code = rp.main(["--tries", str(log), "--corpus", str(corpus),
                    "--out", str(out), "--workers", "2", *extra])
    return code, out


def _read(path):
    return [json.loads(l) for l in Path(path).read_text().splitlines()]


def test_the_spinner_takes_a_status_line_that_changes():
    assert rp.Spinner(lambda: "repair examples: 1/4 designs").text() == \
        "repair examples: 1/4 designs"


def test_a_false_fact_and_a_weak_answer_become_repair_pairs(tmp_path,
                                                            monkeypatch):
    tries = [_try("d0", V, 0, RIGHT, "PROVEN"),
             _try("d0", V, 1, FALSE_FACT, "FALSE"),
             _try("d0", V, 2, WEAK, "NOT_INDUCTIVE"),
             _try("d0", V, 3, [], "MALFORMED"),
             _try("d0", V, 4, ["s == t + 1"], "TIMEOUT")]
    code, out = _run(tmp_path, monkeypatch, Fake(), [_design("d0", V)],
                     tries)
    assert code == 0
    got = _read(out)
    assert [(r["id"], r["try"], r["fix_from"]) for r in got] == \
        [("d0", 1, "judge try 0"), ("d0", 2, "judge try 0")]
    assert got[0]["prompt"] == REPAIR_PROMPT.format(
        base=SOLVER_PROMPT.format(verilog=V),
        attempt=json.dumps({"invariants": FALSE_FACT}),
        diagnosis="`t == 2'd0` is false: a run from reset breaks it",
        cti="step 0: s=0 t=0\nstep 1: s=1 t=1")
    assert "breaks the property one step later" in got[1]["prompt"]
    assert got[0]["completion"] == json.dumps({"invariants": RIGHT})
    assert all(r["holdout"] is False for r in got)


def test_the_planted_answer_is_the_fix_when_the_judge_never_solved(
        tmp_path, monkeypatch):
    _, out = _run(tmp_path, monkeypatch, Fake(), [_design("d0", V)],
                  [_try("d0", V, 0, FALSE_FACT, "FALSE")])
    assert [r["fix_from"] for r in _read(out)] == ["planted"]


def test_no_pair_without_a_fix_that_passes_the_one_step_check(
        tmp_path, monkeypatch):
    _, out = _run(tmp_path, monkeypatch, Fake(good=()), [_design("d0", V)],
                  [_try("d0", V, 0, RIGHT, "PROVEN"),
                   _try("d0", V, 1, FALSE_FACT, "FALSE")])
    assert _read(out) == []


def test_a_try_the_check_passes_or_cannot_judge_is_no_lesson(
        tmp_path, monkeypatch):
    fake = Fake(true={("a",): {"tier": "PROVEN"},
                      ("b",): {"tier": "BAD_FACT", "fact": "b"},
                      ("c",): {"tier": "TIMEOUT"}})
    tries = [_try("d0", V, t, [f], "NOT_INDUCTIVE")
             for t, f in enumerate("abc")]
    _, out = _run(tmp_path, monkeypatch, fake, [_design("d0", V)], tries)
    assert _read(out) == []


def test_the_same_wrong_answer_counts_once_and_the_cap(tmp_path,
                                                       monkeypatch):
    tries = [_try("d0", V, 0, FALSE_FACT, "FALSE"),
             _try("d0", V, 1, [" t==2'd0 "], "FALSE"),
             _try("d0", V, 2, WEAK, "NOT_INDUCTIVE")]
    fake = Fake(true={(" t==2'd0 ",): {"tier": "FALSE", "fact": "t==2'd0"}})
    _, out = _run(tmp_path, monkeypatch, fake, [_design("d0", V)], tries)
    assert [r["try"] for r in _read(out)] == [0, 2]
    out.unlink()
    _, out = _run(tmp_path, monkeypatch, fake, [_design("d0", V)], tries,
                  "--max-per-design", "1")
    assert [r["try"] for r in _read(out)] == [0]


def test_a_try_on_another_version_is_left_out(tmp_path, monkeypatch):
    _, out = _run(tmp_path, monkeypatch, Fake(), [_design("d0", V)],
                  [_try("d0", W, 0, FALSE_FACT, "FALSE")])
    assert _read(out) == []


def test_never_writes_over_and_stops_on_an_unknown_design(tmp_path,
                                                          monkeypatch):
    code, out = _run(tmp_path, monkeypatch, Fake(), [_design("d0", V)],
                     [_try("dX", V, 0, FALSE_FACT, "FALSE")])
    assert code == 2 and not out.exists()
    out.write_text("keep me\n")
    code, _ = _run(tmp_path, monkeypatch, Fake(), [_design("d0", V)],
                   [_try("d0", V, 0, FALSE_FACT, "FALSE")])
    assert code == 2 and out.read_text() == "keep me\n"


# --- the real checks (run after hwtools) ---

@pytest.mark.skipif(not sby_available(),
                    reason="sby not on PATH - activate hwtools first")
def test_the_real_checks_name_the_broken_fact(tmp_path):
    row = {"verilog": V, "top_module": "top"}
    diagnosis, cti = rp.diagnose(row, FALSE_FACT, tmp_path)
    assert diagnosis == "`t == 2'd0` is false: a run from reset breaks it"
    assert cti
    diagnosis, _ = rp.diagnose(row, WEAK, tmp_path)
    assert diagnosis == ("a state where every fact and the property hold "
                         "breaks the property one step later")
    assert rp.diagnose(row, RIGHT, tmp_path) is None
    assert rp.prove(row, RIGHT, tmp_path, depth=1)["tier"] == "INDUCTIVE"
