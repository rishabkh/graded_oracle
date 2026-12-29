"""GPT solving rounds on real stuck proofs (21 Dec 2026, step 5 of the
real-blocks plan). A model writes facts for a stuck block; our checker
(the 1-step rule, start included) replies; the model tries again. Most
tests use text only; the ones marked real_tools need sby (hwtools).
"""
import json
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
for _p in (ROOT, ROOT / "initiator", ROOT / "training", ROOT / "real_blocks"):
    sys.path.insert(0, str(_p))

import solving_rounds as sr                                      # noqa: E402
import stuck_proofs as sp                                        # noqa: E402
from oracle.sby import sby_available                             # noqa: E402

real_tools = pytest.mark.skipif(not sby_available(), reason="needs sby (hwtools)")

TOP = """\
module top(input wire i_clk, output reg [3:0] o_count);
\tinitial o_count = 0;
\talways @(posedge i_clk)
\tif (o_count == 4'd5)
\t\to_count <= 0;
\telse
\t\to_count <= o_count + 1;
`ifdef\tFORMAL
\talways @(*)
\t\tassert(o_count != 4'd12);
`endif
endmodule
"""

SUB = """\
module sub(input wire i_clk, output reg o_x);
\tinitial o_x = 0;
\talways @(posedge i_clk)
\t\to_x <= !o_x;
endmodule
"""


def fact(expr, module="top", clock=None, guard=None):
    return {"module": module, "clock": clock, "guard": guard, "expr": expr}


# ---- which facts can be used, before anything runs

def test_the_modules_of_a_block_are_found_in_its_files():
    files = {"top.v": TOP, "sub.v": SUB + "// module ghost(;\n"}
    assert sr.modules_in(files) == {"top": "top.v", "sub": "sub.v"}


@pytest.mark.parametrize("f, why", [
    (fact("o_count <= 4'd5"), None),
    (fact("$past(o_count) != 4'd5 || o_count == 0", clock="i_clk",
          guard="f_past_valid"), None),
    (fact("$signed(o_count) >= 0 && $onehot0(o_count)"), None),
    (fact("o_count <= 4'd5", module="nowhere"), "no module named nowhere"),
    (fact(""), "empty"),
    (fact("o_count <= 5); o_count <= 0; assert(1"), "one expression"),
    (fact("(o_count <= 5"), "brackets"),
    (fact("$past(o_count) == 4'd4"), "needs a clock"),
    (fact("o_count == 4'd4", clock="posedge i_clk"), "clock"),
    # the shared fact rule (oracle/fact_rule.py, 23 Dec 2026): the design's
    # named constants are fine, macro commands and statements are not
    (fact("o_count == `WIDTH"), None),
    (fact("o_count == 0 `ifdef NEVER"), "`ifdef"),
    (fact("assume(o_count == 0)"), "assume"),
    (fact("o_count == 0", guard="(* anyconst *) o_count"), "(*"),
    # 21 Dec 2026 review: $initstate is 1 in the reset state only, and the
    # step half of the check sets it to 0, so a fact built on it "proved"
    # any block
    (fact("$initstate"), "$initstate"),
    (fact("1'b0", guard="!$initstate"), "$initstate"),
    (fact("o_count == $anyseq"), "$anyseq"),
    (fact("o_count <= 4'd5 &&\n o_count != 4'd7"), "one line"),
    # 21 Dec 2026: "(o_count = 4'd0) == 4'd0" rewrote the counter and "proved"
    # the toy; a fact may only read
    (fact("(o_count = 4'd0) == 4'd0"), "assign"),
    (fact("o_count++ < 4'd15"), "assign"),
    (fact("(o_count += 4'd1) != 4'd12"), "assign"),
    (fact("o_count == 0", guard="(o_count <<= 1) != 0"), "assign"),
    (fact("o_count <= 4'd5 && o_count >= 0 && o_count != 4'd7 && o_count === o_count "
          "&& o_count !== 4'd9 && (o_count ==? 4'b01??) == (o_count[3:2] == 2'b01)"), None),
])
def test_a_fact_is_one_expression_in_a_known_module(f, why):
    got = sr.fact_problem(f, {"top": "top.v"})
    if why is None:
        assert got is None
    else:
        assert got and why in got


def test_a_fact_calling_a_function_that_writes_is_refused_in_any_part():
    # 27 Dec 2026: the function may sit in any of the block's files
    files = {"top.v": "module top; endmodule\n",
             "lib.v": "module lib; reg [3:0] o_count;\nfunction f; input x; begin "
                      "o_count = 0; f = 1; end endfunction\nendmodule\n"}
    for f in (fact("f(1'b1)"), fact("o_count == 0", guard="f(1'b1)")):
        assert sr.fact_problem(f, {"top": "top.v"}) is None
        assert "'o_count'" in sr.fact_problem(f, {"top": "top.v"}, files)


def test_the_model_is_told_the_shared_fact_rule_without_names_inside_instances():
    # 23 Dec 2026: the shared rule's own words say "a.b for a signal inside
    # an instance" (the benchmark's tool reads those); sby cannot, and every
    # fact GPT wrote that could not be used was such a name
    from oracle.fact_rule import description
    assert description(inside_instances=False) in sr.SYSTEM
    assert "a.b" not in sr.SYSTEM
    assert "cannot reach inside an instance" in sr.SYSTEM
    # 24 Dec 2026: a name inside the module's own named generate block
    # works (a proven answer on 23 Dec used one), so it is not ruled out
    assert "generate block" in sr.SYSTEM
    # where a checker's values can be found instead
    assert "wires" in sr.SYSTEM and "checker's own module" in sr.SYSTEM


def test_a_fact_written_over_several_lines_is_put_on_one():
    got = sr.clean_fact({"module": " top ", "clock": "", "guard": "  ",
                         "expr": "o_count <= 4'd5 &&\n\t o_count != 4'd7 "})
    assert got == fact("o_count <= 4'd5 && o_count != 4'd7")


def test_facts_go_before_their_modules_endmodule_and_their_lines_are_known():
    files = {"top.v": TOP, "sub.v": SUB}
    facts = [fact("o_count <= 4'd5"), fact("o_x == 1'b0", module="sub",
                                           clock="i_clk", guard="!o_x")]
    out, where = sr.insert_facts(files, facts, round_no=2)
    assert out["top.v"].startswith(TOP[:TOP.index("endmodule")])
    assert out["top.v"].rstrip().endswith("endmodule")
    assert "\talways @(*)\n\t\tassert(o_count <= 4'd5);\n" in out["top.v"]
    assert "\talways @(posedge i_clk)\n\tif (!o_x)\n\t\tassert(o_x == 1'b0);\n" in out["sub.v"]
    for (name, line), k in where.items():
        assert "assert(" + facts[k]["expr"] + ");" in out[name].splitlines()[line - 1]
    assert sorted(where.values()) == [0, 1]


# ---- reading the checker's reply

