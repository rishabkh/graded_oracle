"""The checks behind synthlab/done/DEFINITION.md, one by one (28 Dec 2026).
True: passes. False: fails, shown by the tool. None: the tool gave no
answer, which never counts for or against."""
import re
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "synthlab" / "done"))
import checks                                                     # noqa: E402

needs_tools = pytest.mark.skipif(shutil.which("sby") is None,
                                 reason="needs sby and yosys")

# three registers that move together; the property needs all three facts
THREE = """module three (input wire clk, input wire go, input wire [3:0] d,
              output wire [3:0] shown, output wire busy);
    reg [3:0] a = 4'd0, b = 4'd0, c = 4'd0, e = 4'd0;
    always @(posedge clk) if (go) begin
        a <= a + 4'd1; b <= b + 4'd1; c <= c + 4'd1; e <= e + 4'd1;
    end
    assign shown = a ^ b ^ c ^ d;
    assign busy = go && a[0];
%s    always @(posedge clk) assert (a == e);
endmodule
"""
PLAIN = THREE % ""


def row(verilog, facts=(), top="three"):
    return {"id": "r", "verilog": verilog, "top_module": top, "clock": "clk",
            "invariants": list(facts)}


# --- rule 5a: the design really does something -----------------------------

@needs_tools
def test_a_design_that_moves_is_busy(tmp_path):
    got = checks.busy(row(PLAIN), tmp_path)
    assert got.ok is True, got.why
    assert got.numbers["outputs"] == 2
    assert got.numbers["registers"] == 4
    assert got.numbers["registers_changed"] >= 4 * 0.8
    assert "sby" in got.logs["busy_run"]


@needs_tools
def test_an_assume_that_pins_an_input_stops_it(tmp_path):
    """His line, 28 Dec: the run must use inputs that obey the design's own
    assumes, so an assume that quietly pins an input can't pass as busy."""
    pinned = THREE % "    always @(*) assume (!go);\n"
    got = checks.busy(row(pinned), tmp_path)
    assert got.ok is False
    assert "register `a`" in got.why
    clocked = THREE % "    always @(posedge clk) assume (!go);\n"
    assert checks.busy(row(clocked), tmp_path).ok is False


@needs_tools
def test_an_ordinary_assume_leaves_it_busy(tmp_path):
    v = THREE % "    always @(*) if (a == 4'd9) assume (!go || d[0]);\n"
    assert checks.busy(row(v), tmp_path).ok is True


@needs_tools
def test_an_output_that_never_moves_is_named(tmp_path):
    v = PLAIN.replace("assign busy = go && a[0];", "assign busy = go && 1'b0;")
    got = checks.busy(row(v), tmp_path)
    assert got.ok is False and "`busy`" in got.why


@needs_tools
def test_one_register_in_five_may_stand_still_but_not_two(tmp_path):
    still = ("    reg s%d = 1'b0;\n    always @(posedge clk) s%d <= s%d;\n"
             "    always @(posedge clk) if (go) assert (!s%d);\n")
    one, two = still % ((1,) * 4), still % ((1,) * 4) + still % ((2,) * 4)
    assert checks.busy(row(THREE % one), tmp_path).ok is True     # 4 of 5
    assert checks.busy(row(THREE % two), tmp_path).ok is False    # 4 of 6


@needs_tools
def test_a_register_with_no_start_value_must_still_move(tmp_path):
    """The solver could start it anywhere and call the first load a change."""
    v = THREE % ("    reg s1, s2;\n    always @(posedge clk) begin s1 <= 1'b0;"
                 " s2 <= 1'b0; end\n"
                 "    always @(posedge clk) if (go) assert (!s1 || !s2 || 1);\n"
                 "    wire use_them = s1 ^ s2;\n"
                 "    always @(posedge clk) if (use_them) assert (go || 1);\n")
    assert checks.busy(row(v), tmp_path).ok is False


@needs_tools
def test_a_memory_moves_when_it_is_written(tmp_path):
    mem = ("    reg [3:0] m [0:15];\n"
           "    always @(posedge clk) if (%s) m[d] <= a;\n"
           "    wire [3:0] out = m[b];\n"
           "    always @(posedge clk) assert (out == m[b]);\n")
    got = checks.busy(row(THREE % (mem % "go")), tmp_path)
    assert got.ok is True and got.numbers["registers"] == 5
    never = checks.busy(row(THREE % (mem % "go && !go")), tmp_path)
    assert never.numbers["registers_changed"] == 4


