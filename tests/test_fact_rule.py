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


# --------------------------------------------------- what a fact calls
# 27 Dec 2026: a fact can only read signals, but it may call the design's
# own functions and use its named constants, and those can do more. Nine
# hidden versions of the 23 Dec tricks passed the 1-step check, and seven
# of them the pipeline's 20-step check too, on a design whose property is
# false about 4,000,020 steps after reset. So with the design's text the
# rule also reads what the fact calls.

def _design(extra="", before=""):
    return (before + "module toy (input wire clk, input wire en);\n"
            "    reg [31:0] a = 0, b = 0;\n    integer k;\n" + extra
            + "    always @(posedge clk) assert (a == b);\nendmodule\n")


WRITES = "    function f; input x; begin b = a; f = 1'b1; end endfunction\n"


@pytest.mark.parametrize("design, fact, says", [
    (_design(WRITES), "f(a[0]) && a == b", "'b'"),
    (_design(WRITES + "    function g; input x; g = f(x); endfunction\n"),
     "g(a[0])", "'b'"),
    (_design("    task t; b = a; endtask\n"
             "    function f; input x; begin t; f = 1'b1; end endfunction\n"),
     "f(a[0])", "task"),
    (_design("    function f; input [31:0] x; output [31:0] y;\n"
             "    begin y = x; f = 1'b1; end endfunction\n"), "f(a, b)", "output"),
    (_design("    function f(input [31:0] x, inout [31:0] y);\n"
             "    begin y = x; f = 1'b1; end endfunction\n"), "f(a, b)", "inout"),
    (_design("    function f; input x; begin b[3:0] = 0; f = 1; end endfunction\n"),
     "f(en)", "'b'"),
    (_design("    function f; input x; {f, b} = {1'b1, a}; endfunction\n"),
     "f(en)", "'b'"),
    (_design("    function f; input x; begin b <= a; f = 1; end endfunction\n"),
     "f(en)", "'b'"),
    (_design("    function f; input x; begin b += 1; f = 1; end endfunction\n"),
     "f(en)", "'b'"),
    (_design("    function f; input x; begin b++; f = 1; end endfunction\n"),
     "f(en)", "'b'"),
    (_design("    function f; input x; begin ++b; f = 1; end endfunction\n"),
     "f(en)", "'b'"),
    # a loop counter that belongs to the module is a signal outside too
    (_design("    function f; input x; begin f = 1;\n"
             "    for (k = 0; k < 4; k = k + 1) f = f & x; end endfunction\n"),
     "f(en)", "'k'"),
    # a local of the same name in an inner block does not cover a write
    # made outside that block
    (_design("    function f; input x; begin b = a;\n"
             "    begin : inner reg b; b = 0; end f = 1; end endfunction\n"),
     "f(en)", "'b'"),
    # nor does a name that only appears as a local's starting value
    (_design("    function f; input x; integer i = b; begin b = a; f = 1; end\n"
             "    endfunction\n"), "f(en)", "'b'"),
    (_design("    function f; input x; f = $initstate; endfunction\n"),
     "f(en)", "$initstate"),
    (_design("    function f; input x; begin assume (a == b); f = 1; end\n"
             "    endfunction\n"), "f(en)", "assume"),
    (_design("    function f; input x; begin `SET; f = 1; end endfunction\n",
             "`define SET b = a\n"), "f(en)", "`SET"),
    # both versions of a function under `ifdef are read
    (_design("`ifdef FAST\n    function f; input x; f = x; endfunction\n`else\n"
             + WRITES + "`endif\n"), "f(en)", "'b'"),
    (_design(), "h(en)", "no function"),
    # code that is switched off makes the write look like one to a local
    (_design("    function f; input x; begin\n`ifdef NEVER\n    begin : i reg b;\n"
             "`endif\n    b = a;\n`ifdef NEVER\n    end\n`endif\n"
             "    f = 1; end endfunction\n"), "f(en)", "`ifdef"),
    # 27 Dec 2026, found by attacking the first version of this rule, with
    # yosys as the judge: a write behind a label that holds a `?:`; a
    # function spelled with a named constant beside a harmless one of the
    # same name; a function between two names that hold a quote mark
    (_design("    function f; input x; begin case (1'b1)\n"
             "    x ? 1'b1 : 1'b0 : b <= a; endcase f = 1; end endfunction\n"),
     "f(en)", "'b'"),
    ("module decoy; function f; input x; f = x; endfunction\nendmodule\n"
     + _design("    `K f; input x; begin b = a; f = 1; end endfunction\n",
               "`define K function\n"), "f(en)", "named constant"),
    (_design("`ifdef NEVER\n    function f; input x; f = x; endfunction\n`endif\n"
             "    wire \\p\" ; " + WRITES.strip() + " wire \\q\" ;\n"),
     "f(en)", "'b'"),
])
def test_a_fact_may_not_call_a_function_that_does_more_than_compute(design, fact, says):
    assert problem(fact) is None                 # nothing wrong in the fact itself
    got = problem(fact, design)
    assert got and says in got