LOG_PROVEN = """\
SBY  1:00:00 [job] summary: engine_0 (smtbmc yices) returned pass for basecase
SBY  1:00:00 [job] summary: engine_0 (smtbmc yices) returned pass for induction
SBY  1:00:00 [job] DONE (PASS, rc=0)
"""
LOG_FALSE = """\
SBY  1:00:00 [job] engine_0.basecase: ##   0:00:00  Assert failed in top: top.v:14.3-14.27 (_witness_.x)
SBY  1:00:00 [job] summary: engine_0 (smtbmc yices) returned FAIL for basecase
SBY  1:00:00 [job] summary:   failed assertion top._witness_.x at top.v:14.3-14.27
SBY  1:00:00 [job] DONE (FAIL, rc=2)
"""
# a run from reset names the step where the check broke (sby, 21 Dec 2026)
LOG_FALSE_LATER = """\
SBY  1:00:00 [job] summary: engine_0 (smtbmc --basecase yices) returned FAIL for basecase
SBY  1:00:00 [job] summary:   failed assertion top._witness_.x at top.v:14.3-14.27 step 3
SBY  1:00:00 [job] DONE (FAIL, rc=2)
"""
LOG_STEP = """\
SBY  1:00:00 [job] summary: engine_0 (smtbmc yices) returned pass for basecase
SBY  1:00:00 [job] summary: engine_0 (smtbmc yices) returned FAIL for induction
SBY  1:00:00 [job] summary:   failed assertion top.chk._witness_.y at faxil_slave.v:178.4-178.42
SBY  1:00:00 [job] DONE (UNKNOWN, rc=4)
"""
LOG_INSIDE_A_NAMED_PART = """\
SBY  1:00:00 [job] engine_0.induction: ##   0:00:00  Assert failed in top.\\GEN.chk : faxil_master.v:485.4-485.42 (_witness_.z)
SBY  1:00:00 [job] summary: engine_0 (smtbmc yices) returned pass for basecase
SBY  1:00:00 [job] summary: engine_0 (smtbmc yices) returned FAIL for induction
SBY  1:00:00 [job] summary:   failed assertion top.\\GEN.chk ._witness_.z at faxil_master.v:485.4-485.42
SBY  1:00:00 [job] DONE (UNKNOWN, rc=4)
"""
LOG_UNKNOWN_NAME = """\
SBY  1:00:00 [job] base: top.v:14: Warning: Identifier `\\o_cnt' is implicitly declared.
SBY  1:00:00 [job] DONE (PASS, rc=0)
"""
LOG_SYNTAX = """\
SBY  1:00:00 [job] base: top.v:14: ERROR: syntax error, unexpected ')'
SBY  1:00:00 [job] DONE (ERROR, rc=16)
"""


@pytest.mark.parametrize("log, tier, fact_k, at", [
    (LOG_PROVEN, "PROVEN", None, None),
    (LOG_FALSE, "FALSE", 0, "top.v:14"),
    (LOG_FALSE_LATER, "FALSE", 0, "top.v:14"),
    (LOG_STEP, "NOT_INDUCTIVE", None, "faxil_slave.v:178"),
    (LOG_INSIDE_A_NAMED_PART, "NOT_INDUCTIVE", None, "faxil_master.v:485"),
    (LOG_UNKNOWN_NAME, "BAD_FACT", 0, "top.v:14"),
    (LOG_SYNTAX, "BAD_FACT", 0, "top.v:14"),
])
def test_the_checkers_log_says_what_happened_and_to_which_fact(log, tier, fact_k, at):
    got = sr.read_reply(log, {("top.v", 14): 0})
    assert (got["tier"], got["fact"], got["at"]) == (tier, fact_k, at)


def test_the_run_from_reset_passes_or_names_the_fact_and_the_step():
    passed = ("SBY  1:00:00 [job] summary: engine_0 (smtbmc --basecase yices) "
              "returned pass for basecase\nSBY  1:00:00 [job] DONE (UNKNOWN, rc=4)\n")
    assert sr.read_from_reset(passed, {})["tier"] == "PASS"
    got = sr.read_from_reset(LOG_FALSE_LATER, {("top.v", 14): 0})
    assert (got["tier"], got["fact"], got["at"], got["step"]) == ("FALSE", 0, "top.v:14", 3)
    assert sr.read_from_reset(LOG_SYNTAX, {("top.v", 14): 0})["tier"] == "BAD_FACT"
    assert sr.read_from_reset("SBY  1:00:00 [job] DONE (ERROR, rc=16)\n", {})["tier"] == "ERROR"


def test_the_word_timeout_in_the_settings_is_not_a_time_out():
    log = ("SBY  1:00:00 [job] smtbmc options: timeout 120\n"
           "SBY  1:00:00 [job] base: ERROR: Found 2 problems in 'check -assert'.\n"
           "SBY  1:00:00 [job] DONE (ERROR, rc=16)\n")
    assert sr.read_reply(log, {})["tier"] == "ERROR"
    assert sr.read_reply("SBY  1:00:00 [job] DONE (TIMEOUT, rc=8)\n", {})["tier"] == "TIMEOUT"


def test_a_check_that_could_not_run_reports_its_error_lines_not_the_closing_numbers():
    log = ("SBY  1:00:00 [job] engine_0.induction: ERROR: the solver stopped\n"
           "SBY  1:00:00 [job] DONE (ERROR, rc=16)\n"
           "End of script. Logfile hash: 0123abcd\nTime spent: 98% 2x read_verilog\n")
    got = sr.read_reply(log, {})
    assert got["tier"] == "ERROR"
    assert "the solver stopped" in got["detail"] and "Logfile hash" not in got["detail"]


def test_an_unknown_name_is_named_plainly_when_the_file_forbids_new_names():
    # files that start with `default_nettype none make it an error
    log = ("SBY  1:00:00 [job] base: top.v:14: ERROR: Identifier `\\o_cnt' is implicitly "
           "declared and `default_nettype is set to none.\n")
    got = sr.read_reply(log, {("top.v", 14): 0})
    assert (got["tier"], got["fact"]) == ("BAD_FACT", 0)
    assert "`o_cnt'" in got["detail"] and "\\" not in got["detail"]


def test_an_unknown_name_outside_the_facts_is_not_blamed_on_them():
    log = LOG_UNKNOWN_NAME.replace("top.v:14", "top.v:3")
    assert sr.read_reply(log, {("top.v", 14): 0})["tier"] == "PROVEN"


@pytest.mark.parametrize("log", [
    ("SBY  1:00:00 [job] base: top.v:14: ERROR: Identifier `\\faxil.f_past_valid' is "
     "implicitly declared and `default_nettype is set to none.\n"),
    "SBY  1:00:00 [job] base: top.v:14: Warning: Identifier `\\faxil.f_past_valid' is "
    "implicitly declared.\nSBY  1:00:00 [job] DONE (PASS, rc=0)\n",
])
def test_a_name_inside_an_instance_is_explained_in_plain_words(log):
    # 23 Dec 2026: GPT was shown yosys's "implicitly declared" and tried
    # another name with a dot, five rounds running
    got = sr.read_reply(log, {("top.v", 14): 0})
    assert (got["tier"], got["fact"]) == ("BAD_FACT", 0)
    assert "faxil.f_past_valid" in got["detail"]
    assert "inside the instance faxil" in got["detail"]
    assert "cannot reach inside an instance" in got["detail"]
    assert "implicitly declared" not in got["detail"]


