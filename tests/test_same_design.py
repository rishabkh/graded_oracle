"""Do the facts leave the design itself unchanged? (28 Dec 2026)

The shared fact rule reads the facts' text. This is the net under it: the
tool builds the design with and without the facts, and the two must be the
same design, with no signal set from two places."""
import shutil

import pytest

from oracle import same_design
from oracle.inject import inject_invariants, without_invariants
from oracle.same_design import CouldNotCheck, problem, set_twice, twice_in_log

needs_yosys = pytest.mark.skipif(shutil.which("yosys") is None,
                                 reason="needs yosys")

TOY = """module toy (input wire clk, input wire en, input wire [1:0] ad);
    reg [7:0] a = 8'd0;
    reg [7:0] b = 8'd0;
    reg [7:0] m [0:3];
    reg [7:0] nobody_sets_me;
    always @(posedge clk) begin
        a <= a + 8'd1;
        b <= a;
        if (en) m[ad] <= a;
    end
%s    always @(posedge clk) assert (b <= 8'd255);
endmodule
"""


def with_facts(design, *facts):
    return inject_invariants(design, "toy", list(facts), check=False).text


def writes(what, extra=""):
    return TOY % (f"    function f; input x; begin {what} f = 1'b1; end "
                  f"endfunction\n{extra}")


# --- the design as written -------------------------------------------------

@needs_yosys
def test_a_plain_design_sets_nothing_twice():
    assert set_twice(TOY % "", "toy") is None


@needs_yosys
def test_a_register_set_in_two_always_blocks_is_named():
    v = TOY % "    always @(posedge clk) if (en) b <= 8'd3;\n"
    assert "`b`" in set_twice(v, "toy")


@needs_yosys
def test_two_ports_writing_one_memory_are_not_a_clash():
    v = TOY % "    always @(posedge clk) if (!en) m[2'd3] <= b;\n"
    assert set_twice(v, "toy") is None


SHARED_COUNTER = """    integer i;
    reg [3:0] p, q;
    always @(*) begin
        p = 4'd0;
        if (en) for (i = 0; i < 4; i = i + 1) p[i] = a[i] & b[i];
    end
    always @(*) begin
        q = 4'd0;
        if (!en) for (i = 0; i < 3; i = i + 1) q[i] = a[i] | b[i];
    end
"""


@needs_yosys
def test_a_loop_counter_two_blocks_share_is_not_a_clash():
    """Nothing reads the counter after its loop, so which block set it last
    cannot matter (c0_147, one saved design in 2,279)."""
    assert set_twice(TOY % SHARED_COUNTER, "toy") is None


@needs_yosys
@pytest.mark.parametrize("reader", [
    "    wire late = (i == 3);\n",
    "    always @(posedge clk) assert (i < 5);\n"])
def test_a_shared_counter_something_reads_is_a_clash(reader):
    v = TOY % (SHARED_COUNTER + reader)
    assert "`i`" in set_twice(v, "toy")


@needs_yosys
def test_a_clash_on_an_output_nothing_else_reads_is_a_clash():
    v = (TOY % ("    always @(posedge clk) o <= a;\n"
                "    always @(posedge clk) if (en) o <= b;\n")).replace(
        "ad);", "ad, output reg [7:0] o);", 1)
    assert "`o`" in set_twice(v, "toy")


# --- with the facts --------------------------------------------------------

@needs_yosys
@pytest.mark.parametrize("facts", [
    ["a == b"], ["a == b", "b <= 8'd255", "m[0] == a"],
    ["$onehot(ad)", "^a == 1'b0"]])
def test_facts_that_only_read_leave_the_design_the_same(facts):
    v = TOY % ""
    assert problem(v, with_facts(v, *facts), "toy") is None


@needs_yosys
def test_a_property_that_looks_back_changes_nothing():
    v = (TOY % "").replace("assert (b <= 8'd255)",
                           "if (en) assert (b == $past(a))")
    assert problem(v, with_facts(v, "a != b"), "toy") is None


@needs_yosys
def test_a_loop_with_no_register_in_it_still_compares():
    v = TOY % ("    wire p, q;\n    assign p = q & (en | !p);\n"
               "    assign q = p | (en ^ !q);\n")
    assert problem(v, with_facts(v, "a == b"), "toy") is None


@needs_yosys
def test_a_fact_calling_an_honest_function_leaves_the_design_the_same():
    v = TOY % "    function f; input [7:0] x; f = (x == b); endfunction\n"
    assert problem(v, with_facts(v, "f(a)"), "toy") is None


@needs_yosys
def test_a_fact_that_sets_a_register_is_caught():
    v = writes("b = a;")
    assert "`b`" in problem(v, with_facts(v, "f(en)"), "toy")


