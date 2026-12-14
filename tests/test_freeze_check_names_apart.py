"""The freeze check pairs a valid and a ready whose names differ (task A9 of
the harder-starting-designs plan, 14 Dec 2026).

The 6 Dec check found the freeze check skipped 131 of the 300 pilot starts,
since their valid and ready had no names that matched, and those held 37
of the 53 wrong designs. p1_034, for one, hands its items out on o_valid
with its receiver's ready on i_out_ready. So an output o_valid also pairs
with an input i_out_ready (or i_out_rdy), and an input i_valid with an
output o_in_ready (or o_in_rdy); every pair found before is found as
before, and comes first. A small command checks every design of a corpus,
so the pilot's designs can be checked again (step 3b, after Rishab's yes).

The pairing and the command are tested without tools (the check itself is
faked there); the simulations need iverilog and yosys (activate hwtools)."""
import json
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))
sys.path.insert(0, str(ROOT / "extender"))

import freeze_check as fc                                        # noqa: E402
from tests.test_freeze_check import (FROZEN, MOVING, _renamed,   # noqa: E402
                                     requires_iverilog)

IN, OUT = ("input", 1), ("output", 1)


def test_o_valid_pairs_with_i_out_ready():
    assert fc.channels({"clk": IN, "o_valid": OUT, "i_out_ready": IN}) == [
        {"name": "o", "valid": "o_valid", "ready": "i_out_ready",
         "side": "out"}]
    assert fc.channels({"o_valid": OUT, "i_out_rdy": IN}) == [
        {"name": "o", "valid": "o_valid", "ready": "i_out_rdy",
         "side": "out"}]
    # p1_034's ports, typed in: both its channels are found now
    p1_034 = {"clk": IN, "i_pulse_valid": IN, "o_pulse_ready": OUT,
              "i_mode": IN, "o_valid": OUT, "i_out_ready": IN,
              "o_data": ("output", 64), "o_trace_valid": OUT,
              "o_trace_bit": OUT, "o_trace_last": OUT, "o_trace_busy": OUT}
    assert [(c["valid"], c["ready"]) for c in fc.channels(p1_034)] == [
        ("i_pulse_valid", "o_pulse_ready"), ("o_valid", "i_out_ready")]


def test_i_valid_pairs_with_o_in_ready():
    assert fc.channels({"clk": IN, "i_valid": IN, "o_in_ready": OUT}) == [
        {"name": "i", "valid": "i_valid", "ready": "o_in_ready",
         "side": "in"}]
    assert fc.channels({"i_valid": IN, "o_in_rdy": OUT}) == [
        {"name": "i", "valid": "i_valid", "ready": "o_in_rdy", "side": "in"}]


def test_old_pairs_unchanged():
    """The cases of the freeze check's own tests pair as before, and where
    an old name and a new one are both there, the old one wins."""
    ports = {"clk": IN, "in_valid": IN, "in_ready": OUT,
             "in_data": ("input", 8), "out_valid": OUT, "out_ready": IN,
             "trace_valid": OUT, "s_axis_tvalid": IN, "s_axis_tready": OUT,
             "rdy": IN}
    assert fc.channels(ports) == [
        {"name": "in", "valid": "in_valid", "ready": "in_ready", "side": "in"},
        {"name": "out", "valid": "out_valid", "ready": "out_ready",
         "side": "out"},
        {"name": "s_axis_t", "valid": "s_axis_tvalid",
         "ready": "s_axis_tready", "side": "in"}]
    in_front = {"clk": IN, "i_ce": IN, "i_req_valid": IN, "o_req_ready": OUT,
                "i_req_data": ("input", 8), "o_word_valid": OUT,
                "i_word_ready": IN}
    assert [(c["valid"], c["ready"]) for c in fc.channels(in_front)] == [
        ("i_req_valid", "o_req_ready"), ("o_word_valid", "i_word_ready")]
    at_the_end = {"clk_i": IN, "req_valid_i": IN, "req_ready_o": OUT,
                  "rsp_valid_o": OUT, "rsp_ready_i": IN}
    assert [(c["valid"], c["ready"]) for c in fc.channels(at_the_end)] == [
        ("req_valid_i", "req_ready_o"), ("rsp_valid_o", "rsp_ready_i")]
    by_way = {"i_valid": IN, "o_ready": OUT, "o_valid": OUT, "i_ready": IN}
    assert [(c["name"], c["ready"]) for c in fc.channels(by_way)] == [
        ("i", "o_ready"), ("o", "i_ready")]
    by_channel = {"i_valid": IN, "i_ready": OUT, "o_valid": OUT,
                  "o_ready": IN}
    assert [(c["name"], c["ready"]) for c in fc.channels(by_channel)] == [
        ("i", "i_ready"), ("o", "o_ready")]
    both = dict(by_way, o_in_ready=OUT, i_out_ready=IN)
    assert [(c["valid"], c["ready"]) for c in fc.channels(both)] == [
        ("i_valid", "o_ready"), ("o_valid", "i_ready")]