@needs_tools
def test_an_array_is_one_register_however_yosys_keeps_it(tmp_path):
    """yosys keeps some arrays as a memory and splits others into one
    register per place; 30 cycles cannot touch 64 places one by one."""
    kept = ("    always @(posedge clk) begin if (go) m[d] <= a;\n"
            "        if (a == 4'd9) for (i = 0; i < 64; i = i + 1) "
            "m[i] <= 4'd0; end\n")
    split = ("    always @(posedge clk or posedge d[0]) if (d[0]) "
             "for (i = 0; i < 64; i = i + 1) m[i] <= 4'd0;\n"
             "        else if (go) m[d] <= a;\n")
    for block in (kept, split):
        got = checks.busy(row(THREE % (
            "    reg [3:0] m [0:63]; integer i;\n" + block
            + "    always @(posedge clk) assert (m[1] == m[1]);\n")), tmp_path)
        assert got.ok is True, got.why
        assert got.numbers["registers"] == 5
    # copies of a block are registers of their own
    lanes = THREE % ("    genvar g; generate for (g = 0; g < 3; g = g + 1) "
                     "begin : lane\n        reg n = 1'b0;\n"
                     "        always @(posedge clk) n <= !n; end endgenerate\n"
                     "    always @(posedge clk) assert (lane[0].n == lane[1].n"
                     " && lane[2].n == lane[0].n);\n")
    assert checks.busy(row(lanes), tmp_path).numbers["registers"] == 7


@needs_tools
def test_registers_nothing_uses_are_not_counted(tmp_path):
    """Neither to make a still design look busy nor to hold it back."""
    junk = "".join(f"    reg j{i} = 0; always @(posedge clk) j{i} <= !j{i};\n"
                   for i in range(9))
    still = ("    reg s1 = 0, s2 = 0;\n    always @(posedge clk) begin "
             "s1 <= s1; s2 <= s2; end\n"
             "    always @(posedge clk) assert (!s1 && !s2);\n")
    got = checks.busy(row(THREE % (junk + still)), tmp_path)
    assert got.ok is False and got.numbers["registers"] == 6
    assert got.numbers["did_not_change"] == ["register `s1`", "register `s2`"]


# a counter that sends `late` high after {} cycles, and a second output
SLOW = PLAIN.replace("output wire busy", "output wire late_o, output wire busy"
                     ).replace("    assign busy", """    reg [9:0] n = 10'd0;
    always @(posedge clk) if (go && n != 10'd{}) n <= n + 10'd1;
    assign late_o = n == 10'd{};
    assign busy""")


def slow(cycles, text=SLOW):
    return text.replace("{}", str(cycles))


@needs_tools
def test_an_output_may_take_up_to_300_cycles(tmp_path):
    """His point 1a, 28 Dec: a `ready` that falls once 32 places are full is
    slow, not dead. The registers still have to move within 30 cycles."""
    quick = checks.busy(row(slow(20)), tmp_path)
    assert quick.ok is True and quick.numbers["outputs_in_a_run_of_their_own"] == {}
    got = checks.busy(row(slow(40)), tmp_path)
    assert got.ok is True, got.why
    assert got.numbers["outputs_in_a_run_of_their_own"]["late_o"] == 40
    assert "job.sby" in got.logs["output_run_01"]
    assert checks.busy(row(slow(299)), tmp_path).ok is True


@needs_tools
def test_a_slow_output_beside_a_second_clock(tmp_path):
    """p3_003 of the pilot has two clocks: neither may be held steady."""
    text = SLOW.replace("input wire clk,", "input wire clk, input wire clk2,"
                        ).replace("    assign busy", """
    reg other = 1'b0;
    always @(posedge clk2) other <= !other;
    assign busy""").replace("go && a[0]", "go && a[0] && other")
    got = checks.busy(row(slow(40, text)), tmp_path)
    assert got.ok is True, got.why
    assert "way__" in got.logs["output_run_01"]


@needs_tools
def test_a_slow_output_beside_an_array_read_past_its_end(tmp_path):
    """24 places and a 5-bit place number, as in p3_003 of the pilot: the
    tool found the run and then crashed writing it down."""
    text = SLOW.replace("    assign busy", """    reg [3:0] m [0:23];
    integer i; initial for (i = 0; i < 24; i = i + 1) m[i] = 4'd0;
    always @(posedge clk) if (go) m[n[4:0]] <= d;
    assign busy""").replace("go && a[0]", "go && a[0] && m[n[4:0]][0]"
                            ).replace("n == 10'd{};", "n == 10'd{} && |m[n[4:0]];")
    turns = text.replace("if (go && n", "if (d == n[3:0] && n")
    for v in (text, turns):
        got = checks.busy(row(slow(40, v)), tmp_path)
        assert got.ok is True, got.why