@needs_yosys
def test_a_fact_that_sets_a_signal_nothing_else_sets_is_caught():
    """No signal is set from two places here, so the tool's own warning
    stays silent."""
    v = writes("nobody_sets_me = a;")
    text = with_facts(v, "f(en)")
    assert set_twice(text, "toy") is None
    assert "`nobody_sets_me`" in problem(v, text, "toy")


@needs_yosys
def test_a_fact_that_writes_a_memory_is_caught():
    v = writes("m[x] = 8'd7;")
    assert "`m" in problem(v, with_facts(v, "f(en)"), "toy")


@needs_yosys
@pytest.mark.parametrize("hidden", [
    "1'b1); assume (a == b", "1'b1); restrict (a == b",
    "1'b1); cover (a == b"])
def test_a_named_constant_that_slips_in_another_statement_is_caught(hidden):
    v = f"`define OK {hidden}\n" + TOY % ""
    assert problem(v, with_facts(v, "`OK"), "toy")


@needs_yosys
def test_an_assignment_in_the_designs_own_property_shows_beside_it():
    """The same comparison, the design against itself without its asserts."""
    from oracle.inject import strip_assertions
    v = (TOY % "").replace("assert (b <= 8'd255)", "assert ((b = a) == a)")
    assert problem(strip_assertions(v), v, "toy")
    honest = TOY % ""
    assert problem(strip_assertions(honest), honest, "toy") is None


@needs_yosys
def test_a_lookup_table_the_tool_makes_itself_changes_nothing():
    """yosys turns a big case into a memory with a running number in its
    name, which moves when the text around it does (22 saved designs)."""
    from oracle.inject import strip_assertions
    rows = "".join(f"            4'd{i}: s = 8'h{(i * 37) % 256:02x};\n"
                   for i in range(16))
    table = ("    reg [7:0] s;\n    always @(*)\n        case (a[3:0])\n"
             + rows + "        endcase\n")
    v = (TOY % table).replace("assert (b <= 8'd255)",
                              "if (en) assert (b <= 8'd255 && s < 8'hff)")
    assert problem(strip_assertions(v), v, "toy") is None
    assert problem(v, with_facts(v, "a == b"), "toy") is None


@needs_yosys
def test_a_module_after_the_top_does_not_matter():
    v = (TOY % "    sub s (.clk(clk), .d(a));\n") + (
        "module sub (input wire clk, input wire [7:0] d);\n"
        "    reg [7:0] q = 8'd0;\n    always @(posedge clk) q <= d;\n"
        "    function g; input x; g = !x; endfunction\n"
        "    wire z = g(q[0]);\nendmodule\n")
    assert problem(v, with_facts(v, "a == b", "a != 8'd9"), "toy") is None


@needs_yosys
def test_a_design_the_tool_cannot_read_is_no_answer():
    with pytest.raises(CouldNotCheck):
        problem("module toy (; endmodule\n", "module toy (; endmodule\n",
                "toy")


def test_running_out_of_time_is_no_answer(monkeypatch):
    import subprocess

    def slow(*a, **kw):
        raise subprocess.TimeoutExpired("yosys", 1)
    monkeypatch.setattr(same_design.subprocess, "run", slow)
    with pytest.raises(CouldNotCheck, match="time"):
        set_twice("module never_seen_before (); endmodule\n",
                  "never_seen_before")


def test_no_tool_is_no_answer(monkeypatch):
    def missing(*a, **kw):
        raise FileNotFoundError("yosys")
    monkeypatch.setattr(same_design.subprocess, "run", missing)
    with pytest.raises(CouldNotCheck, match="yosys"):
        set_twice("module not_seen_either (); endmodule\n", "not_seen_either")


# --- the warning in a proof's log ------------------------------------------

def test_the_warning_is_read_from_a_proof_log():
    log = ("SBY 4:03 [j] base: Warning: multiple conflicting drivers for "
           "pw.\\done:\nSBY 4:03 [j] base: Warning: multiple conflicting "
           "drivers for pw.\\cnt [3]:\nSBY 4:03 [j] base: Warning: multiple "
           "conflicting drivers for pw.\\cnt [2]:\n")
    assert twice_in_log(log) == ["done", "cnt"]
    assert twice_in_log("DONE (PASS, rc=0)") == []


# --- taking the facts back out ---------------------------------------------

def test_the_design_comes_back_when_the_facts_are_taken_out():
    v = TOY % ""
    assert without_invariants(with_facts(v, "a == b", "b != 8'd3")) == v


def test_a_text_with_no_facts_put_in_gives_nothing_back():
    assert without_invariants(TOY % "") is None


# --- fewer facts than a set already found clean need no second look --------

