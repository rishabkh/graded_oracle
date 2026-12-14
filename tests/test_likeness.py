"""The copy measure (14 Dec 2026 plan, task A4).

initiator/likeness.py measures how alike two designs are the way the
6 Dec check did: comments removed, every name made ID and every number
NUM (Verilog keywords, operators and punctuation kept), then the share of
5-token windows the two have in common (Jaccard). 0.7 or more to a kept
design is a copy; above 0.4 to the worked example a design was shown is
copying the example.
"""
import json
import statistics
import sys
from itertools import combinations
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))
sys.path.insert(0, str(ROOT / "initiator"))

import likeness as lk                                            # noqa: E402

PILOT = ROOT / "extender" / "corpus_initiator_pilot_300_and_grown_2026-11-14.jsonl"
EXEMPLARS = json.loads((ROOT / "initiator" / "exemplars.json").read_text())
EXEMPLAR_VERILOG = [e["verilog"] for e in EXEMPLARS.values()]

D = """module counter_gate (
    input wire clk,
    input wire rst,
    input wire go,
    output reg [3:0] count,
    output reg done
);
    // counts up while go is high
    initial begin count = 4'd0; done = 1'b0; end
    always @(posedge clk) begin
        if (rst) begin
            count <= 4'd0;
            done <= 1'b0;
        end else if (go && count != 4'd9) begin
            count <= count + 4'd1;
            done <= (count == 4'd8);
        end
    end
    always @(posedge clk) assert (!done || count == 4'd9);
endmodule
"""

# every name changed, every width changed, comments different
D_RENAMED = """module tally_unit (
    input wire ck,
    input wire reset_q,
    input wire enable_now,
    output reg [7:0] tally,
    output reg finished
);
    /* a different note */
    initial begin tally = 8'd0; finished = 1'b0; end
    always @(posedge ck) begin
        if (reset_q) begin
            tally <= 8'd0;
            finished <= 1'b0;
        end else if (enable_now && tally != 8'd200) begin
            tally <= tally + 8'd1;
            finished <= (tally == 8'd199);
        end
    end
    always @(posedge ck) assert (!finished || tally == 8'd200);
endmodule
"""


def test_masking():
    assert lk.masked_tokens("always @(posedge clk) q <= d + 4'd1; // x") == \
        ["always", "@", "(", "posedge", "ID", ")", "ID", "<=", "ID", "+",
         "NUM", ";"]


def test_numbers_system_names_and_long_operators():
    assert lk.masked_tokens("x = 8'hFF + 'b0 + 32'sd5 + 1_000 + 2'bx1;") == \
        ["ID", "=", "NUM", "+", "NUM", "+", "NUM", "+", "NUM", "+", "NUM",
         ";"]
    assert lk.masked_tokens("assert ($onehot(s) && a === b || c |-> d);") \
        == ["assert", "(", "$onehot", "(", "ID", ")", "&&", "ID", "===",
            "ID", "||", "ID", "|->", "ID", ")", ";"]


def test_renamed_copy_is_a_copy():
    assert lk.likeness(D, D_RENAMED) >= 0.95


def test_examples_are_far_apart():
    assert all(lk.likeness(a, b) < 0.4
               for a, b in combinations(EXEMPLAR_VERILOG, 2))


def test_too_short_or_empty_is_zero():
    assert lk.likeness("", D) == 0.0
    assert lk.likeness("wire a;", "wire a;") == 0.0       # under 5 tokens


def test_closest_skips_the_design_itself():
    pool = {"self": D, "copy": D_RENAMED, "other": EXEMPLAR_VERILOG[0]}
    best, value = lk.closest(D, pool, skip="self")
    assert best == "copy" and value >= 0.95
    assert lk.closest(D, {}) == (None, 0.0)


@pytest.mark.skipif(not PILOT.exists(), reason="pilot corpus not here")
def test_pilot_starts_match_6_dec():
    rows = [json.loads(l) for l in PILOT.read_text().splitlines()]
    starts = [r["verilog"] for r in rows if r["id"].startswith("p0_")]
    assert len(starts) == 254
    sets = [lk.windows(v) for v in starts]
    vals = [lk.jaccard(a, b) for a, b in combinations(sets, 2)]
    # 6 Dec: median 0.191, highest 0.575
    assert max(vals) < 0.7
    assert 0.12 <= statistics.median(vals) <= 0.28


def _write(path, rows):
    path.write_text("".join(json.dumps(r) + "\n" for r in rows))
    return path


def test_cli_lists_copies_and_copies_of_the_shown_example(tmp_path, capsys):
    onehot = EXEMPLARS["B_onehot"]["verilog"]
    shown_copy = onehot.replace("onehot_fsm", "ring_mover") \
                       .replace("step", "advance")
    designs = _write(tmp_path / "designs.jsonl", [
        {"id": "p0_000", "verilog": D, "exemplar_id": "A_fifo"},
        {"id": "p0_001", "verilog": D_RENAMED, "exemplar_id": "C_kitest"},
        # its example comes from the log: attempt 7 was shown B_onehot
        {"id": "p0_002", "verilog": shown_copy, "source_run_id": "r1",
         "source_attempt": 7},
        {"id": "p0_003", "verilog": EXEMPLARS["D_timer64"]["verilog"]
         .replace("timer", "clock_down"), "exemplar_id": "A_fifo"},
    ])
    log = _write(tmp_path / "log.jsonl", [
        {"run_id": "r1", "attempt": 7, "exemplar_id": "B_onehot"}])
    assert lk.main(["--designs", str(designs), "--log", str(log),
                    "--exemplars",
                    str(ROOT / "initiator" / "exemplars.json")]) == 0
    out = capsys.readouterr().out
    assert "pairs at 0.7 or more: 1" in out
    assert "p0_000 ~ p0_001" in out
    assert "above 0.4 to the example shown: 1" in out
    assert "p0_002 ~ B_onehot" in out
    assert "p0_003" not in out.split("above 0.4 to the example shown")[1]
    assert "median" in out and "99th percentile" in out


def test_cli_compares_against_kept_designs(tmp_path, capsys):
    designs = _write(tmp_path / "new.jsonl", [{"id": "n0_000", "verilog": D}])
    kept = _write(tmp_path / "kept.jsonl",
                  [{"id": "p0_000", "verilog": D_RENAMED},
                   {"id": "p0_001", "verilog": EXEMPLAR_VERILOG[0]}])
    assert lk.main(["--designs", str(designs), "--against", str(kept)]) == 0
    out = capsys.readouterr().out
    assert "n0_000 ~ p0_000" in out