LOG_THREE_FAILED = """\
SBY  1:00:00 [job] summary: engine_0 (smtbmc yices) returned pass for basecase
SBY  1:00:00 [job] summary: engine_0 (smtbmc yices) returned FAIL for induction
SBY  1:00:00 [job] summary:   failed assertion top._witness_.a at top.v:14.3-14.27
SBY  1:00:00 [job] summary:   failed assertion top.chk._witness_.y at faxil_slave.v:178.4-178.42
SBY  1:00:00 [job] summary:   failed assertion top._witness_.b at top.v:17.3-17.27
SBY  1:00:00 [job] DONE (UNKNOWN, rc=4)
"""


def test_every_fact_that_broke_is_named_not_only_the_first():
    got = sr.read_reply(LOG_THREE_FAILED, {("top.v", 14): 0, ("top.v", 17): 2})
    assert (got["tier"], got["fact"], got["broke"]) == ("NOT_INDUCTIVE", 0, [0, 2])
    assert sr.read_reply(LOG_STEP, {("top.v", 14): 0})["broke"] == []


# ---- the failing run as text

VCD = """\
$var integer 32 t smt_step $end
$scope module top $end
$var wire 4 a o_count $end
$var wire 1 b i_clk $end
$scope module _witness_ $end
$var wire 1 c anyinit_procdff_1 $end
$upscope $end
$var wire 8 m mem<000> $end
$scope module chk $end
$var wire 4 d o_count $end
$scope module GEN $end
$var wire 3 e f_count $end
$upscope $end
$upscope $end
$upscope $end
$enddefinitions $end
#0
b0 t
b1011 a
1b
0c
bxxxxxxxx m
b1011 d
b010 e
#5
b1 t
b1100 a
b1100 d
b011 e
#10
"""


def test_the_failing_run_shows_each_signal_with_its_path_from_start_to_failure(tmp_path):
    vcd = tmp_path / "trace_induct.vcd"
    vcd.write_text(VCD)
    assert sr.trace_text(vcd).splitlines() == [
        "o_count: 4'hb -> 4'hc",
        "i_clk: 1 -> 1",
        "mem<000>: x -> x",                # a memory word the tool left unset
        "chk.GEN.f_count: 3'h2 -> 3'h3",   # the checker's copy of o_count is dropped
    ]
    short = sr.trace_text(vcd, cap=40)
    assert short.startswith("o_count: 4'hb -> 4'hc\ni_clk: 1 -> 1\n")
    assert short.endswith("(2 more signals not shown)\n")


# ---- what the model is shown

ROW = {"block": "top", "task": "prf", "use": "train",
       "stuck_files": {"top.v": TOP}, "checker_texts": {"fchk.v": "module fchk; endmodule\n"},
       "config_local": "[options]\nmode prove\ndepth 4\n\n[engines]\nsmtbmc\n\n"
                       "[script]\nread -formal top.v fchk.v\nprep -top top\n\n"
                       "[files]\ntop.v\nfchk.v\n",
       "author_helpers_side_test_only": [{"text": "assert(o_count <= 4'd5);"}]}


def test_the_first_round_shows_the_block_and_the_checkers_and_no_author_answer():
    system, user = sr.build_prompt(ROW, [], None)
    assert "top.v" in user and TOP in user and "module fchk;" in user
    assert "read -formal top.v fchk.v\nprep -top top\n" in user
    assert "depth 4" not in user
    assert "o_count <= 4'd5" not in system + user
    assert "JSON" in system + user


def test_a_later_round_shows_the_facts_so_far_and_the_reply():
    reply = {"tier": "NOT_INDUCTIVE", "fact": None, "at": "top.v:10",
             "check": "assert(o_count != 4'd12);", "trace": "o_count = 4'hb",
             "detail": None}
    _, user = sr.build_prompt(ROW, [fact("o_count != 4'd11")], reply)
    assert "o_count != 4'd11" in user
    assert "assert(o_count != 4'd12);" in user and "o_count = 4'hb" in user


def test_a_fact_broken_later_in_a_run_from_reset_says_at_which_step():
    reply = {"tier": "FALSE", "fact": 0, "at": "top.v:14", "step": 3,
             "check": "assert(o_count != 4'd2);", "trace": "o_count: 4'h0 -> 4'h2",
             "detail": None}
    _, user = sr.build_prompt(ROW, [fact("o_count != 4'd2")], reply)
    assert "step 3" in user and "o_count: 4'h0 -> 4'h2" in user


def test_a_check_that_could_not_run_shows_the_tools_words():
    reply = {"tier": "ERROR", "fact": None, "at": None, "check": None, "trace": None,
             "detail": "ERROR: Found 2 problems in 'check -assert'."}
    _, user = sr.build_prompt(ROW, [fact("o_count != 4'd11")], reply)
    assert "could not run" in user and "Found 2 problems" in user


# ---- the rounds, with the checker replaced

def _fake_checker(monkeypatch, tiers, no_facts="NOT_INDUCTIVE"):
    """check_answer replaced: `no_facts` with no facts; with facts,
    `tiers` in order."""
    seq = iter(tiers)
    monkeypatch.setattr(sr, "check_answer", lambda row, facts, work, round_no=None: {
        "tier": next(seq) if facts else no_facts, "fact": None, "at": None,
        "detail": "the tool's words", "check": None, "trace": None, "seconds": 0.0})


def _never_asked(system, user):
    raise AssertionError("a model was asked")


def test_rounds_go_on_after_a_check_that_could_not_run(monkeypatch):
    _fake_checker(monkeypatch, ["ERROR", "PROVEN"])
    rounds = sr.solve(ROW, lambda s, u: ([fact("o_count <= 4'd5")], {}, "raw", "ok"),
                      Path("/nowhere"), max_rounds=3, say=lambda *a: None)
    assert [r["reply"]["tier"] for r in rounds] == ["ERROR", "PROVEN"]


@pytest.mark.parametrize("no_facts, retry", [
    ("PROVEN", False),      # not stuck: nothing to solve
    ("FALSE", False),       # a check of the block breaks from reset: facts cannot help
    ("ERROR", True),        # the check could not run: try again later
    ("TIMEOUT", True),
])
def test_no_model_is_asked_when_the_check_with_no_facts_is_not_a_plain_stuck_proof(
        monkeypatch, no_facts, retry):
    _fake_checker(monkeypatch, [], no_facts=no_facts)
    with pytest.raises(sr.Stopped) as e:
        sr.solve(ROW, _never_asked, Path("/nowhere"), say=lambda *a: None)
    assert (e.value.rounds, e.value.retry) == ([], retry)
    assert no_facts in e.value.why