def out_of_time(monkeypatch, *goals):
    """The solver runs out of time on these questions."""
    real = checks._cover

    def cover(row, netlist, work, goal, *limit):
        rc, *rest = real(row, netlist, work, goal, *limit)
        return (checks.OUT_OF_TIME if goal in goals else rc, *rest)
    monkeypatch.setattr(checks, "_cover", cover)


@needs_tools
def test_when_one_run_for_all_takes_too_long_the_easier_questions_are_asked(
        tmp_path, monkeypatch):
    """30 Dec 2026: two designs of the sprint's first run got "no answer".
    One run that changes the registers and every output at once is hard to
    search for; the rule lets each output change in a run of its own."""
    out_of_time(monkeypatch, checks.ALL_AT_ONCE)
    got = checks.busy(row(slow(40)), tmp_path)
    assert got.ok is True, got.why
    assert got.numbers["outputs_in_a_run_of_their_own"]["late_o"] >= 40
    still = checks.busy(row(PLAIN.replace("go && a[0]", "go && !go")),
                        tmp_path)
    assert still.ok is False and "`busy`" in still.why


@needs_tools
def test_no_time_for_the_registers_either_is_no_answer(tmp_path, monkeypatch):
    out_of_time(monkeypatch, checks.ALL_AT_ONCE, checks.REGISTERS)
    got = checks.busy(row(PLAIN), tmp_path)
    assert got.ok is None and "ran out of time" in got.why


@needs_tools
def test_an_output_later_than_300_cycles_is_not_busy(tmp_path):
    got = checks.busy(row(slow(310)), tmp_path)
    assert got.ok is False
    assert "300" in got.why and "`late_o`" in got.why


@needs_tools
def test_registers_get_no_more_than_30_cycles(tmp_path):
    text = SLOW.replace("    assign late_o = n == 10'd{};", """
    reg w0 = 1'b0, w1 = 1'b0;
    always @(posedge clk) begin w0 <= n == 10'd{}; w1 <= w0; end
    assign late_o = w0 && w1;""")
    got = checks.busy(row(slow(40, text)), tmp_path)
    assert got.ok is False                      # 5 of its 7 registers move
    assert "`w0`" in got.why and "register" in got.why
    assert checks.busy(row(slow(20, text)), tmp_path).ok is True


@needs_tools
def test_a_slow_run_obeys_the_assumes_too(tmp_path):
    rule = "    always @(*) assume (go || n >= 10'd35);\n"
    never = "    always @(*) assume (!go || n < 10'd35);\n"
    assert checks.busy(row(slow(40).replace("    always @(posedge clk) assert",
                       rule + "    always @(posedge clk) assert")),
                       tmp_path).ok is True
    got = checks.busy(row(slow(40).replace("    always @(posedge clk) assert",
                      never + "    always @(posedge clk) assert")), tmp_path)
    assert got.ok is False and "`late_o`" in got.why


@needs_tools
def test_a_wait_that_needs_many_inputs_to_take_turns(tmp_path):
    """No steady input gets there in time, so the full search finds it."""
    turns = SLOW.replace("if (go && n", "if (d == n[3:0] && n")
    got = checks.busy(row(slow(40, turns)), tmp_path)
    assert got.ok is True
    assert got.numbers["outputs_in_a_run_of_their_own"]["late_o"] == 40


@needs_tools
def test_an_output_the_text_sets_to_a_number_is_skipped(tmp_path):
    """`assign resp = 2'b00;` says what it is. An output that logic holds
    still does not, and neither does a register nothing changes."""
    fixed = slow("2'b01;", SLOW.replace("n == 10'd{}", "2'b01").replace(
        "{}", "5").replace("output wire late_o", "output wire [1:0] late_o"))
    got = checks.busy(row(fixed), tmp_path)
    assert got.ok is True, got.why
    assert got.numbers["outputs_set_to_a_number"] == ["late_o"]
    for dead in ("go && 1'b0", "n == 10'd600", "never"):
        text = SLOW.replace("n == 10'd{}", dead).replace("{}", "5")
        if dead == "never":
            text = text.replace("    assign late_o", "    reg never = 1'b0;\n"
                                "    always @(posedge clk) never <= never;\n"
                                "    assign late_o")
        got = checks.busy(row(text), tmp_path)
        assert got.ok is False and "`late_o`" in got.why, dead