def test_other_names_are_still_not_guessed():
    """Only out and in name the far side's ready; a ready pointing the
    same way as the valid never pairs."""
    assert fc.channels({"o_valid": OUT, "i_result_ready": IN}) == []
    assert fc.channels({"o_valid": OUT, "i_out_ready": OUT}) == []
    assert fc.channels({"i_valid": IN, "o_in_ready": IN}) == []
    assert fc.channels({"o_req_valid": OUT, "i_out_ready": IN}) == []


def test_a_design_named_this_way_is_looked_at():
    """Before reading the ports, a design with no valid/ready names that
    match is not checked at all: these names now match."""
    text = "module m (input wire clk, output wire o_valid, " \
           "input wire i_out_ready);\nendmodule\n"
    assert fc._might_have_channels(text)
    assert fc._might_have_channels(text.replace("o_valid", "o_vld"))


# the freeze-check tests' tracer, named the new way: its result goes out on
# o_valid with i_out_ready, and its items come in on i_valid with o_in_ready
NEW_NAMES = {"in_valid": "i_valid", "in_ready": "o_in_ready",
             "in_data": "i_data", "out_valid": "o_valid",
             "out_ready": "i_out_ready", "out_data": "o_data",
             "trace_valid": "o_trace_valid", "trace_ready": "i_trace_ready",
             "trace_words": "o_trace_words"}


@requires_iverilog
def test_a_design_named_the_new_way_is_checked(tmp_path):
    frozen = fc.check(_renamed(FROZEN, NEW_NAMES), "tracer", "clk",
                      work=tmp_path / "frozen")
    moving = fc.check(_renamed(MOVING, NEW_NAMES), "tracer", "clk",
                      work=tmp_path / "moving")
    assert (frozen["result"], moving["result"]) == ("frozen", "moves"), \
        (frozen, moving)


# --- the command: every design of a corpus --------------------------------

def _design(name, ports):
    body = ", ".join(f"{d} wire {p}" for p, d in ports)
    return f"module {name} (input wire clk, {body});\nendmodule\n"


ROWS = [
    {"id": "p1_034", "top_module": "a", "clock": "clk",
     "verilog": _design("a", [("output", "o_valid"), ("input", "i_out_ready")])},
    {"id": "p0_010", "top_module": "b", "clock": "clk",
     "verilog": _design("b", [("input", "in_valid"), ("output", "in_ready")])},
    {"id": "p0_011", "top_module": "c", "clock": "clk",
     "verilog": _design("c", [("output", "q")])},
]
CHANNELS = {
    "a": [{"name": "o", "valid": "o_valid", "ready": "i_out_ready",
           "side": "out"}],
    "b": [{"name": "in", "valid": "in_valid", "ready": "in_ready",
           "side": "in"}],
}
RESULTS = {"a": "frozen", "b": "waits_for_ready", "c": "not_checked"}


@pytest.fixture
def faked(monkeypatch, tmp_path):
    """A corpus of three designs and a check that answers at once."""
    seen = []

    def check(verilog, top, clock="clk", work=None, seeds=fc.SEEDS):
        seen.append(top)
        out = {"result": RESULTS[top]}
        if top in CHANNELS:
            out["channels"] = CHANNELS[top]
        return out
    monkeypatch.setattr(fc, "check", check)
    monkeypatch.setattr(fc, "tools_available", lambda: True)
    corpus = tmp_path / "corpus.jsonl"
    corpus.write_text("".join(json.dumps(r) + "\n" for r in ROWS))
    return corpus, seen


def _lines(path):
    return {r["id"]: r for r in map(json.loads,
                                    path.read_text().splitlines())}