def test_a_failure_in_the_middle_keeps_the_rounds_already_paid_for(monkeypatch):
    _fake_checker(monkeypatch, ["NOT_INDUCTIVE"])
    answers = iter([([fact("o_count != 4'd11")], {"input": 1, "output": 1}, "raw", "ok")])

    def ask(system, user):
        try:
            return next(answers)
        except StopIteration:
            raise RuntimeError("the API said no")
    with pytest.raises(sr.Stopped) as e:
        sr.solve(ROW, ask, Path("/nowhere"), max_rounds=3, say=lambda *a: None)
    assert [r["round"] for r in e.value.rounds] == [1] and e.value.retry
    assert "the API said no" in e.value.why


def test_an_answer_cut_off_at_its_length_limit_is_told_so(monkeypatch):
    _fake_checker(monkeypatch, [])
    seen = []

    def ask(system, user):
        seen.append(user)
        return None, {"input": 1, "output": 40000}, '{"facts": [{"mod', "length"
    rounds = sr.solve(ROW, ask, Path("/nowhere"), max_rounds=2, say=lambda *a: None)
    assert [(r["reply"]["tier"], r["stop"]) for r in rounds] == [
        ("NO_ANSWER", "length"), ("NO_ANSWER", "length")]
    assert "cut off" in seen[1] and "cut off" not in seen[0]


def test_held_out_blocks_are_never_solved():
    with pytest.raises(ValueError, match="held out"):
        sr.solve(dict(ROW, use="test"), None, Path("/nowhere"), say=lambda *a: None)


# ---- whole runs, with the checker and the models replaced

def _models(monkeypatch, answer):
    """make_ask with fake models: answer(model, user) -> facts, or raises.
    Returns the calls made, as (model, user)."""
    import os
    calls = []

    def make_ask(effort, max_tokens):
        def ask(system, user):
            model = os.environ["OPENAI_MODEL"]
            calls.append((model, user))
            return answer(model, user), {"input": 1000, "output": 100}, "raw", "ok"
        return ask
    monkeypatch.setattr(sr, "make_ask", make_ask)
    monkeypatch.setenv("LLM_PROVIDER", "openai")
    # a whole run counts the steps back after each round (24 Dec 2026); the
    # real count runs the tool, so these runs get a stand-in that counts nothing
    monkeypatch.setattr(sr, "look_back", lambda row, facts, work, **kw: _sb(
        None, stopped="not counted in this test"))
    return calls


def _proven_when(monkeypatch, good):
    """check_answer replaced: stuck with no facts, PROVEN for `good`."""
    monkeypatch.setattr(sr, "check_answer", lambda row, facts, work, round_no=None: {
        "tier": "PROVEN" if facts == good else "NOT_INDUCTIVE", "fact": None,
        "at": None, "detail": None, "check": None, "trace": None, "seconds": 0.0})


def _args(tmp_path, blocks, *extra):
    rows = tmp_path / "rows.jsonl"
    rows.write_text("".join(json.dumps(dict(ROW, block=b, keep=True)) + "\n"
                            for b in blocks))
    return ["--rows", str(rows), "--out", str(tmp_path / "out.jsonl"),
            "--calls", str(tmp_path / "calls.jsonl"), "--work", str(tmp_path / "work"),
            "--workers", "1", *extra]


def _records(tmp_path):
    return [json.loads(x) for x in (tmp_path / "out.jsonl").read_text().splitlines()]


def test_a_block_whose_model_call_fails_is_kept_for_a_rerun_and_the_rest_go_on(
        tmp_path, monkeypatch):
    good = [fact("o_count <= 4'd5")]
    _proven_when(monkeypatch, good)
    broken = {"on": True}

    def answer(model, user):
        if '"broken"' in user and broken["on"]:
            raise RuntimeError("the API said no")
        return good
    calls = _models(monkeypatch, answer)
    args = _args(tmp_path, ["broken", "fine"])
    sr.main(args)
    recs = _records(tmp_path)
    assert [(r["block"], r["solved"], r.get("retry")) for r in recs] == [
        ("broken", False, True), ("fine", True, None)]
    assert "the API said no" in recs[0]["stopped"]
    broken["on"] = False
    sr.main(args)                       # only the stopped block is asked again
    assert [u.count('"broken"') > 0 for _, u in calls] == [True, False, True]
    assert (_records(tmp_path)[-1]["block"], _records(tmp_path)[-1]["solved"]) == ("broken", True)


def test_a_rerun_goes_on_from_the_rounds_already_paid_for(tmp_path, monkeypatch):
    good = [fact("o_count <= 4'd5")]
    _proven_when(monkeypatch, good)
    answers = {"n": 0}

    def answer(model, user):
        answers["n"] += 1
        if answers["n"] == 1:
            return [fact("o_count != 4'd11")]
        if answers["n"] == 2:
            raise RuntimeError("the API said no")
        return good
    calls = _models(monkeypatch, answer)
    args = _args(tmp_path, ["top"])
    sr.main(args)
    assert [len(r["rounds"]) for r in _records(tmp_path)] == [1]
    sr.main(args)
    last = _records(tmp_path)[-1]
    assert (last["solved"], last["rounds_used"], last.get("stopped")) == (True, 2, None)
    assert len(calls) == 3              # round 1 was not paid for twice
    assert "o_count != 4'd11" in calls[2][1]    # round 2 still sees round 1's facts


def test_stopping_a_run_mid_block_keeps_every_round_already_paid_for(tmp_path, monkeypatch):
    # 23 Dec 2026: a block's record was written only when the block ended,
    # so stopping the run (Ctrl-C, a laptop that dies) lost its paid rounds
    good = [fact("o_count <= 4'd5")]
    _proven_when(monkeypatch, good)
    answers = {"n": 0}

    def answer(model, user):
        answers["n"] += 1
        if answers["n"] == 2:
            raise KeyboardInterrupt         # he presses Ctrl-C in round 2
        return [fact("o_count != 4'd11")] if answers["n"] == 1 else good
    calls = _models(monkeypatch, answer)
    args = _args(tmp_path, ["top"])
    with pytest.raises(KeyboardInterrupt):
        sr.main(args)
    # each round is saved as it happens, beside the records
    assert (tmp_path / "out_each_round.jsonl").exists()
    sr.main(args)
    last = _records(tmp_path)[-1]
    assert (last["solved"], last["rounds_used"], last.get("stopped")) == (True, 2, None)
    assert len(calls) == 3              # round 1 was not paid for twice
    assert "o_count != 4'd11" in calls[2][1]    # round 2 still sees round 1's facts


def test_an_answer_is_kept_when_the_run_stops_during_its_check(tmp_path, monkeypatch):
    good = [fact("o_count <= 4'd5")]
    stop = {"on": True}

    def check(row, facts, work, round_no=None):
        if facts and stop["on"]:
            raise KeyboardInterrupt         # stopped while the checker runs
        return {"tier": "PROVEN" if facts == good else "NOT_INDUCTIVE", "fact": None,
                "at": None, "detail": None, "check": None, "trace": None, "seconds": 0.0}
    monkeypatch.setattr(sr, "check_answer", check)
    calls = _models(monkeypatch, lambda model, user: good)
    args = _args(tmp_path, ["top"])
    with pytest.raises(KeyboardInterrupt):
        sr.main(args)
    stop["on"] = False
    sr.main(args)
    last = _records(tmp_path)[-1]
    assert (last["solved"], last["rounds_used"]) == (True, 1)
    assert len(calls) == 1              # paid for once, checked on the rerun