@needs_tools
def test_most_outputs_must_still_change(tmp_path):
    """Two outputs of its three set to numbers: too little is left."""
    text = PLAIN.replace("output wire busy", "output wire x, output wire busy"
                         ).replace("assign busy = go && a[0];",
                                   "assign busy = 1'b1; assign x = 1'b0;")
    got = checks.busy(row(text), tmp_path)
    assert got.ok is False and "`busy`" in got.why and "`x`" in got.why


# an alarm that rises when two registers differ, which they never do, and
# whose silence is what the property says (30 Dec 2026)
ALARM = PLAIN.replace("output wire busy", "output wire bad, output wire busy"
                      ).replace("    assign busy", "    assign bad = a != e;\n"
                                "    assign busy")


def alarm(prop, text=ALARM):
    return text.replace("assert (a == e)", f"assert ({prop})")


@needs_tools
def test_an_alarm_the_property_keeps_silent_is_not_counted(tmp_path):
    """Rishab, 30 Dec: "An output is also not counted if the property names
    it, and the property and the facts together prove it never changes." """
    got = checks.busy(row(alarm("!bad")), tmp_path)
    assert got.ok is True, got.why
    assert got.numbers["outputs_the_property_holds_still"] == ["bad"]
    assert list(got.numbers["outputs_in_a_run_of_their_own"]) == ["busy"]
    log = got.logs["output_held_still_01"]
    assert "mode prove" in log and "DONE (PASS" in log


@needs_tools
def test_the_facts_help_to_show_that_the_alarm_is_silent(tmp_path):
    text = alarm("!(bad && go)").replace("bad = a != e;",
                                         "bad = a != e && d[0];")
    got = checks.busy(row(text, ["a == e"]), tmp_path)
    assert got.ok is True, got.why
    assert got.numbers["outputs_the_property_holds_still"] == ["bad"]
    assert "a == e" in got.logs["output_held_still_01"]
    got = checks.busy(row(text), tmp_path)
    assert got.ok is False and "`bad`" in got.why
    assert got.numbers["outputs_the_property_holds_still"] == []


@needs_tools
@pytest.mark.parametrize("prop", ["a == e", "a == e /* bad */", "!badly"])
def test_a_silent_output_the_property_does_not_name_still_counts(tmp_path,
                                                                 prop):
    text = alarm(prop).replace("    assign bad ", "    wire badly = a != e;\n"
                               "    assign bad ")
    got = checks.busy(row(text, ["a == e"]), tmp_path)
    assert got.ok is False and "`bad`" in got.why


@needs_tools
def test_a_named_output_that_can_change_is_searched_for_as_before(tmp_path):
    """Named and slow: it changes after 40 cycles, so it is not left out.
    Named and too slow: it changes after 600, so nothing proves it never
    does, and the rule turns the design away as it did."""
    text = slow(40).replace("assert (a == e)",
                            "assert (late_o == (n == 10'd40))")
    got = checks.busy(row(text), tmp_path)
    assert got.ok is True, got.why
    assert got.numbers["outputs_the_property_holds_still"] == []
    assert got.numbers["outputs_in_a_run_of_their_own"]["late_o"] == 40
    got = checks.busy(row(text.replace("10'd40", "10'd600")), tmp_path)
    assert got.ok is False and "`late_o`" in got.why


@needs_tools
def test_silent_alarms_and_plain_numbers_are_under_half_together(tmp_path):
    """"More than half of the outputs must still be left." """
    one = alarm("!bad").replace("output wire busy", "output wire x, "
                                "output wire busy").replace(
        "    assign busy", "    assign x = 1'b0;\n    assign busy")
    got = checks.busy(row(one), tmp_path)           # 2 of its 4 are left
    assert got.ok is False and "`bad`" in got.why and "`x`" in got.why
    more = one.replace("output wire busy", "output wire y, output wire busy"
                       ).replace("    assign busy", "    assign y = !go;\n"
                                 "    assign busy")
    assert checks.busy(row(more), tmp_path).ok is True      # 3 of its 5


@needs_tools
def test_a_fact_that_cannot_be_put_in_leaves_the_output_counted(tmp_path):
    got = checks.busy(row(alarm("!bad"), ["a == $anyconst"]), tmp_path)
    assert got.ok is False and "`bad`" in got.why


# --- rule 6: no tricks in the design's own text ----------------------------

@needs_tools
def test_an_ordinary_design_has_no_tricks():
    got = checks.no_tricks(row(PLAIN))
    assert got.ok is True, got.why


