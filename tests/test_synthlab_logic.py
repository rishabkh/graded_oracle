"""Rule 5c's second comparison (his point 1b, 28 Dec 2026): only the logic
each property depends on, so a copy with a big unused block added still
counts as a copy."""
import re
import shutil
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "synthlab" / "done"))
sys.path.insert(0, str(ROOT / "tests"))
import checks                                                     # noqa: E402
import logic                                                      # noqa: E402
from test_synthlab_checks import row                              # noqa: E402

pytestmark = pytest.mark.skipif(shutil.which("yosys") is None,
                                reason="needs yosys")

QUEUE = """module queue #(parameter DEPTH = 4) (input wire clk, input wire push,
    input wire pop, input wire [7:0] d, output wire ready, output wire valid,
    output wire [7:0] q);
    reg [7:0] mem [0:DEPTH-1];
    reg [2:0] wr = 3'd0, rd = 3'd0, count = 3'd0;
    integer i;
    initial for (i = 0; i < DEPTH; i = i + 1) mem[i] = 8'd0;
    assign ready = count < DEPTH;
    assign valid = count != 3'd0;
    assign q = mem[rd[1:0]];
    wire take = push && ready, give = pop && valid;
    always @(posedge clk) begin
        if (take) begin mem[wr[1:0]] <= d; wr <= wr + 3'd1; end
        if (give) rd <= rd + 3'd1;
        count <= count + take - give;
    end
    always @(posedge clk) assert (count == 3'd0 || valid);
    always @(posedge clk) if (count == 3'd0) assert (wr == rd);
endmodule
"""
# another design: a timer that counts down and reloads
TIMER = """module timer (input wire clk, input wire load, input wire [7:0] n,
                          output wire done);
    reg [7:0] left = 8'd0, start = 8'd0;
    reg on = 1'b0;
    always @(posedge clk) if (load) begin left <= n; start <= n; on <= 1'b1; end
        else if (on && left != 8'd0) left <= left - 8'd1;
    assign done = on && left == 8'd0;
    always @(posedge clk) if (!on) assert (left == 8'd0);
endmodule
"""
# a big block the queue's properties do not depend on
JUNK = """    reg [15:0] j [0:7]; reg [15:0] s = 16'd1; reg [3:0] st = 4'd0;
    integer k; initial for (k = 0; k < 8; k = k + 1) j[k] = 16'd0;
    always @(posedge clk) begin
        s <= {s[14:0], s[15] ^ s[13] ^ s[12] ^ s[10]};
        case (st)
            4'd0: if (push) st <= 4'd3;
            4'd3: begin j[s[2:0]] <= s ^ d; st <= 4'd5; end
            4'd5: begin j[s[5:3]] <= j[s[2:0]] + s; st <= 4'd9; end
            4'd9: st <= pop ? 4'd0 : 4'd12;
            default: begin st <= 4'd0; j[0] <= j[7] - s; end
        endcase
    end
    assign junk = j[s[8:6]] ^ {12'd0, st};
"""


def renamed(text):
    for a, b in (("queue", "ledger"), ("count", "held"), ("push", "in_v"),
                 ("pop", "out_r"), ("mem", "cells"), ("wr", "tail"),
                 ("rd", "head"), ("take", "got")):
        text = re.sub(rf"\b{a}\b", b, text)
    return text.replace("DEPTH = 4", "DEPTH = 8").replace("[2:0]", "[3:0]") \
        .replace("3'd", "4'd").replace("[1:0]", "[2:0]")


def with_junk(text, extra=""):
    return text.replace("output wire [7:0] q)",
                        "output wire [7:0] q, output wire [15:0] junk)"
                        ).replace("    always @(posedge clk) assert", JUNK
                                  + extra + "    always @(posedge clk) assert",
                                  1)


def shapes(text, top):
    return logic.shapes(text, top)


def test_a_renamed_copy_is_the_same_logic():
    a, b = shapes(QUEUE, "queue"), shapes(renamed(QUEUE), "ledger")
    assert len(a) == len(b) == 2
    assert [logic.alike(x, y) for x, y in zip(a, b)] == [1.0, 1.0]


def test_two_designs_are_not_alike():
    best = max(logic.alike(x, y) for x in shapes(QUEUE, "queue")
               for y in shapes(TIMER, "timer"))
    assert best < 0.5


def test_an_unused_block_hides_no_copy(tmp_path):
    """The text comparison alone lets it through: that is the hole."""
    copy = row(with_junk(renamed(QUEUE)), top="ledger")
    assert checks.not_a_copy(copy, {"first": QUEUE}).ok is True
    got = logic.new_logic(copy, {"first": shapes(QUEUE, "queue")}, tmp_path)
    assert got.ok is False
    assert "first" in got.why
    assert got.numbers["closest_logic"] == "first"
    assert got.numbers["closest_logic_share"] == 1.0


def test_a_new_design_passes(tmp_path):
    got = logic.new_logic(row(TIMER, top="timer"),
                          {"first": shapes(QUEUE, "queue")}, tmp_path)
    assert got.ok is True and got.numbers["properties"] == 1
    assert got.numbers["new_properties"] == 1
    assert got.numbers["closest_logic_share"] < 0.8
    assert logic.new_logic(row(TIMER, top="timer"), {}, tmp_path).ok is True


@pytest.mark.skipif(shutil.which("sby") is None, reason="needs sby")
def test_a_new_property_must_need_facts_of_its_own(tmp_path):
    """An easy property about the added block does not make a copy new; one
    that cannot be proven alone does."""
    kept = {"first": shapes(QUEUE, "queue")}
    easy = "    always @(posedge clk) if (st == 4'd9) assert (s == s);\n"
    easy2 = "    always @(posedge clk) if (st == 4'd1) assert (j[0] == 16'd0);\n"
    for prop in (easy, easy2.replace("4'd1) assert (j[0] == 16'd0)",
                                     "4'd9) assert (st != 4'd3)")):
        got = logic.new_logic(row(with_junk(renamed(QUEUE), prop),
                                  top="ledger"), kept, tmp_path)
        assert got.ok is False, prop
    hard = ("    reg [7:0] p = 8'd0, r = 8'd0;\n"
            "    always @(posedge clk) if (st == 4'd9) begin"
            " p <= p + s[7:0]; r <= r + s[7:0]; end\n"
            "    always @(posedge clk) assert (p == r || s == 16'd0);\n"
            "    always @(posedge clk) if (st == 4'd3) assert (p[0] == r[0]);\n")
    got = logic.new_logic(row(with_junk(renamed(QUEUE), hard), top="ledger"),
                          kept, tmp_path)
    assert got.ok is True, got.why
    assert got.numbers["properties"] == 4
    assert got.numbers["new_properties"] == 2
    assert "new_properties_without_facts" in got.logs


def test_shapes_are_the_same_every_time_and_on_every_machine():
    """They are saved in git, so no number of this run may be in them."""
    first = shapes(QUEUE, "queue")
    assert first == logic.read(logic.write(first))
    assert sorted(first[1])[0] == sorted(shapes(QUEUE, "queue")[1])[0]
    assert all(re.fullmatch(r"[0-9a-f]{12}", x) for p in first for x in p)


def test_a_design_with_no_readable_property(tmp_path):
    got = logic.new_logic(row(re.sub(r".*assert.*\n", "", TIMER),
                              top="timer"), {}, tmp_path)
    assert got.ok is False and "no property" in got.why
    assert logic.new_logic(row("module x (", top="x"), {}, tmp_path).ok is None