def test_a_stuck_model_call_is_cut_off_after_15_minutes_and_tried_once_more(monkeypatch):
    # 23 Dec 2026: on a sleeping laptop two calls hung about an hour each;
    # the 22 good calls that day took 22 seconds to 3 minutes
    import llm_client
    seen = {}

    def call_claude(**kw):
        seen.update(kw)
        return '{"facts": []}', {"input": 1, "output": 1}, "ok"
    monkeypatch.setattr(llm_client, "call_claude", call_claude)
    assert sr.make_ask("high", 100)("system", "user")[0] == []
    assert (seen["limit_s"], seen["retries"]) == (15 * 60, 1)


def test_each_round_and_each_record_count_the_names_reaching_inside_an_instance(
        tmp_path, monkeypatch):
    # the review of 23 Dec 2026: with the rule told, how often does GPT
    # still reach for a signal inside an instance? A name inside the
    # module's own named generate block (CHK.f_seen here) is readable and
    # not counted
    good = [fact("o_count <= 4'd5")]
    _proven_when(monkeypatch, good)
    answers = iter([[fact("chk.f_count == o_count", guard="chk.f_past_valid"),
                     fact("o_count != 4'd11"), fact("GEN.chk.f_count[1:0] != 2'd3"),
                     fact("CHK.f_seen || o_count == 0"), fact("CHK.inner.f_x == 0")],
                    [fact("CHK.f_seen || o_count == 0")], good])
    _models(monkeypatch, lambda model, user: next(answers))
    top = TOP.replace("`endif", "\tgenerate if (1) begin : CHK\n\t\treg f_seen;\n"
                                "\tend endgenerate\n`endif")
    args = _args(tmp_path, ["top"])[2:]
    rows = tmp_path / "rows_with_a_generate_block.jsonl"
    rows.write_text(json.dumps(dict(ROW, block="top", keep=True,
                                    stuck_files={"top.v": top})) + "\n")
    sr.main(args + ["--rows", str(rows)])
    rec = _records(tmp_path)[-1]
    assert [r["names_inside_instances"] for r in rec["rounds"]] == [
        ["CHK.inner.f_x", "GEN.chk.f_count", "chk.f_count", "chk.f_past_valid"], [], []]
    assert rec["rounds_reaching_inside_instances"] == 1


def test_the_second_model_gets_only_blocks_the_first_finished_without_solving(
        tmp_path, monkeypatch, capsys):
    good = [fact("o_count <= 4'd5")]
    _proven_when(monkeypatch, good)

    def answer(model, user):
        if '"stops"' in user and model == "gpt-6.2-sol":
            raise RuntimeError("the API said no")
        if '"easy"' in user or model == "gpt-6.3-astra":
            return good
        return [fact("o_count != 4'd11")]
    calls = _models(monkeypatch, answer)
    sr.main(_args(tmp_path, ["stops", "easy", "hard"], "--rounds", "2",
                  "--then", "gpt-6.3-astra"))
    astra = [u for m, u in calls if m == "gpt-6.3-astra"]
    assert len(astra) == 1 and '"hard"' in astra[0]
    assert "2 of 3 blocks proven" in capsys.readouterr().out


def test_a_paid_run_needs_the_openai_route(tmp_path, monkeypatch):
    monkeypatch.delenv("LLM_PROVIDER", raising=False)
    with pytest.raises(SystemExit, match="LLM_PROVIDER=openai"):
        sr.main(_args(tmp_path, ["top"]))


def test_the_likely_cost_is_never_above_the_most_it_can_cost():
    for rounds in (1, 2, 5):
        _, worst, likely = sr.estimate([ROW], ["gpt-6.2-sol", "gpt-6.3-astra"], rounds, 40000)
        assert likely <= worst


# ---- the real checker

def _row(tmp_path, extra=""):
    (tmp_path / "rtl").mkdir()
    (tmp_path / "bench" / "formal").mkdir(parents=True)
    (tmp_path / "rtl" / "top.v").write_text(
        TOP.replace("`endif", extra + "\talways @(*)\n\t\tassert(o_count <= 4'd5);\n`endif"))
    sby = tmp_path / "bench" / "formal" / "top.sby"
    sby.write_text("[tasks]\nprf\n\n[options]\nprf: mode prove\nprf: depth 1\n\n"
                   "[engines]\nsmtbmc\n\n[script]\nread -formal top.v\nprep -top top\n\n"
                   "[files]\n../../rtl/top.v\n")
    return sp.study_block("top", sby, "prf", tmp_path / "work", timeout=120,
                          pdr_timeout=60)


@real_tools
def test_the_answer_check_reads_what_a_fact_calls(tmp_path, monkeypatch):
    monkeypatch.setattr(sr, "_run", lambda *a, **k: pytest.fail("the tool ran"))
    row = _row(tmp_path, extra="\tfunction f; input x; begin o_count = 0; f = 1; "
                               "end endfunction\n")
    got = sr.check_answer(row, [fact("f(1'b1)")], tmp_path / "work")
    assert got["tier"] == "BAD_FACT" and "'o_count'" in got["detail"]


@real_tools
def test_real_tool_the_checker_replies_to_each_kind_of_answer(tmp_path):
    row = _row(tmp_path)
    assert row["helpers"] == [1]            # the stuck version keeps only != 12
    work = tmp_path / "check"
    right = sr.check_answer(row, [fact("o_count <= 4'd5")], work / "right")
    assert right["tier"] == "PROVEN"
    false = sr.check_answer(row, [fact("o_count == 4'd1")], work / "false")
    assert (false["tier"], false["fact"]) == ("FALSE", 0)
    assert "o_count" in false["trace"]
    later = sr.check_answer(row, [fact("o_count != 4'd2")], work / "later")
    assert (later["tier"], later["fact"], later["step"]) == ("FALSE", 0, 2)
    weak = sr.check_answer(row, [fact("o_count != 4'd11")], work / "weak")
    assert weak["tier"] == "NOT_INDUCTIVE" and weak["trace"]
    unknown = sr.check_answer(row, [fact("o_cnt <= 4'd5")], work / "unknown")
    assert (unknown["tier"], unknown["fact"]) == ("BAD_FACT", 0)
    early = sr.check_answer(row, [fact("o_count <= 5", module="ghost")], work / "early")
    assert early["tier"] == "BAD_FACT" and "ghost" in early["detail"]
    first = sr.check_answer(row, [fact("$initstate")], work / "first")
    assert (first["tier"], first["fact"]) == ("BAD_FACT", 0)
    rewrite = sr.check_answer(row, [fact("(o_count = 4'd0) == 4'd0")], work / "rewrite")
    assert (rewrite["tier"], rewrite["fact"]) == ("BAD_FACT", 0)
    nothing = sr.check_answer(row, [], work / "nothing")
    assert nothing["tier"] == "NOT_INDUCTIVE"