FN = "    function f; input x; %s endfunction\n    wire y = f(go);\n"
TRICKS = {
    "the reset-only word": ("    always @(*) if ($initstate) assert (a == 0);\n", "initstate"),
    "a value the solver picks": ("    wire [3:0] p = $anyconst;\n", "solver"),
    "the same as a mark on a wire": ("    (* anyseq *) wire [3:0] p;\n", "solver"),
    "a signal nothing sets": ("    wire [3:0] p;\n    always @(posedge clk) assert (p == p);\n", "nothing sets"),
    "a function that sets a register": (FN % "begin c = 4'd1; f = 1'b1; end", "writes 'c'"),
    "a task that sets a register": ("    reg q;\n    task t; q = 1'b1; endtask\n", "writes 'q'"),
    "an undefined value": ("    reg p = 0; always @(posedge clk) p <= 1'bx;\n"
                           "    wire y = p;\n", "undefined"),
    "a floating value": ("    wire [3:0] p = 4'bzz01;\n", "undefined"),
    "a bit that is not there": ("    wire p = a[7];\n", "does not have"),
    "two places, one a constant": ("    wire p; assign p = 1'b0; assign p = "
                                   "a == 4'd7;\n    always @(*) assert (!p);\n",
                                   "two places"),
    "an assume that sets": ("    reg p; always @(*) assume ((p = a[0]) == "
                            "a[0]);\n", "sets a signal"),
    "a cover that sets": ("    reg p; always @(*) cover ((p = a[0]) == "
                          "a[0]);\n", "sets a signal"),
    "an assertion hidden by comment marks": (
        "    reg p;\n    // /*\n    always @(*) assert ((p = a[0]) == a[0]);\n"
        "    // */\n", "sets a signal"),
    "a register set in two blocks": ("    always @(posedge clk) if (d[0]) e <= 4'd0;\n", "`e`"),
}


@needs_tools
@pytest.mark.parametrize("name", TRICKS)
def test_each_trick_is_named(name):
    text, word = TRICKS[name]
    got = checks.no_tricks(row(THREE % text))
    assert got.ok is False and word in got.why


@needs_tools
def test_patterns_and_checks_that_only_look_are_fine():
    v = THREE % ("    reg [1:0] p; always @(*) casez (a) 4'b1???: p = 2'd1;\n"
                 "        4'b01??: p = 2'd2; default: p = 2'd0; endcase\n"
                 "    always @(posedge clk) assert (p <= 2'd2);\n"
                 "    always @(posedge clk) cover (a >= 4'd3 && b <= 4'd9);\n"
                 "    wire [7:0] hex = 8'hf1; wire zx = hex[7];\n"
                 "    always @(*) assert (zx);\n")
    got = checks.no_tricks(row(v))
    assert got.ok is True, got.why


@needs_tools
def test_a_named_constant_that_sets_a_signal_is_a_trick():
    v = "`define SET (c = 4'd1)\n" + PLAIN
    got = checks.no_tricks(row(v))
    assert got.ok is False and "`SET" in got.why
    fine = "`define FOUR 4'd4\n" + PLAIN
    assert checks.no_tricks(row(fine)).ok is True


@needs_tools
def test_an_assertion_that_sets_a_signal_is_a_trick():
    v = PLAIN.replace("assert (a == e)", "assert ((c = a) == a)")
    assert checks.no_tricks(row(v)).ok is False


@needs_tools
def test_functions_and_tasks_that_only_compute_are_fine():
    v = THREE % (FN % "f = x ^ a[0];" + "    task nothing; input x; reg z; "
                 "begin z = x; end endtask\n")
    got = checks.no_tricks(row(v))
    assert got.ok is True, got.why


HAND = """module h (input wire clk, input wire rst, input wire valid,
          input wire [7:0] data, input wire out_ready,
          output wire ready, output wire [2:0] count_o);
    reg [2:0] count = 0; reg seen = 0; reg [7:0] kept = 0;
    assign ready = count < 3'd4; assign count_o = count;
    wire take = valid && ready, give = out_ready && count != 0;
    always @(posedge clk) begin seen <= 1; if (take) kept <= data;
        if (rst) count <= 0; else count <= count + take - give; end
    always @(posedge clk) assert (count <= 3'd4);
%s
endmodule
"""
FINE = {
    "valid stays high until ready": "always @(posedge clk) if (seen && !$past(rst) && $past(valid) && !$past(ready)) assume (rst || valid);",
    "data holds still": "always @(posedge clk) if (seen && $past(valid) && !$past(ready)) assume ($stable(data));",
    "no request while full": "always @(*) if (count_o == 3'd4) assume (!valid);",
    "an input value never sent": "always @(*) assume (data != 8'hFF);"}
STUCK = {
    "limits an output": "always @(*) assume (count_o < 3'd3);",
    "nothing allowed when full": "always @(*) if (count_o == 3'd4) assume (valid && !valid);",
    "an output hidden beside an input": "always @(*) assume ((data != 0 || data == 0) && count_o != 3'd2);",
    "shuts everything off": "always @(*) assume (1'b0);"}