@pytest.mark.parametrize("before, fact, says", [
    ("`define SAME ((b = a) == a)\n", "`SAME && a == b", "`SAME"),
    ("`define SAME(x) ((b = x) == x)\n", "`SAME(a)", "`SAME"),
    ("`define OK 1'b1); assume (a == b\n", "`OK", "`OK"),
    ("`define OK $initstate\n", "`OK", "$initstate"),
    ("`define IN $initstate\n`define OUT (`IN)\n", "`OUT", "$initstate"),
    ("`define SAME ((b \\\n  = a) == a)\n", "`SAME", "`SAME"),
    # defined twice: either could be the one in force
    ("`define SAME 1\n`undef SAME\n`define SAME ((b = a) == a)\n", "`SAME", "`SAME"),
])
def test_a_named_constant_a_fact_uses_must_be_a_plain_value(before, fact, says):
    assert problem(fact) is None
    got = problem(fact, _design(before=before))
    assert got and says in got


@pytest.mark.parametrize("extra, before, fact", [
    ("    function f; input [31:0] x; f = (x == b); endfunction\n", "", "f(a)"),
    ("    function automatic [5:0] ones(input [31:0] v);\n        integer i;\n"
     "        begin ones = 0; for (i = 0; i < 32; i = i + 1)\n"
     "            if (v[i] <= 1'b1) ones = ones + v[i]; end\n    endfunction\n",
     "", "ones(a) <= 6'd32"),
    ("    function automatic logic [3:0] f(input logic [3:0] v, w);\n"
     "        logic [3:0] t = v; t[0] = w[0]; for (int i = 0; i < 4; i++) t[i] = v[i];\n"
     "        return t; endfunction\n", "", "f(a[3:0], b[3:0]) == a[3:0]"),
    ("    function [1:0] f; input [1:0] s; case (s) 2'd0: f = 2'd1;\n"
     "        default: begin f = (s <= 2'd2) ? s : 2'd0; end endcase endfunction\n",
     "", "f(a[1:0]) != 2'd3"),
    ("    function g; input x; g = !x; endfunction\n"
     "    function f; input x; f = g(x) && $countones(x) == 0; endfunction\n",
     "", "f(en) || en"),
    ("", "`define IDLE 2'd0\n`define DEPTH (1 << `LOG)\n`define LOG 3\n",
     "a[1:0] == `IDLE || a < `DEPTH"),
    ("", "`define LOW [3:0]\n", "a`LOW == 4'd0"),
    # a function that writes is fine in a design as long as no fact calls it
    (WRITES, "", "a == b"),
    ("    function f; input x; f = x ? en : a <= b; endfunction\n", "", "f(en)"),
    ("    function f; input x; case (x) 1'b0: f = x ? en : a[3:0] <= b[3:0];\n"
     "        default: f = 0; endcase endfunction\n", "", "f(en)"),
    # words that join properties are not calls
    ("", "", "not (a != b) and (en or (a == b))"),
    # a constant the design text does not define: the tool will say so
    ("", "", "a <= `FROM_ANOTHER_FILE"),
])
def test_functions_that_only_compute_and_plain_constants_are_allowed(extra, before, fact):
    assert problem(fact, _design(extra, before)) is None


def test_a_function_in_a_comment_is_not_the_design_s():
    clean = "    function f; input x; f = x; endfunction\n"
    assert problem("f(en)", _design("    // " + WRITES.strip() + "\n" + clean)) is None


def test_the_design_may_be_several_files():
    lib = "package p;\n" + WRITES + "endpackage\n"
    assert "'b'" in problem("p::f(en)", [_design(), lib])
    assert problem("a == b", [_design(), lib]) is None


# --- everything in a design that could write, called by a fact or not
#     (28 Dec 2026, rule 6 of synthlab/done/DEFINITION.md) ------------------

def test_writers_names_functions_tasks_and_constants_that_do_more():
    from oracle.fact_rule import writers
    clean = ("`define W 4\n`define NEXT (a + 1)\nmodule m;\n"
             "function [3:0] f; input [3:0] x; reg t; begin t = x[0]; "
             "f = x + t; end endfunction\n"
             "task look; input x; reg y; begin y = x; end endtask\nendmodule\n")
    assert writers(clean) == []
    f = clean.replace("t = x[0]", "a = x[0]")
    assert len(writers(f)) == 1 and "function f" in writers(f)[0]
    t = clean.replace("y = x;", "a = x;")
    assert len(writers(t)) == 1 and "task look" in writers(t)[0]
    out = clean.replace("task look; input x;", "task look; output x;")
    assert "task look" in writers(out)[0]
    c = clean.replace("(a + 1)", "(a = a + 1)")
    assert len(writers(c)) == 1 and "`NEXT" in writers(c)[0]