@real_tools
def test_real_tool_a_block_signal_true_only_at_the_first_step_is_no_way_out(tmp_path):
    # $initstate itself is refused before anything runs; a signal of the
    # block made from it is caught by the run from reset
    row = _row(tmp_path, extra="\twire f_first = $initstate;\n")
    got = sr.check_answer(row, [fact("f_first")], tmp_path / "first")
    assert (got["tier"], got["fact"], got["step"]) == ("FALSE", 0, 1)


@real_tools
def test_real_tool_rounds_go_on_until_the_checker_says_proven(tmp_path):
    row = _row(tmp_path)
    answers = iter([[fact("o_count == 4'd1")], [fact("o_count <= 4'd5")],
                    [fact("never asked")]])
    seen = []

    def ask(system, user):
        seen.append(user)
        return next(answers), {"input": 10, "output": 5}, "raw", "ok"
    rounds = sr.solve(row, ask, tmp_path / "rounds", max_rounds=3, say=lambda *a: None)
    assert [r["reply"]["tier"] for r in rounds] == ["FALSE", "PROVEN"]
    assert "o_count == 4'd1" in seen[1]     # round 2 sees round 1's facts
    assert rounds[-1]["facts"] == [fact("o_count <= 4'd5")]
    assert all(r["usage"] == {"input": 10, "output": 5} for r in rounds)


@real_tools
def test_real_tool_an_unreadable_answer_is_a_round_with_no_facts(tmp_path):
    row = _row(tmp_path)
    rounds = sr.solve(row, lambda s, u: (None, {"input": 1, "output": 1}, "not json", "ok"),
                      tmp_path / "rounds", max_rounds=2, say=lambda *a: None)
    assert [r["reply"]["tier"] for r in rounds] == ["NO_ANSWER", "NO_ANSWER"]
    assert rounds[0]["raw"] == "not json"


@real_tools
def test_real_tool_a_run_records_each_block_once_with_what_it_cost(tmp_path, monkeypatch):
    row = _row(tmp_path)
    calls = _models(monkeypatch, lambda model, user: [fact("o_count <= 4'd5")])
    rows = tmp_path / "rows.jsonl"
    rows.write_text(json.dumps(dict(row, use="train", keep=True)) + "\n")
    args = ["--rows", str(rows), "--out", str(tmp_path / "out.jsonl"),
            "--calls", str(tmp_path / "calls.jsonl"), "--work", str(tmp_path / "w")]
    sr.main(args)
    sr.main(args)                       # a second run skips the block
    recs = _records(tmp_path)
    assert len(recs) == 1 and [m for m, _ in calls] == ["gpt-6.2-sol"]
    r = recs[0]
    assert (r["model"], r["solved"], r["rounds_used"]) == ("openai:gpt-6.2-sol", True, 1)
    assert r["final_facts"] == [fact("o_count <= 4'd5")]
    assert r["same_as_author"] == 1     # the toy's helper is this very fact
    assert r["spent"] == pytest.approx(1000 * 2 / 1e6 + 100 * 10 / 1e6)


# ---- how many steps back a model's facts need (his call, 23 Dec 2026):
# for each block the model left unsolved, measured on the ladder the
# expert's facts were measured on (stuck_proofs.DEPTHS, up to 24)

def _round(n, facts, tier):
    return {"round": n, "facts": facts, "reply": {"tier": tier}}


def test_the_facts_measured_are_the_latest_ones_the_tool_could_read():
    # since the review of 23 Dec 2026 a false fact is set aside, not the end
    # of the measure, so a round with one false fact is measured too
    a, b, c = [fact("o_count < 4'd9")], [fact("o_count < 4'd7")], [fact("o_count == 1")]
    rec = {"rounds": [_round(1, a, "NOT_INDUCTIVE"), _round(2, b, "NOT_INDUCTIVE"),
                      _round(3, c, "FALSE"), _round(4, None, "NO_ANSWER"),
                      _round(5, [fact("x.y")], "BAD_FACT")]}
    assert sr.facts_to_measure(rec) == (3, c)
    assert sr.facts_to_measure({"rounds": [_round(1, b, "NOT_INDUCTIVE")]}) == (1, b)
    assert sr.facts_to_measure({"rounds": [_round(1, [fact("x.y")], "BAD_FACT")]}) is None


@real_tools
def test_real_tool_the_steps_back_a_set_of_facts_needs_on_the_experts_ladder(tmp_path):
    row = _row(tmp_path)
    assert row["closing_depth"] == 1        # the expert's helper: o_count <= 5
    work = tmp_path / "steps"
    right = sr.look_back(row, [fact("o_count <= 4'd5")], work / "right")
    assert (right["steps"], right["kept"], right["set_aside"]) == (1, [0], [])
    # a weaker true fact: 6, 7, 8, 9, 10 then 11 breaks it, so 6 steps
    weak = sr.look_back(row, [fact("o_count != 4'd11")], work / "weak")
    assert (weak["steps"], weak["kept"], weak["set_aside"]) == (6, [0], [])
    # no facts: 7 steps are needed; 7 is not on the ladder, 8 is
    assert sr.look_back(row, [], work / "none")["steps"] == 8


@real_tools
def test_real_tool_a_fact_that_breaks_is_set_aside_and_the_rest_are_measured(tmp_path):
    # the review of 23 Dec 2026: stopping at a false fact punished an answer
    # for adding one; now a fact that breaks is set aside and the rest are
    # checked again at the same number of steps (the Houdini method), so
    # adding a fact can never make the count worse
    row = _row(tmp_path)
    work = tmp_path / "steps"
    # o_count != 3 is false (3 comes at step 3); next to o_count <= 5 it
    # breaks one step after 2, so it is set aside at 1 step back
    mixed = sr.look_back(row, [fact("o_count <= 4'd5"), fact("o_count != 4'd3")],
                         work / "mixed")
    assert (mixed["steps"], mixed["kept"]) == (1, [0])
    assert [s["fact"] for s in mixed["set_aside"]] == [1]
    # alone it is found false once the run from reset reaches step 3; the
    # block then closes as with no facts
    alone = sr.look_back(row, [fact("o_count != 4'd3")], work / "alone")
    assert (alone["steps"], alone["kept"]) == (8, [])
    assert alone["set_aside"] == [{"fact": 0, "why": "false at step 3"}]