@needs_tools
@pytest.mark.parametrize("name", FINE)
def test_an_input_rule_that_always_leaves_a_choice_is_fine(name, tmp_path):
    got = checks.input_rules(row(HAND % FINE[name], top="h"), tmp_path)
    assert got.ok is True, got.why


@needs_tools
@pytest.mark.parametrize("name", STUCK)
def test_an_input_rule_that_can_leave_no_choice_fails(name, tmp_path):
    got = checks.input_rules(row(HAND % STUCK[name], top="h"), tmp_path)
    assert got.ok is False and "no input" in got.why


@needs_tools
def test_a_design_with_no_input_rules_needs_no_check(tmp_path):
    got = checks.input_rules(row(PLAIN), tmp_path)
    assert got.ok is True and got.numbers["assumes"] == 0


# --- rule 3: too hard for pdr ----------------------------------------------

WIDE = PLAIN.replace("[3:0]", "[23:0]").replace("4'd", "24'd").replace(
    "assert (a == e)", "assert (a != 24'd3 || e == 24'd3)")


@needs_tools
def test_no_answer_after_pdrs_own_full_time(tmp_path):
    """sby's clock also runs while yosys reads the design, and while other
    programs use the machine; only the time pdr itself worked counts."""
    def orphans():
        out = subprocess.run(["ps", "-Aww", "-o", "pid=", "-o", "ppid=", "-o",
                              "command="], text=True,
                             capture_output=True).stdout.splitlines()
        return {l.split()[0] for l in out if l.split()[1] == "1"
                and "yosys-abc" in l}
    before = orphans()
    got = checks.too_hard_for_pdr(row(WIDE), tmp_path, 3)
    assert got.ok is True, got.why
    assert 3 <= got.numbers["pdr_seconds"] < 6
    assert "stopped by the checker" in got.logs["pdr"]
    assert "engine_0: starting process" in got.logs["pdr"]
    assert orphans() <= before                  # nothing is left running


@needs_tools
def test_a_design_pdr_solves_is_not_hard(tmp_path):
    got = checks.too_hard_for_pdr(row(PLAIN), tmp_path, 60)
    assert got.ok is False and "proves" in got.why
    wrong = PLAIN.replace("assert (a == e)", "assert (a != 4'd3)")
    got = checks.too_hard_for_pdr(row(wrong), tmp_path, 60)
    assert got.ok is False and "breaks" in got.why


def fake_sby(tmp_path, monkeypatch, script):
    (tmp_path / "bin").mkdir()
    sby = tmp_path / "bin" / "sby"
    sby.write_text("#!/bin/bash\nmkdir -p job\n" + script)
    sby.chmod(0o755)
    monkeypatch.setenv("PATH", f"{tmp_path / 'bin'}:/usr/bin:/bin")


@pytest.mark.parametrize("script, ok", [
    ("echo 'DONE (PASS, rc=0)' > job/logfile.txt; exit 0", False),
    ("echo 'DONE (FAIL, rc=2)' > job/logfile.txt; exit 2", False),
    ("echo 'engine_0: finished (returncode=-9)' > job/logfile.txt; exit 16", None),
    ("echo 'syntax error' > job/logfile.txt; exit 1", None),
    ("echo 'DONE (UNKNOWN, rc=4)' > job/logfile.txt; exit 4", None),
    ("echo 'Reached TIMEOUT' > job/logfile.txt; exit 8", None),
    ("echo 'engine_0: Property proved' > job/logfile.txt; exit 8", False)])
def test_only_pdr_working_its_full_time_counts(monkeypatch, tmp_path, script, ok):
    fake_sby(tmp_path, monkeypatch, script)
    assert checks.too_hard_for_pdr(row(PLAIN), tmp_path / "w", 60).ok is ok


def test_a_pdr_that_is_held_up_is_no_answer(monkeypatch, tmp_path):
    """Running, but asleep: a crowded machine must not make a design hard."""
    fake_sby(tmp_path, monkeypatch, "exec -a yosys-abc sleep 30")
    monkeypatch.setattr(checks, "patience_s", lambda limit: 2)
    got = checks.too_hard_for_pdr(row(PLAIN), tmp_path / "w", 1)
    assert got.ok is None and "never got" in got.why


def test_processor_times_are_read_as_ps_writes_them():
    for text, s in (("0:19.52", 19.52), ("3:26.82", 206.82),
                    ("00:01:05", 65), ("1-02:00:00", 93600)):
        assert checks.seconds_of(text) == pytest.approx(s)