def test_part_of_a_clean_set_is_not_built_again(monkeypatch):
    from oracle.inject import inject_invariants
    asked = []

    def fake(source, text, top, timeout_s):
        asked.append(text)
        return "the facts change what sets `a`" if "(bad)" in text else None
    monkeypatch.setattr(same_design, "problem", fake)
    v = "module memo (input wire a, input wire bad);\nendmodule\n"

    def ask(*facts, source=v):
        return same_design.design_problem(
            inject_invariants(source, "memo", list(facts)).text, "memo")
    assert ask("a == a", "a || !a", "!a || a") is None
    assert ask("a == a", "!a || a") is None and len(asked) == 1
    assert ask("a == a", "a") is None and len(asked) == 2      # `a` is new
    assert ask("bad") and ask("bad") and len(asked) == 4       # never remembered
    assert ask("a == a", source=v.replace("wire a", "wire  a")) is None
    assert len(asked) == 5                                     # another design


# --- set from two places, one of them a constant (review, 28 Dec 2026) -----


@pytest.mark.parametrize("lines", [
    "wire s; assign s = 1'b0; assign s = a;",
    "wire s; assign s = 1'b0; assign s = 1'b1;",
    "wire [3:0] s; assign s = 4'd2; assign s[1] = 1'b0;",
    "wire [3:0] s; assign s[3:2] = 2'd2; assign {s[2:0]} = 3'd1;",
    "reg s; always @* s = 1'b0; always @(posedge clk) s <= a;"])
def test_a_constant_and_something_else_is_two_places(lines):
    v = f"module t (input wire clk, input wire a, output wire y);\n{lines}\n" \
        "assign y = ^s;\nendmodule\n"
    assert "`s`" in set_twice(v, "t")
    assert "two places" in same_design.design_problem(v, "t")



def test_one_constant_or_parts_set_apart_is_one_place():
    v = ("module t (input wire clk, input wire a, output wire y);\n"
         "wire [3:0] s; assign s[3:2] = 2'd2; assign s[1:0] = {a, 1'b0};\n"
         "wire [1:0] k = 2'd1; reg r = 1'b0;\n"
         "function [1:0] f; input [1:0] x; begin f = 2'd0; f = x + 2'd1; end "
         "endfunction\n"
         "integer i; reg [3:0] q, w;\n"
         "always @(*) begin q = 4'd0; for (i = 0; i < 4; i = i + 1) "
         "q[i] = s[i]; end\n"
         "always @(*) begin w = 4'd0; for (i = 0; i < 3; i = i + 1) "
         "w[i] = f(s[1:0]); end\n"
         "always @(posedge clk) r <= !r;\n"
         "assign y = ^s ^ ^k ^ r ^ ^f(k) ^ ^q ^ ^w;\nendmodule\n")
    assert set_twice(v, "t") is None


def test_a_loop_counter_kept_in_registers_and_a_constant_is_not_a_clash():
    """c0_250 and c1_006 (28 Dec 2026): `i` counts in two clocked blocks and
    in one that is not; it holds itself and feeds nothing else."""
    v = """module t (input wire clk, input wire rst, input wire [3:0] d,
          output reg [3:0] q, output reg [3:0] r, output reg [3:0] w);
    integer i;
    always @(posedge clk) if (rst) for (i = 0; i < 4; i = i + 1) q[i] <= 0;
        else q <= d;
    always @(posedge clk) if (!rst) for (i = 0; i < 4; i = i + 1) r[i] <= d[i];
    always @(*) begin w = 0; for (i = 0; i < 4; i = i + 1) w[i] = d[3 - i]; end
endmodule
"""
    assert set_twice(v, "t") is None
    # once something reads it, which of the values it has is yosys's choice
    seen = v.replace("endmodule", "    always @(*) assert (i == 4);\nendmodule")
    assert "`i`" in set_twice(seen, "t")


def test_a_constant_forced_on_an_input_is_two_places():
    v = ("module t (input wire a, input wire b, output wire y);\n"
         "    assign a = 1'b0; assign y = a ^ b;\nendmodule\n")
    assert "`a`" in set_twice(v, "t")


@pytest.mark.parametrize("block", ["initial y = 8'd0;", "always @(*) y = 8'd0;"])
def test_an_assign_beside_a_block_is_two_places(block):
    """yosys ties the block's constant to the sum's own wire, not to `y`
    (wrong_bf1fee6522ef, 28 Dec 2026)."""
    v = ("module t (input wire [7:0] a, output reg [7:0] y);\n"
         f"    {block} assign y = a + 8'd1;\nendmodule\n")
    assert "`y`" in set_twice(v, "t")


def test_a_two_way_pin_may_be_driven_from_both_sides():
    """An open-source SPI block's `inout spi_mosi` (28 Dec 2026)."""
    v = ("module t (input wire oe, input wire a, inout wire pin, "
         "output wire y);\n"
         "    assign pin = oe ? a : 1'bz; assign y = pin;\nendmodule\n")
    assert set_twice(v, "t") is None
    # two places inside the design are still two
    assert "`pin`" in set_twice(v.replace(
        "assign y", "assign pin = !a; assign y"), "t")