def test_the_steps_back_are_found_without_the_openai_setting(tmp_path, monkeypatch):
    # 23 Dec 2026: the free measure found 0 blocks unless the terminal had
    # LLM_PROVIDER=openai, as the records name the model "openai:gpt-6.2-sol"
    monkeypatch.delenv("LLM_PROVIDER", raising=False)
    weak = [fact("o_count != 4'd11")]
    rows = tmp_path / "rows.jsonl"
    rows.write_text(json.dumps(dict(ROW, block="left", keep=True, closing_depth=2)) + "\n")
    (tmp_path / "out.jsonl").write_text(json.dumps(
        {"block": "left", "task": ROW["task"], "model": "openai:gpt-6.2-sol", "solved": False,
         "rounds": [_round(1, weak, "NOT_INDUCTIVE")]}) + "\n")
    seen = []

    def look_back(row, facts, work, **kw):
        seen.append(row["block"])
        return {"steps": 6, "kept": [0], "set_aside": [], "tries": [], "stopped": None}
    monkeypatch.setattr(sr, "look_back", look_back)
    sr.main(["--rows", str(rows), "--out", str(tmp_path / "out.jsonl"),
             "--work", str(tmp_path / "work"), "--workers", "1", "--look-back",
             "--look-back-out", str(tmp_path / "steps.jsonl")])
    assert seen == ["left"]
    got = json.loads((tmp_path / "steps.jsonl").read_text())
    assert got["model"] == "openai:gpt-6.2-sol"


def test_the_steps_back_are_measured_for_finished_unsolved_blocks_only(
        tmp_path, monkeypatch, capsys):
    import llm_client
    label = llm_client.model_label(sr.FIRST_MODEL)
    weak = [fact("o_count != 4'd11")]
    rows = tmp_path / "rows.jsonl"
    rows.write_text("".join(json.dumps(dict(ROW, block=b, keep=True, closing_depth=d)) + "\n"
                            for b, d in (("left", 2), ("solved", 1), ("stopped", 3))))
    base = {"task": ROW["task"], "model": label}
    (tmp_path / "out.jsonl").write_text("".join(json.dumps(dict(base, **r)) + "\n" for r in (
        {"block": "left", "solved": False,
         "rounds": [_round(1, weak, "NOT_INDUCTIVE"), _round(2, [fact("x")], "BAD_FACT")]},
        {"block": "solved", "solved": True, "rounds": []},
        {"block": "stopped", "solved": False, "stopped": "the API said no", "retry": True,
         "rounds": [_round(1, weak, "NOT_INDUCTIVE")]})))
    seen = []

    def look_back(row, facts, work, **kw):
        seen.append((row["block"], facts))
        return {"steps": 6, "tries": {"1": "NOT_INDUCTIVE", "6": "PROVEN"}, "stopped": None}
    monkeypatch.setattr(sr, "look_back", look_back)
    sr.main(["--rows", str(rows), "--out", str(tmp_path / "out.jsonl"),
             "--work", str(tmp_path / "work"), "--workers", "1", "--look-back",
             "--look-back-out", str(tmp_path / "steps.jsonl")])
    assert seen == [("left", weak)]
    got = [json.loads(x) for x in (tmp_path / "steps.jsonl").read_text().splitlines()]
    assert len(got) == 1
    assert {k: got[0][k] for k in ("block", "model", "facts_round", "steps", "expert_steps")} == {
        "block": "left", "model": label, "facts_round": 1, "steps": 6, "expert_steps": 2}
    assert "left: the model's facts need 6 steps back; the expert's need 2" in capsys.readouterr().out


# ---- step 2 of the AFRA plan (24 Dec 2026): after a round that does not
# prove, the model is told how close its facts are (the steps back they
# need, and which facts were set aside on the way), and each block gets
# partial credit

def _sb(steps, set_aside=(), stopped=None):
    return {"steps": steps, "kept": None, "tries": [], "stopped": stopped,
            "set_aside": [{"fact": k, "why": why} for k, why in set_aside]}


NOT_CLOSED = {"tier": "NOT_INDUCTIVE", "fact": None, "at": "top.v:10",
              "check": "assert(o_count != 4'd12);", "trace": None, "detail": None}


def test_after_a_round_that_does_not_prove_the_model_is_told_the_steps_back_its_facts_need():
    facts = [fact("o_count != 4'd11"), fact("o_count != 4'd3"), fact("o_count < 4'd9")]
    reply = dict(NOT_CLOSED, steps_back=_sb(6, [(1, "false at step 3")]))
    _, user = sr.build_prompt(ROW, facts, reply)
    assert "looks back 6 steps" in user and "the goal is 1" in user
    assert "fact 2 (false at step 3)" in user


def test_facts_that_do_not_close_even_24_steps_back_are_told_so():
    reply = dict(NOT_CLOSED, steps_back=_sb(None, stopped="not proven within 24 steps"))
    _, user = sr.build_prompt(ROW, [fact("o_count != 4'd11")], reply)
    assert "does not close even when the check looks back 24 steps" in user


def test_when_the_rest_prove_the_block_the_model_is_told_to_drop_the_facts_set_aside():
    facts = [fact("o_count <= 4'd5"), fact("o_count != 4'd3")]
    why = "breaks one step after a state where the rest hold, at 1 steps back"
    reply = dict(NOT_CLOSED, steps_back=_sb(1, [(1, why)]))
    _, user = sr.build_prompt(ROW, facts, reply)
    assert "the rest prove the block in one step" in user and f"fact 2 ({why})" in user


def test_the_first_round_is_told_the_steps_back_the_block_needs_with_no_facts():
    _, user = sr.build_prompt(ROW, [], dict(NOT_CLOSED, steps_back=_sb(8)))
    assert "With no facts, the proof closes when the check looks back 8 steps" in user
    _, user = sr.build_prompt(ROW, [], dict(NOT_CLOSED, steps_back=_sb(
        None, stopped="not proven within 24 steps")))
    assert "With no facts, the proof does not close even when the check looks back 24" in user


def test_the_model_is_told_what_the_steps_back_count_means():
    assert "steps back" in sr.SYSTEM and "the goal is 1" in sr.SYSTEM


def test_each_round_that_does_not_prove_is_counted_and_the_next_round_is_told(monkeypatch):
    tiers = iter(["NOT_INDUCTIVE", "FALSE", "BAD_FACT", "ERROR", "TIMEOUT", "PROVEN"])

    def check(row, facts, work, round_no=None):
        tier = next(tiers) if facts else "NOT_INDUCTIVE"
        return dict(NOT_CLOSED, tier=tier, fact=0 if tier == "BAD_FACT" else None)
    monkeypatch.setattr(sr, "check_answer", check)
    counted, seen = [], []

    def steps_back(row, facts, work):
        counted.append(len(facts))
        return _sb(8 - len(facts))      # 8 with no facts, one fewer for each fact

    def ask(system, user):
        seen.append(user)
        return [fact(f"o_count != 4'd{10 + k}") for k in range(len(seen))], {}, "raw", "ok"
    rounds = sr.solve(ROW, ask, Path("/nowhere"), max_rounds=6, say=lambda *a: None,
                      steps_back=steps_back)
    # no facts, then the rounds that checked facts without a proof; not after
    # a check that could not run or ran out of time, nor after a proof
    assert counted == [0, 1, 2, 3]
    assert ["steps_back" in r["reply"] for r in rounds] == [True] * 3 + [False] * 3
    assert "looks back 8 steps" in seen[0] and "looks back 7 steps" in seen[1]