# --- rules 1, 2 and 4: the proof -------------------------------------------

@needs_tools
def test_spare_facts_go_first_longest_first_and_the_proof_is_kept(tmp_path):
    # a == e is the property; "a == b" and the long one add nothing
    v = PLAIN.replace("assert (a == e)", "assert (a != 4'd3 || e == 4'd3)")
    got = checks.proven(row(v, ["a == b", "a == e", "(a + 4'd0) == (e + 4'd0)"]),
                        tmp_path)
    assert got.ok is True
    assert got.numbers["facts"] == ["a == e"]
    assert got.numbers["removed"] == ["(a + 4'd0) == (e + 4'd0)", "a == b"]
    assert "DONE (PASS" in got.logs["proven_with_its_facts"]


@needs_tools
def test_a_false_fact_is_not_proven(tmp_path):
    assert checks.proven(row(PLAIN, ["a == 4'd0"]), tmp_path).ok is False


@needs_tools
def test_without_facts_a_real_counterexample_is_needed(tmp_path):
    wide = PLAIN.replace("[3:0]", "[7:0]").replace("4'd", "8'd").replace(
        "assert (a == e)", "assert (a != 8'd200 || e == 8'd200)")
    got = checks.needs_facts(row(wide), tmp_path)
    assert got.ok is True and got.numbers["steps_back"] == 24
    assert "FAIL" in got.logs["without_facts"]
    assert "counterexample" in got.logs["without_facts"]
    assert checks.needs_facts(row(PLAIN), tmp_path).ok is False


@needs_tools
def test_every_fact_is_dropped_in_turn(tmp_path):
    v = PLAIN.replace("assert (a == e)", "assert (a != 4'd3 || e == 4'd3)")
    chain = ["a == b", "b == c", "c == e"]
    got = checks.each_fact_needed(row(v), chain, tmp_path)
    assert got.ok is True and len(got.logs) == 3
    spare = checks.each_fact_needed(row(v), chain + ["a == c"], tmp_path)
    assert spare.ok is False
    few = checks.each_fact_needed(row(v), ["a == e"], tmp_path)
    assert few.ok is False and "3" in few.why


@needs_tools
def test_a_grown_design_must_need_more_than_its_parents_facts(tmp_path):
    v = PLAIN.replace("assert (a == e)", "assert (a != 4'd3 || e == 4'd3)")
    enough = checks.needs_a_new_fact(row(v), ["a == e"], tmp_path)
    assert enough.ok is False
    short = checks.needs_a_new_fact(row(v), ["a == b", "gone_now == a"],
                                    tmp_path)
    # the fact about a signal that is gone (or only renamed) was not tried
    assert short.ok is None and "`gone_now == a`" in short.why
    assert short.numbers["parent_facts_that_do_not_fit"] == ["gone_now == a"]
    new = checks.needs_a_new_fact(row(v), ["a == b"], tmp_path)
    assert new.ok is True


def test_one_fact_cut_in_pieces_is_counted_apart():
    cut = ["a[7:0] == e[7:0]", "a[15:8]==e[15:8]", "a[23:16] == e[23:16]"]
    assert checks.different_facts(cut) == 1
    assert checks.different_facts(["slot0_v == 1'b1", "slot1_v == 1'b1"]) == 1
    assert checks.different_facts(["a == b", "b == c", "a <= 4'd3"]) == 3


# --- rules 5b, 5c, 5d ------------------------------------------------------

def test_length_and_copies():
    assert checks.short_enough(row("x\n" * 1500)).ok is True
    assert checks.short_enough(row("x\n" * 1501)).ok is False
    lines = checks.short_enough(row("a\n\n// note\n  \nb // c\n")).numbers
    assert lines == {"lines": 5, "code_lines": 2}
    renamed = re.sub(r"\b([abce])\b", r"\1_new", PLAIN).replace("4'd1", "4'd3")
    same = checks.not_a_copy(row("// a licence\n" + renamed), {"first": PLAIN})
    assert same.ok is False and "first" in same.why
    assert same.numbers["closest_share"] == 1.0
    # comment marks do not hide the design from the comparison
    hidden = PLAIN.replace("    reg [3:0] a", "// x /* y\n    reg [3:0] a"
                           ) + "// z */ w\n"
    assert checks.not_a_copy(row(hidden), {"first": PLAIN}).ok is False
    other = checks.not_a_copy(row(HAND % ""), {"first": PLAIN})
    assert other.ok is True and other.numbers["closest"] == "first"
    assert checks.not_a_copy(row(PLAIN), {}).ok is True


