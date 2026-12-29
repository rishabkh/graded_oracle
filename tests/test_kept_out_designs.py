"""Designs that may never be trained on again (training/kept_out_designs.jsonl,
28 Dec 2026) are left out by the trainer itself, whoever wrote the file."""
import json
import re
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
sys.path[:0] = [str(ROOT / "training"), str(ROOT / "extender"),
                str(ROOT / "initiator")]
import kept_out_designs as kept_out                               # noqa: E402
import pick_training_designs as picker                            # noqa: E402
import train_dpo                                                  # noqa: E402
from all_designs import key_of                                    # noqa: E402
from solver_baseline import SOLVER_PROMPT                         # noqa: E402

BAD = kept_out.designs()[0]
GOOD = "module fine (input wire clk);\n    reg a = 0;\nendmodule\n"


def pair(verilog, **more):
    return {"prompt": SOLVER_PROMPT.format(verilog=verilog),
            "completion": json.dumps({"invariants": ["a == 1"]}), **more}


def test_the_design_that_sets_done_twice_is_on_the_list():
    assert BAD["key"] == "f9964e31732c" == key_of(BAD["verilog"])
    assert "`done`" in BAD["why"]
    current = ("sft_train_good_weak_open_source_unlabeled_not_wrong_"
               "remaining_good_weak_2026-11-05.jsonl")
    assert current in BAD["already_in"]


def test_every_line_on_the_list_is_complete():
    for d in kept_out.designs():
        assert d["key"] == key_of(d["verilog"]) and d["why"] and d["since"]


@pytest.mark.parametrize("shown", [
    pair(BAD["verilog"]),
    pair(re.sub(r"[ \t]+", "  ", BAD["verilog"])),       # other spacing
    {"prompt": [{"role": "system", "content": "Grow this design."},
                {"role": "user", "content": BAD["verilog"]}],
     "completion": "{}"},                                # shown as a parent
    {"prompt": "Write a design.",
     "completion": json.dumps({"verilog": BAD["verilog"]})}])
def test_a_pair_that_shows_it_anywhere_is_left_out(shown, capsys):
    good = pair(GOOD)
    assert kept_out.leave_out([good, shown]) == [good]
    assert "f9964e31732c" in capsys.readouterr().out


def test_a_file_without_it_is_untouched_and_nothing_is_printed(capsys):
    pairs = [pair(GOOD), pair(GOOD.replace("fine", "other"))]
    assert kept_out.leave_out(pairs) == pairs
    assert capsys.readouterr().out == ""


def test_both_trainers_leave_it_out_after_the_held_back_choice():
    """After, so that leaving one pair out moves no other pair between the
    trained and the held-back side."""
    text = (ROOT / "training" / "train_lora.py").read_text()
    split, left = text.index("= split(pairs"), text.index("leave_out(train")
    assert split < left < text.index("build_rows(train_pairs")
    bad = dict(pair(BAD["verilog"]), chosen="x", rejected="y", holdout=False)
    good = dict(pair(GOOD), chosen="x", rejected="y", holdout=False)
    held = dict(good, holdout=True)
    assert train_dpo.split_pairs([bad, good, held]) == ([good], [held])


def test_it_is_never_picked_for_a_new_set(tmp_path, monkeypatch, capsys):
    rows = [{"key": key_of(v), "verilog": v, "top_module": "m",
             "invariants": ["a"], "sources": []}
            for v in (BAD["verilog"], GOOD)]
    designs, labels = tmp_path / "d.jsonl", tmp_path / "l.jsonl"
    designs.write_text("".join(json.dumps(r) + "\n" for r in rows))
    labels.write_text("".join(json.dumps({"key": r["key"], "label": "weak"})
                              + "\n" for r in rows))
    monkeypatch.setattr(picker, "DESIGNS", designs)
    monkeypatch.setattr(picker, "LABELS", labels)
    assert [r["verilog"] for r in picker.rows(("weak",))] == [GOOD]
    assert "f9964e31732c" in capsys.readouterr().out