def test_the_command_checks_every_design(faked, tmp_path, capsys):
    corpus, seen = faked
    out = tmp_path / "freeze.jsonl"
    assert fc.main(["--corpus", str(corpus), "--out", str(out),
                    "--workers", "2"]) == 0
    assert sorted(seen) == ["a", "b", "c"]
    lines = _lines(out)
    assert {i: (r["result"], r["turned_away"], r["new_pair"])
            for i, r in lines.items()} == {
        "p1_034": ("frozen", True, True),
        "p0_010": ("waits_for_ready", True, False),
        "p0_011": ("not_checked", False, False)}
    assert lines["p1_034"]["channels"] == CHANNELS["a"]
    assert len(lines["p1_034"]["key"]) == 12
    text = capsys.readouterr().out
    assert "turned away: 2 of 3" in text
    assert "turned away with a newly paired valid/ready: 1 (p1_034)" in text


def test_the_command_shows_the_labels_of_the_newly_turned_away(
        faked, tmp_path, capsys):
    corpus, _ = faked
    labels = tmp_path / "labels.jsonl"
    labels.write_text(json.dumps({"key": "p1_034", "label": "good"}) + "\n")
    out = tmp_path / "freeze.jsonl"
    assert fc.main(["--corpus", str(corpus), "--out", str(out),
                    "--labels", f"{labels}={corpus}"]) == 0
    text = capsys.readouterr().out
    assert "(p1_034 good)" in text
    assert ("good or weak among the turned away: 1 "
            "(1 with a new pair, 0 with none)") in text


def test_a_good_design_turned_away_with_no_new_pair_is_shown_and_counted(
        faked, tmp_path, capsys, monkeypatch):
    """The quiet-sender rule (16 Nov) is newer than the pilot's own check
    (15 Nov): a good design with an old-style pair can be turned away now
    too. Step 3b's pass mark ('none of the good or weak designs is newly
    turned away') needs every turned-away design's label, not only the
    ones turned away through a new pair."""
    corpus, _ = faked
    monkeypatch.setitem(RESULTS, "b", "stuck_when_quiet")
    labels = tmp_path / "labels.jsonl"
    labels.write_text(json.dumps({"key": "p0_010", "label": "good"}) + "\n")
    out = tmp_path / "freeze.jsonl"
    assert fc.main(["--corpus", str(corpus), "--out", str(out),
                    "--labels", f"{labels}={corpus}"]) == 0
    text = capsys.readouterr().out
    assert "turned away: 2 of 3" in text
    assert ("turned away with no newly paired valid/ready: 1 "
            "(p0_010 good: stuck_when_quiet)") in text
    assert ("good or weak among the turned away: 1 "
            "(0 with a new pair, 1 with none)") in text


def test_the_command_takes_an_ids_file(faked, tmp_path):
    corpus, seen = faked
    ids = tmp_path / "ids.txt"
    ids.write_text("# the two named in the plan\np1_034\n")
    out = tmp_path / "freeze.jsonl"
    assert fc.main(["--corpus", str(corpus), "--ids-file", str(ids),
                    "--out", str(out)]) == 0
    assert seen == ["a"] and list(_lines(out)) == ["p1_034"]


def test_an_id_the_corpus_lacks_stops_the_command(faked, tmp_path, capsys):
    corpus, seen = faked
    ids = tmp_path / "ids.txt"
    ids.write_text("p1_034\np9_999\n")
    out = tmp_path / "freeze.jsonl"
    assert fc.main(["--corpus", str(corpus), "--ids-file", str(ids),
                    "--out", str(out)]) == 2
    assert seen == [] and not out.exists()
    assert "p9_999" in capsys.readouterr().out


def test_the_command_never_writes_over_a_file(faked, tmp_path):
    corpus, seen = faked
    out = tmp_path / "freeze.jsonl"
    out.write_text("an earlier run\n")
    assert fc.main(["--corpus", str(corpus), "--out", str(out)]) == 2
    assert seen == [] and out.read_text() == "an earlier run\n"


def test_without_the_tools_nothing_is_run(faked, tmp_path, monkeypatch,
                                          capsys):
    corpus, seen = faked
    monkeypatch.setattr(fc, "tools_available", lambda: False)
    out = tmp_path / "freeze.jsonl"
    assert fc.main(["--corpus", str(corpus), "--out", str(out)]) == 2
    assert seen == [] and not out.exists()
    assert "hwtools" in capsys.readouterr().out