@pytest.mark.parametrize("label, ok", [("good", True), ("weak", True),
                                       ("wrong", False), (None, None),
                                       ("", None)])
def test_the_label(label, ok):
    assert checks.labeled({"label": label} if label is not None else None
                          ).ok is ok


def test_the_held_out_kinds():
    kinds = {checks.kind_code("Card shuffler")}
    assert "Card" not in "".join(kinds)              # never the name itself
    assert checks.kind_allowed("Card shuffler: deals cards", kinds).ok is False
    assert checks.kind_allowed("Clock divider: slows", kinds).ok is True
    assert checks.kind_allowed("Clock divider: slows", None).ok is None
    assert checks.kind_allowed(None, kinds).ok is None


def test_the_held_out_kinds_can_come_as_codes(tmp_path):
    """The cloud gets no names, only codes, in one file (29 Dec 2026)."""
    names = tmp_path / "names"
    names.mkdir()
    (names / "kinds_unseen_t.txt").write_text(
        "Card  shuffler: deals\nToll gate: opens\n")
    codes = checks.held_out_codes(names)
    file = tmp_path / "codes.txt"
    file.write_text("# what this is\n" + "\n".join(sorted(codes)) + "\n")
    assert checks.held_out_codes(file) == codes
    assert checks.kind_allowed("card shuffler: again", codes).ok is False
    file.write_text("Card shuffler: deals\n")
    with pytest.raises(checks.CouldNotCheck, match="not codes"):
        checks.held_out_codes(file)
    file.write_text("# nothing\n")
    assert checks.held_out_codes(file) is None
    assert checks.held_out_codes(tmp_path / "absent.txt") is None


@pytest.mark.parametrize("abc", [
    "/x/oss-cad-suite/libexec/yosys-abc -c read_aiger m.aig; pdr",
    # the Linux bundle starts every tool through its own loader
    '/opt/oss-cad-suite/lib/ld-linux-x86-64.so.2 --inhibit-cache '
    '--inhibit-rpath  --library-path /opt/oss-cad-suite/lib '
    '/opt/oss-cad-suite/libexec/yosys-abc -c read_aiger m.aig; pdr'])
def test_pdrs_own_time_is_read_on_both_machines(monkeypatch, abc):
    ps = ("  10     1 00:00:01 python3 sby -f job.sby\n"
          "  11    10 00:00:00 bash -c cd job; yosys-abc -c 'read_aiger'\n"
          f"  12    11 00:01:05 {abc}\n"
          "  13     1 00:09:00 /x/libexec/yosys-abc -c somebody else's\n"
          "  14    10 00:07:00 /x/libexec/yosys -ql design.log\n")
    monkeypatch.setattr(checks.subprocess, "run", lambda *a, **k: (
        subprocess.CompletedProcess(a, 0, ps, "")))
    assert checks._pdr_worked_s(10) == 65


@pytest.mark.parametrize("limit, third", [(60, 20), (600, 200)])
@pytest.mark.parametrize("lucky, ok", [(None, True), (1, False), (3, False)])
def test_pdr_is_asked_again_with_other_starting_numbers(
        monkeypatch, tmp_path, lucky, ok, limit, third):
    """29 Dec: on one file pdr needed 2 s in three runs and over 60 s in
    others, so one run without an answer can be bad luck."""
    asked = []

    def run_pdr(folder, top, limit_s, extra, seed=None):
        asked.append((seed, limit_s))
        (folder / "job").mkdir()
        solved = seed is not None and seed == lucky
        (folder / "job" / "logfile.txt").write_text(
            "DONE (PASS, rc=0)" if solved else "working")
        return (0, 2.0, None) if solved else (None, limit_s + .2, "stopped")
    monkeypatch.setattr(checks, "_run_pdr", run_pdr)
    got = checks.too_hard_for_pdr(row(PLAIN), tmp_path, limit)
    assert got.ok is ok
    assert asked == [(None, limit), (1, third), (2, third), (3, third)][
        :1 + (lucky or 3)]
    assert set(got.logs) == {"pdr"} | {f"pdr_again_{s}" for s, _ in asked[1:]}
    assert len(got.numbers["pdr_again_seconds"]) == len(asked) - 1
    assert got.numbers["pdr_seconds"] == limit + .2
    if lucky:
        assert f"starting number {lucky}" in got.why


@needs_tools
def test_the_starting_number_reaches_pdr(tmp_path):
    got = checks.too_hard_for_pdr(row(WIDE), tmp_path, 1)
    assert got.ok is True, got.why
    assert "abc pdr -S 2" in got.logs["pdr_again_2"]
