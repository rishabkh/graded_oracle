"""One rule for what a fact may contain, shared by every checker (23 Dec
2026). Three facts made the 1-step check say PROVEN with nothing proven:
`$initstate` (true only in the reset state), `(c = 0) == 0` (it rewrote
the design) and `x); assume(y` (it slipped in an assumption). The rule
lists what a fact may contain, not the tricks seen so far."""
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

from oracle.fact_rule import ALLOWED_FUNCTIONS, problem          # noqa: E402


@pytest.mark.parametrize("fact", [
    "count <= 4'd9",
    "(a != 0) || !b",
    "a === 1'bx && b !== 2'b0z && (c ==? 4'b01??) && (d !=? 4'b1?0?)",
    "$countones(v) <= 1 && $onehot0(g) && $onehot(s) && $clog2(D) == 3",
    "$signed(x) < 0 || $unsigned(y) >= $bits(y)",
    "$past(x) == y && $stable(a) && !$rose(b) && !$fell(c) && !$changed(d)",
    # the design's own named constants and text values: 1,482 saved uses
    "fs_state == `FS_IDLE || `OPCODE == 5",
    "!trap || (i_rst && RESET_STRATEGY == \"MINI\")",
    "u_fifo.count == 3",                       # a signal inside an instance
    "ibex_pkg::OPCODE_LOAD != op",             # a package constant
    "W'(0) == x && 8'(y) == z",                # casts
    "x[3:0] == 4'hF && y[i +: 4] == '0 && z[j -: 2] != '1",
    "{2{a}} == 2'b11 && {b, c} != 0 && x == 32'h0000_0001",
    "f(a) == b",                               # the design's own function
    "a ? b : c",
    "a -> b",
    "-a == b && a >>> 2 == c && a ** 2 >= d && a % 3 != 1 && a / 2 < e",
    "~&a || ~|b || ~^c || ^~d || &e || |f || ^g",
])
def test_a_fact_that_only_reads_the_design_is_allowed(fact):
    assert problem(fact) is None


@pytest.mark.parametrize("fact, says", [
    # true only in the reset state: the step half of the check sets it to
    # 0, so the facts hold in no state and anything follows (21 Dec 2026)
    ("$initstate || x", "$initstate"),
    ("x == $anyseq", "$anyseq"),
    ("$anyconst != x", "$anyconst"),
    ("$display(x)", "$display"),
    ("$min(a, b) == a", "$min"),
    ("x == $", "$"),
    # rewrites the design (21 Dec 2026)
    ("(c = 4'd0) == 4'd0", "assign"),
    ("(c += 4'd1) != 4'd12", "assign"),
    ("c++ < 4'd15", "assign"),
    ("--c == 0", "assign"),
    ("(x <<= 1) != 0", "assign"),
    ("(x >>>= 1) != 0", "assign"),
    # slips in an assumption: checkers write `assert (FACT);` (22 Dec 2026)
    ("x); assume(y", ";"),
    ("x) || (y", "brackets"),
    ("(x", "brackets"),
    ("x]", "brackets"),
    ("(x]", "brackets"),
    ("x // y", "comment"),
    ("x /* y */", "comment"),
    ("x `ifdef NEVER", "`ifdef"),
    ("`define A 1", "`define"),
    ("x == `", "`"),
    ("a &&\n b", "one line"),
    ("a # b", "#"),
    ("@(posedge c) a", "@"),
    ("(* anyconst *) x", "(*"),
    ("assume(x)", "assume"),
    ("\\esc  == 1", "\\"),
    ("x == \"open", "text"),
    ("", "empty"),
    ("   ", "empty"),
])
def test_anything_else_is_refused_with_the_reason(fact, says):
    got = problem(fact)
    assert got and says in got


def test_a_refused_function_is_named_with_the_ones_a_fact_may_use():
    got = problem("$initstate")
    assert "reset state" in got
    for name in ALLOWED_FUNCTIONS:
        assert name in got


def test_a_fact_that_is_not_text_is_refused():
    assert "text" in problem(None)
    assert "text" in problem(3)


def test_the_rule_can_be_told_without_names_inside_instances():
    # 23 Dec 2026: the benchmark's tool reads a.b (a signal inside an
    # instance) but sby, which checks the real blocks, does not; GPT was told
    # a.b works and every fact it could not use was such a name
    from oracle.fact_rule import DESCRIPTION, description
    assert description() == DESCRIPTION
    assert "a.b" in DESCRIPTION
    assert description(inside_instances=False) == DESCRIPTION.replace(
        " (a.b for a signal inside an instance)", "")
