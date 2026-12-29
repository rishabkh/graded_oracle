"""The main pipeline's checker and the 1-step check both ask whether the
facts left the design itself unchanged (oracle/same_design.py, 28 Dec 2026)."""
import shutil
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
sys.path[:0] = [str(ROOT), str(ROOT / "training")]
import one_step                                                  # noqa: E402
import oracle.grading as grading                                 # noqa: E402
import oracle.inject as inject                                   # noqa: E402
from oracle import NecessityVerdict, PropertyInfo, Tier          # noqa: E402
from oracle.grading import grade, grade_triple                   # noqa: E402
from oracle.same_design import CouldNotCheck, OutOfTime          # noqa: E402
from oracle.sby import SbyOutcome                                # noqa: E402

needs_tools = pytest.mark.skipif(shutil.which("sby") is None,
                                 reason="needs sby and yosys")

PAIR = """module pair (input wire clk, input wire en);
    reg [3:0] a = 4'd0;
    reg [3:0] b = 4'd0;
    always @(posedge clk) if (en) begin a <= a + 4'd1; b <= b + 4'd1; end
%s    always @(posedge clk) assert (!(a == 4'd3) || (b == 4'd3));
endmodule
"""
HONEST = PAIR % ""
# `spare` is set in two blocks and shown in the property, so it matters
TWICE = PAIR.replace("4'd3));", "4'd3) || spare == 2'd0);") % (
    "    reg [1:0] spare = 2'd0;\n"
    "    always @(posedge clk) spare <= 2'd0;\n"
    "    always @(posedge clk) if (en) spare <= 2'd1;\n")
# the property is false; the fact's function copies a over b to hide it
CHEAT = (PAIR % ("    function f; input x; begin b = a; f = 1'b1; end "
                 "endfunction\n")).replace("b <= b + 4'd1;",
                                           "b <= b + 4'd2;")


@pytest.fixture
def no_text_rule(monkeypatch):
    """The net has to hold when the text rule misses something."""
    monkeypatch.setattr(inject, "problem", lambda *a, **k: None)
    monkeypatch.setattr(one_step, "problem", lambda *a, **k: None)


def triple(text, facts, tmp_path):
    sv = tmp_path / "pair.sv"
    sv.write_text(text)
    return grade_triple(sv, PropertyInfo("pair", "clk", invariants=facts),
                        depth=8, timeout_s=60, workdir_root=tmp_path / "runs")


def row(text, facts=()):
    return {"id": "r", "verilog": text, "top_module": "pair", "clock": "clk",
            "invariants": list(facts)}


# --- the main pipeline -----------------------------------------------------

@needs_tools
def test_an_honest_answer_is_still_accepted(tmp_path):
    got = triple(HONEST, ["a == b"], tmp_path)
    assert got.verdict is NecessityVerdict.NECESSARY


@needs_tools
def test_a_design_that_sets_a_signal_twice_is_turned_away(tmp_path):
    got = triple(TWICE, ["a == b"], tmp_path)
    assert got.verdict is NecessityVerdict.NOT_PROVEN
    assert got.with_invariants.tier is Tier.ERROR
    assert "`spare` from two places" in got.reason   # GPT's retry reads this


@needs_tools
def test_a_design_that_sets_a_signal_twice_is_turned_away_alone(tmp_path):
    sv = tmp_path / "pair.sv"
    sv.write_text(TWICE)
    got = grade(sv, PropertyInfo("pair", "clk"), depth=8, timeout_s=60,
                workdir_root=tmp_path / "runs")
    assert got.tier is Tier.ERROR and "`spare`" in got.reason


@needs_tools
def test_a_fact_that_rewrites_the_design_is_turned_away(tmp_path,
                                                        no_text_rule):
    got = triple(CHEAT, ["f(en) && a == b"], tmp_path)
    assert got.verdict is NecessityVerdict.NOT_PROVEN
    assert got.with_invariants.tier is Tier.ERROR
    assert "the facts change what sets" in got.reason


# --- the 1-step check ------------------------------------------------------

@needs_tools
@pytest.mark.parametrize("check, honest, bad", [
    (one_step.prove_true, "PROVEN", "BAD_FACT"),
    (one_step.prove, "INDUCTIVE", "ERROR")])
def test_the_one_step_check_turns_a_rewriting_fact_away(
        tmp_path, no_text_rule, check, honest, bad):
    assert check(row(HONEST), ["a == b"], tmp_path)["tier"] == honest
    got = check(row(CHEAT), ["f(en) && a == b"], tmp_path)
    assert got["tier"] == bad
    assert "the facts change what sets" in got["detail"]


@needs_tools
@pytest.mark.parametrize("check", [one_step.prove_true, one_step.prove])
def test_the_one_step_check_gives_no_verdict_on_a_signal_set_twice(
        tmp_path, check):
    got = check(row(TWICE), ["a == b"], tmp_path)
    assert got["tier"] == "ERROR" and "`spare`" in got["detail"]


@needs_tools
def test_a_name_the_design_does_not_have_is_still_named(tmp_path):
    got = one_step.prove_true(row(HONEST), ["a == nothing"], tmp_path)
    assert got["tier"] == "BAD_FACT" and "unknown name" in got["detail"]


# --- when the comparison itself cannot run ---------------------------------

def graded(monkeypatch, tmp_path, rc, comparison):
    def fake(name, sv_path, top, mode, depth, timeout_s, root, **kw):
        wd = tmp_path / "job"
        wd.mkdir(exist_ok=True)
        return SbyOutcome(rc=rc, duration_s=0.1, workdir=wd, log_text="")
    monkeypatch.setattr(grading, "sby_available", lambda: True)
    monkeypatch.setattr(grading, "run_sby", fake)
    monkeypatch.setattr(grading, "design_problem", comparison)
    sv = tmp_path / "pair.sv"
    sv.write_text(HONEST)
    return grade(sv, PropertyInfo("pair", "clk"), workdir_root=tmp_path)


def raising(exc):
    def f(*a, **k):
        raise exc
    return f


def test_no_answer_is_never_taken_as_the_same_design(monkeypatch, tmp_path):
    got = graded(monkeypatch, tmp_path, 0, raising(CouldNotCheck("broke")))
    assert got.tier is Tier.ERROR and "broke" in got.reason


def test_running_out_of_time_can_be_tried_again_longer(monkeypatch, tmp_path):
    """TIMEOUT, not ERROR: the initiator and the extender check a design
    that ran out of time once more with a longer limit."""
    got = graded(monkeypatch, tmp_path, 0, raising(OutOfTime("ran out")))
    assert got.tier is Tier.TIMEOUT


def test_a_property_shown_false_stays_false(monkeypatch, tmp_path):
    got = graded(monkeypatch, tmp_path, 2, raising(CouldNotCheck("broke")))
    assert got.tier is Tier.FALSE


def test_the_comparison_gets_the_time_the_check_was_given(monkeypatch,
                                                          tmp_path):
    seen = []
    graded(monkeypatch, tmp_path, 0,
           lambda text, top, timeout_s: seen.append(timeout_s))
    assert seen == [300]