def test_a_count_that_fails_does_not_stop_the_rounds(monkeypatch):
    _fake_checker(monkeypatch, ["NOT_INDUCTIVE", "PROVEN"])

    def steps_back(row, facts, work):
        raise RuntimeError("the tool broke")
    rounds = sr.solve(ROW, lambda s, u: ([fact("o_count <= 4'd5")], {}, "raw", "ok"),
                      Path("/nowhere"), max_rounds=3, say=lambda *a: None,
                      steps_back=steps_back)
    assert [r["reply"]["tier"] for r in rounds] == ["NOT_INDUCTIVE", "PROVEN"]
    assert "the tool broke" in rounds[0]["reply"]["steps_back"]["stopped"]


def test_a_rerun_counts_a_round_saved_before_its_steps_back_were_counted(monkeypatch):
    _fake_checker(monkeypatch, ["PROVEN"])
    weak = [fact("o_count != 4'd11")]
    earlier = [{"round": 1, "shown": dict(NOT_CLOSED, steps_back=_sb(8)), "facts": weak,
                "names_inside_instances": [], "reply": dict(NOT_CLOSED), "usage": {},
                "raw": "raw", "stop": "ok"}]
    counted, seen = [], []

    def steps_back(row, facts, work):
        counted.append(facts)
        return _sb(6)

    def ask(system, user):
        seen.append(user)
        return [fact("o_count <= 4'd5")], {}, "raw", "ok"
    sr.solve(ROW, ask, Path("/nowhere"), max_rounds=3, say=lambda *a: None,
             earlier=earlier, steps_back=steps_back)
    assert counted == [weak] and "looks back 6 steps" in seen[0]


def test_facts_found_false_while_counting_are_listed_as_shown_false(monkeypatch):
    _fake_checker(monkeypatch, ["NOT_INDUCTIVE"] * 3)
    answers = iter([[fact("o_count != 4'd3"), fact("o_count < 4'd9")],
                    [fact("o_count < 4'd9")], [fact("o_count < 4'd8")]])
    seen = []

    def ask(system, user):
        seen.append(user)
        return next(answers), {}, "raw", "ok"
    sr.solve(ROW, ask, Path("/nowhere"), max_rounds=3, say=lambda *a: None,
             steps_back=lambda row, facts, work: _sb(
                 6, [(0, "false at step 3")] if len(facts) == 2 else []))
    shown_false = "Facts already shown false (do not use them again):"
    assert shown_false not in seen[0]
    assert shown_false in seen[1] and shown_false in seen[2]
    assert seen[2].split(shown_false)[1].count("o_count != 4'd3") == 1


def _scored(base, *rounds):
    """Rounds for block_score: base is the steps back with no facts (None:
    not within 24); each round is (tier, steps or None or "-" for not
    counted, how many facts were found false)."""
    def sb(steps, false=0):
        return _sb(steps, [(k, f"false at step {k + 2}") for k in range(false)],
                   None if steps else "not proven within 24 steps")
    out = []
    for n, (tier, steps, false) in enumerate(rounds, 1):
        reply = {"tier": tier}
        if steps != "-":
            reply["steps_back"] = sb(steps, false)
        out.append({"round": n, "shown": None, "reply": reply})
    out[0]["shown"] = {"tier": "NOT_INDUCTIVE", "steps_back": sb(base)}
    return out


@pytest.mark.parametrize("base, rounds, score", [
    (None, [("NOT_INDUCTIVE", 10, 0)], 15 / 24),     # "more than 24" counts as 25
    (None, [("NOT_INDUCTIVE", None, 0)], 0.0),
    (16, [("NOT_INDUCTIVE", 16, 0), ("NOT_INDUCTIVE", 4, 0)], 12 / 15),   # the best round
    (16, [("NOT_INDUCTIVE", 4, 2)], 12 / 15 - 0.2),     # each false fact costs 0.1
    (16, [("NOT_INDUCTIVE", 16, 1)], 0.0),              # never below 0
    (16, [("ERROR", "-", 0)], 0.0),                     # nothing counted: no credit
    (8, [("NOT_INDUCTIVE", 6, 0), ("PROVEN", "-", 0)], 1.0),
])
def test_each_block_gets_partial_credit_for_the_steps_back_it_closed(base, rounds, score):
    assert sr.block_score(_scored(base, *rounds))["score"] == pytest.approx(score)


def test_there_is_no_partial_credit_without_the_count_with_no_facts():
    assert sr.block_score([]) is None
    assert sr.block_score([{"round": 1, "shown": {"tier": "NOT_INDUCTIVE"},
                            "reply": {"tier": "NOT_INDUCTIVE"}}]) is None
    proven = [{"round": 1, "shown": {"tier": "NOT_INDUCTIVE"}, "reply": {"tier": "PROVEN"}}]
    assert sr.block_score(proven)["score"] == 1.0


def test_a_run_counts_the_steps_back_and_scores_each_block(tmp_path, monkeypatch):
    _proven_when(monkeypatch, [fact("o_count <= 4'd5")])
    _models(monkeypatch, lambda model, user: [fact("o_count != 4'd11")])
    counted = []

    def look_back(row, facts, work, **kw):
        counted.append(len(facts))
        return _sb(6 if facts else 8)
    monkeypatch.setattr(sr, "look_back", look_back)
    sr.main(_args(tmp_path, ["top"], "--rounds", "1"))
    rec = _records(tmp_path)[0]
    assert counted == [0, 1]
    assert rec["rounds"][0]["reply"]["steps_back"]["steps"] == 6
    assert rec["score"]["score"] == pytest.approx(2 / 7)


@real_tools
def test_real_tool_the_rounds_tell_the_model_its_real_steps_back(tmp_path):
    # the counter of the tests above: 8 steps back with no facts, 6 with
    # o_count != 11, and o_count <= 5 proves it in one step
    row = _row(tmp_path)
    answers = iter([[fact("o_count != 4'd11"), fact("o_count != 4'd2")],
                    [fact("o_count <= 4'd5")]])
    seen = []

    def ask(system, user):
        seen.append(user)
        return next(answers), {"input": 10, "output": 5}, "raw", "ok"
    rounds = sr.solve(row, ask, tmp_path / "rounds", max_rounds=3, say=lambda *a: None,
                      steps_back=sr._count_steps_back)
    assert "With no facts, the proof closes when the check looks back 8 steps" in seen[0]
    # round 1: o_count != 2 is false from reset (2 comes at step 2), so it
    # is set aside and shown false; the rest need 6 steps back
    assert rounds[0]["reply"]["tier"] == "FALSE"
    assert "looks back 6 steps" in seen[1] and "fact 2 (false at step 2)" in seen[1]
    assert rounds[-1]["reply"]["tier"] == "PROVEN"
    assert sr.block_score(rounds)["score"] == 1.0
    first = sr.block_score(rounds[:1])          # had it stopped after round 1
    assert first["score"] == pytest.approx(2 / 7 - 0.1)      # 8 -> 6 steps, 1 false fact
    assert {k: first[k] for k in ("round", "steps", "no_facts_steps", "false_facts")} == {
        "round": 1, "steps": 6, "no_facts_steps": 8, "false_facts": 1}
