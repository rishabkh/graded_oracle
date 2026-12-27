"""The strict test rule (step 1 of the AFRA lessons plan, 24 Dec 2026).

AFRA's rule: a test design shares no module with a training problem, and no
test file is 80% or more alike to a training file, counting runs of 5 words.
His decision 2 (24 Dec 2026): strict, except that the bus checkers (the
formal-only files next to a proof setup) count as part of the question;
callers pass only a setup's own files. Text only; no tools.
"""
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
for _p in (ROOT, ROOT / "initiator", ROOT / "training", ROOT / "real_blocks"):
    sys.path.insert(0, str(_p))

import kept_apart as ka                                          # noqa: E402
import stuck_proofs as sp                                        # noqa: E402

LICENSE = "// " + "This program is free software: you can redistribute it. " * 30 + "\n"


def body(n, name="w"):
    """A module body of n distinct lines."""
    return "".join(f"\tassign {name}{i} = r{i} + {i};\n" for i in range(n))


def test_modules_and_their_code_are_found_comments_dropped():
    files = {"a.v": "// note\nmodule a(input x);\n\t// why\n\twire y = x;\nendmodule\n"
                    "module b; endmodule\n"}
    assert ka.module_codes(files) == {
        "a": "module a(input x); wire y = x; endmodule", "b": "module b; endmodule"}


def test_a_module_in_both_is_shared_by_its_name():
    training = ka.index([("rd", {"rd.v": "module rd; endmodule",
                                 "skidbuffer.v": "module skidbuffer; endmodule"})])
    got = ka.apart({"top.v": "module top; endmodule",
                    "skidbuffer.v": "module skidbuffer(input a); endmodule"}, training)
    assert got["shared_modules"] == [{"module": "skidbuffer", "how": "name",
                                      "training": ["rd"]}]
    assert not got["apart"]


def test_a_module_in_both_is_shared_by_its_code_under_another_name():
    code = "module {}(input i_clk, output reg o_q);\n" + body(3) + "endmodule\n"
    training = ka.index([("rd", {"rd.v": code.format("rd")})])
    got = ka.apart({"copy.v": "// a copy\n" + code.format("rd_copy")}, training)
    assert got["shared_modules"] == [{"module": "rd_copy", "how": "code",
                                      "training": ["rd"]}]


def test_a_file_80_percent_alike_by_runs_of_5_words_is_flagged():
    training = ka.index([("t", {"t.v": "module t;\n" + body(60) + "endmodule\n"})])
    near = "module u;\n" + body(60) + "\tassign extra = 1;\nendmodule\n"
    got = ka.apart({"u.v": near}, training)
    assert [(a["file"], a["training"], a["training_file"]) for a in got["alike_files"]] == [
        ("u.v", "t", "t.v")]
    assert got["alike_files"][0]["likeness"] >= 0.8 and not got["apart"]
    far = "module u;\n" + body(60, name="other_") + "endmodule\n"
    far = far.replace("r", "q").replace("+", "^")
    assert ka.apart({"u.v": far}, training)["alike_files"] == []


def test_a_test_file_holding_a_whole_training_file_is_flagged():
    # alike either way: the smaller file's runs are counted
    small = "module t;\n" + body(40) + "endmodule\n"
    training = ka.index([("t", {"t.v": small})])
    big = small + "module more;\n" + body(200, name="m") + "endmodule\n"
    assert ka.apart({"big.v": big.replace("module t;", "module t2;")},
                    training)["alike_files"]


def test_a_shared_license_header_makes_no_two_files_alike():
    # each file's code is long enough to be measured; with the header
    # counted they would be 88% alike
    a = LICENSE + "module a;\n" + body(5) + "endmodule\n"
    b = LICENSE + "module b;\n" + body(5, name="x").replace(" r", " s").replace(
        "+", "-") + "endmodule\n"
    assert ka.apart({"a.v": a}, ka.index([("b", {"b.v": b})]))["alike_files"] == []


def test_a_tiny_file_is_judged_by_its_modules_alone():
    # too few runs of 5 words to measure likeness by chance-free counting
    training = ka.index([("t", {"t.v": "module t;\n" + body(60) + "endmodule\n"})])
    tiny = "module u;\n" + body(1) + "endmodule\n"
    got = ka.apart({"u.v": tiny}, training)
    assert got["alike_files"] == [] and got["apart"]


def test_a_problem_is_not_compared_with_itself():
    files = {"rd.v": "module rd; endmodule"}
    assert ka.apart(files, ka.index([("rd", files)]), skip="rd")["apart"]


def test_the_reasons_read_plainly():
    got = {"shared_modules": [{"module": "sfifo", "how": "name", "training": ["a", "b"]}],
           "alike_files": [{"file": "x.v", "training": "y", "training_file": "y.v",
                            "likeness": 0.912}]}
    assert ka.reasons(got) == ["module sfifo is also in a, b",
                               "x.v is 91% alike to y.v (y)"]


# ---- the wb2axip split under the strict rule

def test_a_held_out_block_sharing_a_part_with_training_moves_to_training():
    files = {"rd": {"rd.v": "module rd; endmodule",
                    "skidbuffer.v": "module skidbuffer; endmodule"},
             "single": {"single.v": "module single; endmodule",
                        "skidbuffer.v": "module skidbuffer; endmodule"},
             "outer": {"outer.v": "module outer; endmodule",
                       "single.v": "module single; endmodule"},
             "alone": {"alone.v": "module alone; endmodule"}}
    test = {"pool": "test", "keep": True, "test_version": {"keep": True}}
    rows = [{"block": "rd", "pool": "train", "keep": True},
            dict(test, block="single"), dict(test, block="outer"), dict(test, block="alone"),
            {"block": "dropped", "pool": "test", "keep": False}]
    sp.mark_shared(rows, lambda r: files[r["block"]])
    assert [sp.use_of(r) for r in rows] == ["train", "train", "train", "test", None]
    assert rows[1]["shares_with_training"] == ["module skidbuffer is also in rd"]
    assert rows[2]["shares_with_training"] == ["module single is also in single"]   # in turn
    assert rows[3]["shares_with_training"] == []
