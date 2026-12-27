"""Stuck proofs from real blocks (20 Dec 2026, step 3 of the real-blocks plan).

A real block ships with its own proof: checks written into a FORMAL section.
Turning one check off at a time shows which checks the proof needs (the
helpers); turning every helper off gives the stuck proof our models must
close. Most tests use text only; the last ones need sby.
"""
import json
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))
sys.path.insert(0, str(ROOT / "initiator"))
sys.path.insert(0, str(ROOT / "training"))
sys.path.insert(0, str(ROOT / "real_blocks"))

import stuck_proofs as sp                                       # noqa: E402
from one_step import SAME_STEP                                  # noqa: E402
from oracle.sby import sby_available                            # noqa: E402

real_tools = pytest.mark.skipif(not sby_available(), reason="needs sby (hwtools)")

DESIGN = """\
module tiny(input wire i_clk, input wire i_reset, output reg [3:0] o_count);
\t// assert(this comment is not a check);
\tinitial o_count = 0;
\talways @(posedge i_clk)
\tif (i_reset || o_count == 4'd5)
\t\to_count <= 0;
\telse
\t\to_count <= o_count + 1;
`ifdef\tFORMAL
`ifdef\tTINY
`define\tASSUME\tassume
`else
`define\tASSUME\tassert
`endif
\t/* assert(nor is this one); */
\talways @(*)
\t\tassert(o_count != 4'd12);
\talways @(*)
\t\tassert(o_count <= 4'd5);
`endif
endmodule
"""


def texts(found):
    return [c.text for c in found]


def test_finds_the_checks_inside_the_formal_section():
    found = sp.find_checks(DESIGN)
    assert texts(found) == ["assert(o_count != 4'd12);", "assert(o_count <= 4'd5);"]
    assert [c.index for c in found] == [0, 1]
    assert [c.line for c in found] == [17, 19]


def test_a_check_outside_the_formal_section_or_in_its_else_branch_is_not_found():
    text = ("module m(input wire a);\n"
            "always @(*) assert(a);\n"
            "`ifdef FORMAL\n"
            "always @(*) assert(!a || a);\n"
            "`else\n"
            "always @(*) assert(a == 1);\n"
            "`endif\n"
            "endmodule\n")
    assert texts(sp.find_checks(text)) == ["assert(!a || a);"]


def test_a_nested_ifdef_inside_the_formal_section_still_counts():
    text = ("`ifdef FORMAL\n"
            "`ifdef F_PEEK\n"
            "always @(*) assert(x);\n"
            "`endif\n"
            "always @(*) assert(y);\n"
            "`endif\n")
    assert texts(sp.find_checks(text)) == ["assert(x);", "assert(y);"]


def test_a_check_over_several_lines_is_one_check():
    text = ("`ifdef FORMAL\n"
            "\tassert property (@(posedge i_clk)\n"
            "\t\t(a && (b || c))\n"
            "\t\t|=> d);\n"
            "\talways @(*) assert(e);\n"
            "`endif\n")
    found = sp.find_checks(text)
    assert texts(found) == ["assert property (@(posedge i_clk)\n\t\t(a && (b || c))\n\t\t|=> d);",
                            "assert(e);"]


def test_case_defaults_and_named_checks_are_found():
    text = ("`ifdef FORMAL\n"
            "always @(*) case(s)\n"
            "0: begin end\n"
            "default: assert(0);\n"
            "endcase\n"
            "always @(*) f_name: assert(q == $past(r));\n"
            "`endif\n")
    found = sp.find_checks(text)
    assert texts(found) == ["assert(0);", "assert(q == $past(r));"]
    assert found[1].uses_past is True
    assert found[0].uses_past is False


def test_a_shortcut_that_always_means_assert_is_a_check():
    # wbm2axilite writes its own checks as `ASSERT(...); `ASSUME is the
    # author's rule about the inputs (assume when the block is on top), so
    # a shortcut that is ever "assume" is never a check
    text = ("`ifdef FORMAL\n"
            "`define\tASSERT\tassert\n"
            "`ifdef TOP\n"
            "`define\tASSUME\tassume\n"
            "`else\n"
            "`define\tASSUME\tassert\n"
            "`endif\n"
            "always @(*) `ASSUME(i_a);\n"
            "always @(*) `ASSERT(o_b);\n"
            "always @(*) assert(o_c);\n"
            "`endif\n")
    found = sp.find_checks(text)
    assert texts(found) == ["`ASSERT(o_b);", "assert(o_c);"]
    off = sp.turn_off(text, [found[0]])
    assert "always @(*) cover(o_b);" in off
    assert "`define\tASSERT\tassert" in off
    assert "`ASSUME(i_a);" in off


def test_turning_a_check_off_makes_it_a_cover_and_changes_nothing_else():
    found = sp.find_checks(DESIGN)
    off = sp.turn_off(DESIGN, [found[1]])
    assert "cover(o_count <= 4'd5);" in off
    assert "assert(o_count != 4'd12);" in off
    assert off.replace("cover(o_count <= 4'd5)", "assert(o_count <= 4'd5)") == DESIGN
    # the shortcut line and the comments are never touched
    assert "`define\tASSUME\tassert" in off


CONFIG = """\
[options]
mode prove
depth 12
# cvr: mode cover

[engines]
smtbmc

[script]
read -formal tiny.v
read -formal faxil_slave.v
# --pycode-begin--
# output("hierarchy -top tiny")
# --pycode-end--
prep -top tiny

[files]
../../rtl/tiny.v
# ../../rtl/skidbuffer.v
faxil_slave.v
"""


def test_sections_leave_out_comment_lines():
    s = sp.sections(CONFIG)
    assert s["options"] == ["mode prove", "depth 12"]
    assert s["script"] == ["read -formal tiny.v", "read -formal faxil_slave.v",
                           "prep -top tiny"]


def test_the_variant_config_uses_absolute_files_and_swaps_the_design(tmp_path):
    sby_dir = tmp_path / "bench" / "formal"
    cfg = sp.variant_config(CONFIG, sby_dir, replace={"tiny.v": tmp_path / "v" / "tiny.v"})
    files = sp.sections(cfg)["files"]
    # the commented-out file stays out
    assert files == [f"tiny.v {tmp_path / 'v' / 'tiny.v'}",
                     f"faxil_slave.v {(sby_dir / 'faxil_slave.v').resolve()}"]
    assert sp.sections(cfg)["script"] == sp.sections(CONFIG)["script"]
    assert "depth 12" in sp.sections(cfg)["options"]


def test_a_file_swapped_in_by_a_short_path_is_listed_by_its_full_path(tmp_path, monkeypatch):
    # 24 Dec 2026: the ZipCPU pool was studied with --work given as a short
    # path, and every run with a file swapped in stopped at once ("No such
    # file or directory"): sby reads a short path from its own run folder
    monkeypatch.chdir(tmp_path)
    sby_dir = tmp_path / "bench" / "formal"
    cfg = sp.variant_config(CONFIG, sby_dir, replace={"tiny.v": Path("work") / "tiny.v"})
    assert sp.sections(cfg)["files"][0] == f"tiny.v {(tmp_path / 'work' / 'tiny.v').resolve()}"


def test_depth_and_engines_can_be_set():
    cfg = sp.variant_config(CONFIG, Path("/x"), depth=1, engines=["abc pdr"])
    assert sp.sections(cfg)["options"] == ["mode prove", "depth 1"]
    assert sp.sections(cfg)["engines"] == ["abc pdr"]


def test_sizes_set_on_the_hierarchy_line_get_their_own_command():
    # our yosys crashes ("modules_.count(module->name) == 0") on wbxbar's and
    # axilxbar's "hierarchy -top X -chparam ..."; "chparam -set" sets the
    # same sizes (checked 21 Dec on wbxbar 1x8: 1 manager port, 8 devices)
    cfg = ("[script]\nread -formal wbxbar.v\n"
           "hierarchy -top wbxbar -chparam  NM 1 -chparam NS 8 -chparam OPT_LOWPOWER  1\n"
           "proc -norom\nprep -top wbxbar\n")
    assert sp.sections(sp.variant_config(cfg, Path("/x")))["script"] == [
        "read -formal wbxbar.v",
        "chparam -set NM 1 -set NS 8 -set OPT_LOWPOWER 1 wbxbar",
        "hierarchy -top wbxbar", "proc -norom", "prep -top wbxbar"]
    # a hierarchy line without sizes stays as it is
    plain = "[script]\nhierarchy -top tiny -check\nprep -top tiny\n"
    assert sp.sections(sp.variant_config(plain, Path("/x")))["script"] == [
        "hierarchy -top tiny -check", "prep -top tiny"]


def test_a_two_column_files_line_keeps_its_name():
    cfg = "[files]\nsrc_name.v ../other/real.v\n"
    out = sp.variant_config(cfg, Path("/a/b"))
    assert sp.sections(out)["files"] == [f"src_name.v {Path('/a/other/real.v').resolve()}"]


def test_our_check_config_at_depth_one_is_our_scoring_check():
    # training/one_step.py: induction only, depth 1, yices, its time
    # limit, and the clock-edge fix right after prep
    cfg = sp.our_check_config(CONFIG, Path("/x"))
    s = sp.sections(cfg)
    assert s["options"] == ["mode prove", "depth 1", "timeout 120"]
    assert s["engines"] == ["smtbmc --induction yices"]
    assert s["script"] == ["read -formal tiny.v", "read -formal faxil_slave.v",
                           "prep -top tiny", *SAME_STEP.strip().splitlines()]


def test_our_check_config_can_look_deeper():
    s = sp.sections(sp.our_check_config(CONFIG, Path("/x"), depth=4))
    assert s["options"] == ["mode prove", "depth 4"]
    assert s["engines"] == ["smtbmc --induction yices"]


def test_the_closing_depth_is_the_first_depth_our_check_passes():
    asked = []

    def judge(d):
        asked.append(d)
        return "PASS" if d >= 3 else "FAIL"
    assert sp.closing_depth(judge) == 3
    assert asked == [1, 2, 3]
    assert sp.closing_depth(lambda d: "FAIL") is None
    # a run that neither passes nor fails stops the search
    asked.clear()
    assert sp.closing_depth(lambda d: asked.append(d) or "ERROR") is None
    assert asked == [1]


PASSED = {"verdict": "PASS"}


@pytest.mark.parametrize("base, stuck, pdr, keep, reasons", [
    (PASSED, {"verdict": "UNKNOWN", "induction": "FAIL"},
     {"verdict": "OUR_TIME_LIMIT"}, True, []),
    ({"verdict": "FAIL"}, {"verdict": "UNKNOWN", "induction": "FAIL"},
     {"verdict": "OUR_TIME_LIMIT"}, False,
     ["the author's proof does not pass as shipped"]),
    (PASSED, {"verdict": "UNKNOWN", "induction": "PASS"},
     {"verdict": "OUR_TIME_LIMIT"}, False,
     ["our 1-step check passes it without the helpers"]),
    (PASSED, {"verdict": "ERROR", "induction": None},
     {"verdict": "OUR_TIME_LIMIT"}, False, ["our 1-step check gave ERROR on it"]),
    (PASSED, {"verdict": "UNKNOWN", "induction": "FAIL"},
     {"verdict": "PASS"}, False, ["pdr proves it alone"]),
])
def test_a_stuck_proof_is_kept_when_our_check_fails_and_pdr_cannot_do_it(
        base, stuck, pdr, keep, reasons):
    assert sp.decide(base, stuck, pdr) == (keep, reasons)


LOG = """\
SBY 23:19:47 [run] summary: engine_0 (smtbmc) returned pass for basecase
SBY 23:19:47 [run] summary: engine_0 (smtbmc) returned FAIL for induction
SBY 23:19:47 [run] summary:   failed assertion tiny._witness_.check_assert_tiny_v_10_6 at tiny.v:10.3-10.27
SBY 23:19:47 [run] DONE (UNKNOWN, rc=4)
"""


def test_the_log_says_which_half_of_the_proof_failed():
    assert sp.parse_log(LOG) == {"basecase": "PASS", "induction": "FAIL",
                                 "failed_at": ["tiny.v:10.3-10.27"]}
    assert sp.parse_log("SBY ... DONE (ERROR, rc=16)\n") == {
        "basecase": None, "induction": None, "failed_at": []}


def test_the_place_is_read_when_the_check_is_inside_a_named_part():
    # 21 Dec 2026, axilupsz: a check inside a generate block is named
    # "top.\GEN.chk ._witness_..." with a space after the escaped name
    log = LOG.replace("tiny._witness_.check_assert_tiny_v_10_6",
                      "tiny.\\UPSIZE.chk ._witness_.check_assert_tiny_v_10_6")
    assert sp.parse_log(log)["failed_at"] == ["tiny.v:10.3-10.27"]


def test_the_place_is_read_when_the_line_ends_with_the_step():
    # a failure in a run from reset ends "... at tiny.v:10.3-10.27 step 3"
    log = LOG.replace("tiny.v:10.3-10.27", "tiny.v:10.3-10.27 step 3")
    assert sp.parse_log(log)["failed_at"] == ["tiny.v:10.3-10.27"]


@pytest.mark.parametrize("base, variant, role", [
    # sby says UNKNOWN when the first half passes and induction fails
    ("PASS", "UNKNOWN", "helper"),
    ("PASS", "OUR_TIME_LIMIT", "helper"),
    ("PASS", "TIMEOUT", "helper"),
    ("PASS", "PASS", "not_needed"),
    ("PASS", "ERROR", "unclear"),
    # a real counterexample cannot come from removing a proven check
    ("PASS", "FAIL", "unclear"),
    ("UNKNOWN", "UNKNOWN", "unclear"),
])
def test_a_helper_is_a_check_whose_removal_breaks_a_passing_proof(base, variant, role):
    assert sp.role(base, variant) == role


SBY = """\
[tasks]
prf
cvr

[options]
prf: mode prove
prf: depth 1
cvr: mode cover

[engines]
smtbmc

[script]
read -formal tiny.v
prep -top tiny

[files]
../../rtl/tiny.v
"""


def setup_block(tmp_path):
    (tmp_path / "rtl").mkdir()
    (tmp_path / "bench" / "formal").mkdir(parents=True)
    (tmp_path / "rtl" / "tiny.v").write_text(DESIGN)
    sby = tmp_path / "bench" / "formal" / "tiny.sby"
    sby.write_text(SBY)
    return sby


@real_tools
def test_real_tool_the_task_config_is_resolved(tmp_path):
    cfg = sp.resolve(setup_block(tmp_path), "prf")
    assert sp.sections(cfg)["options"] == ["mode prove", "depth 1"]


@real_tools
def test_real_tool_the_study_finds_the_one_helper(tmp_path):
    sby = setup_block(tmp_path)
    row = sp.study_block("tiny", sby, "prf", tmp_path / "work", timeout=120,
                         pdr_timeout=60)
    assert row["base"]["verdict"] == "PASS"
    # our check closes the author's own proof at depth 1
    assert row["closing_depth"] == 1
    assert [c["role_author"] for c in row["checks"]] == ["not_needed", "helper"]
    assert [c["role_ours"] for c in row["checks"]] == ["not_needed", "helper"]
    assert [c["role"] for c in row["checks"]] == ["not_needed", "helper"]
    assert row["helpers"] == [1]
    # every helper off: the first half still passes, induction fails
    assert row["all_helpers_off"]["verdict"] == "UNKNOWN"
    assert row["all_helpers_off"]["failed_half"] == "induction"
    # our 1-step check: the stuck version fails, the author's answer passes
    assert row["stuck_one_step"]["induction"] == "FAIL"
    assert row["author_answer_one_step"]["induction"] == "PASS"
    # pdr proves this toy alone (o_count stays at most 5), so it is dropped
    assert row["prover_alone"]["verdict"] == "PASS"
    assert (row["keep"], row["reasons"]) == (False, ["pdr proves it alone"])
    # the stuck version keeps no trace of the helper: not as a cover, not
    # in a comment of the proof part (the design's own comment stays), and
    # the last runs were made on exactly the file that is kept
    stuck = row["stuck_files"]["tiny.v"]
    assert "o_count <= 4'd5" not in stuck and "cover" not in stuck
    assert "nor is this one" not in stuck
    assert "this comment is not a check" in stuck
    assert [c.text for c in sp.find_checks(stuck)] == ["assert(o_count != 4'd12);"]
    assert row["empty_statements_left"] == 0
    for run in ("stuck_one_step", "prover_alone_pdr", "all_helpers_off"):
        assert (tmp_path / "work" / "tiny__prf" / run / "tiny.v").read_text() == stuck
    # the author's helpers are kept apart, for the side test only
    assert [h["text"] for h in row["author_helpers_side_test_only"]] == [
        "assert(o_count <= 4'd5);"]


# axilgpio's own check reads one output bit at a free index the author keeps
# in range with an assumption; abc refuses the out-of-range read's undefined
# bits, which only appear once sby lowers the design (20 Dec 2026)
PICK = """\
module pick(input wire i_clk, input wire [5:0] i_data, output reg [5:0] o_data);
\tinitial o_data = 0;
\talways @(posedge i_clk)
\t\to_data <= i_data;
`ifdef\tFORMAL
\t(* anyconst *) reg [2:0] f_bit;
\talways @(*)
\t\tassume(f_bit < 6);
\treg\tf_past_valid;
\tinitial f_past_valid = 0;
\talways @(posedge i_clk)
\t\tf_past_valid <= 1;
\talways @(posedge i_clk)
\tif (f_past_valid)
\t\tassert(o_data[f_bit] == $past(i_data[f_bit]));
`endif
endmodule
"""


@real_tools
def test_real_tool_pdr_gets_past_undefined_bits_from_an_out_of_range_read(
        tmp_path):
    (tmp_path / "rtl").mkdir()
    (tmp_path / "bench" / "formal").mkdir(parents=True)
    (tmp_path / "rtl" / "pick.v").write_text(PICK)
    sby = tmp_path / "bench" / "formal" / "pick.sby"
    sby.write_text(SBY.replace("tiny", "pick").replace("depth 1", "depth 2"))
    row = sp.study_block("pick", sby, "prf", tmp_path / "work", timeout=120,
                         pdr_timeout=60)
    assert row["base"]["verdict"] == "PASS"
    pdr = row["prover_alone"]
    assert pdr["first_try"]["verdict"] == "ERROR"
    assert pdr["setundef_anyseq"] is True
    assert pdr["verdict"] == "PASS"


# ---- taking helpers out for good (21 Dec 2026)
# A cover keeps the helper's words in the file, so a model reading the stuck
# version could copy them back; his rule is every helper taken out. Taking
# one out must leave no trace: no empty condition, no empty block, no
# comment about it.

def wrap(body):
    return "module m(input wire clk);\n`ifdef\tFORMAL\n" + body + "`endif\nendmodule\n"


def take(body, *helper_texts):
    text = wrap(body)
    helpers = [c for c in sp.find_checks(text) if c.text in helper_texts]
    assert len(helpers) == len(helper_texts)
    out, left = sp.take_out(text, helpers)
    kept = [c.text for c in sp.find_checks(text) if c.text not in helper_texts]
    assert [c.text for c in sp.find_checks(out)] == kept
    return out, left


def test_taking_out_a_lone_check_removes_its_always_and_its_comment():
    out, left = take(
        "\talways @(*)\n\t\tassert(a == b);\n\n"
        "\t// the fill matches the count\n"
        "\talways @(*)\n\tif (rst_n)\n\t\tassert(fill == count);\n",
        "assert(fill == count);")
    assert out == wrap("\talways @(*)\n\t\tassert(a == b);\n\n")
    assert left == 0


def test_taking_out_one_check_of_several_keeps_the_others():
    out, left = take(
        "\talways @(*)\n\tbegin\n\t\tassert(a == b);\n"
        "\t\tassert(fill == count);\t// says the answer\n"
        "\t\tassert(c);\n\tend\n",
        "assert(fill == count);")
    assert out == wrap("\talways @(*)\n\tbegin\n\t\tassert(a == b);\n"
                       "\t\tassert(c);\n\tend\n")
    assert left == 0


def test_a_block_left_empty_goes_with_its_condition_and_always():
    out, left = take(
        "\talways @(posedge clk)\n\tif (f_past_valid)\n\tbegin\n"
        "\t\tif (x)\n\t\tbegin\n\t\t\tassert(fill == count);\n\t\tend\n\tend\n"
        "\n\talways @(*)\n\t\tassert(c);\n",
        "assert(fill == count);")
    assert out == wrap("\n\talways @(*)\n\t\tassert(c);\n")
    assert left == 0


def test_taking_out_the_then_side_keeps_the_else_side_under_the_opposite_test():
    out, _ = take(
        "\talways @(*)\n\tif (a)\n\t\tassert(fill == count);\n"
        "\telse\n\t\tassert(c);\n",
        "assert(fill == count);")
    assert out == wrap("\talways @(*)\n\tif (!(a))\n\t\tassert(c);\n")


def test_taking_out_the_else_side_keeps_the_then_side():
    out, _ = take(
        "\talways @(*)\n\tif (a)\n\t\tassert(c);\n"
        "\telse if (b)\n\t\tassert(fill == count);\n",
        "assert(fill == count);")
    assert out == wrap("\talways @(*)\n\tif (a)\n\t\tassert(c);\n")


def test_a_loop_left_empty_goes_too():
    out, _ = take(
        "\tinteger k;\n\talways @(*)\n\tfor (k = 0; k < 4; k = k + 1)\n"
        "\t\tassert(fill[k] == count[k]);\n",
        "assert(fill[k] == count[k]);")
    assert out == wrap("\tinteger k;\n")


def test_a_case_item_left_empty_becomes_an_empty_statement():
    out, left = take(
        "\talways @(*)\n\tcase (s)\n\t2'b00: assert(fill == count);\n"
        "\t2'b01: assert(c);\n\tdefault: assert(d);\n\tendcase\n",
        "assert(fill == count);")
    # a default item would catch 2'b00 if the item went, so it stays empty
    assert out == wrap("\talways @(*)\n\tcase (s)\n\t2'b00: ;\n"
                       "\t2'b01: assert(c);\n\tdefault: assert(d);\n\tendcase\n")
    assert left == 1


def test_a_case_left_with_only_empty_items_goes():
    out, left = take(
        "\talways @(*)\n\tcase (s)\n\t2'b00: begin\n\t\tassert(fill == count);\n"
        "\t\tend\n\t2'b01: assert(c == d);\n\tendcase\n\n\talways @(*)\n\t\tassert(c);\n",
        "assert(fill == count);", "assert(c == d);")
    assert out == wrap("\n\talways @(*)\n\t\tassert(c);\n")
    assert left == 0


def test_a_shortcut_check_is_taken_out_the_same_way():
    out, _ = take(
        "`define\tASSERT\tassert\n\talways @(*)\n\tbegin\n"
        "\t\t`ASSERT(fill == count);\n\t\t`ASSERT(c);\n\tend\n",
        "`ASSERT(fill == count);")
    assert out == wrap("`define\tASSERT\tassert\n\talways @(*)\n\tbegin\n"
                       "\t\t`ASSERT(c);\n\tend\n")


def test_taking_out_checks_in_the_same_block_one_after_another():
    out, _ = take(
        "\talways @(*)\n\tbegin\n\t\tassert(fill == count);\n"
        "\t\tassert(c == d);\n\tend\n\talways @(*)\n\t\tassert(c);\n",
        "assert(fill == count);", "assert(c == d);")
    assert out == wrap("\talways @(*)\n\t\tassert(c);\n")


def test_the_blank_lines_between_taken_out_checks_go_too():
    out, _ = take(
        "\talways @(*)\n\tbegin\n\t\tassert(fill == count);\n\n"
        "\t\tassert(x == y);\n\n\t\tif (a)\n\t\t\tassert(c);\n\tend\n",
        "assert(fill == count);", "assert(x == y);")
    assert out == wrap("\talways @(*)\n\tbegin\n\t\tif (a)\n\t\t\tassert(c);\n\tend\n")
    out, _ = take(
        "\talways @(*)\n\tbegin\n\t\tassert(k);\n\n\t\tassert(fill == count);\n\n"
        "\t\tassert(k2);\n\n\t\tassert(x == y);\n\tend\n",
        "assert(fill == count);", "assert(x == y);")
    assert out == wrap("\talways @(*)\n\tbegin\n\t\tassert(k);\n\n"
                       "\t\tassert(k2);\n\tend\n")


# The author's comments in the proof part can say what a taken-out helper
# said ("Correlate outstanding counters against our state", axil2apb), so a
# stuck version keeps none of them; the design's own comments stay.

def test_comments_in_the_formal_section_go_and_the_design_comments_stay():
    text = ("module m(input wire clk);\n\t// design comment\n\treg a; // why a\n"
            "`ifdef\tFORMAL\n\t// Correlate the counters\n\t// {{{\n"
            "\talways @(*)\n\t\tassert(a); // trailing\n\n\n"
            "\t/* block\n\t   comment */\n\talways @(*)\n\t\tassert(!a);\n"
            "\t// }}}\n`endif\nendmodule\n")
    assert sp.strip_formal_comments(text) == (
        "module m(input wire clk);\n\t// design comment\n\treg a; // why a\n"
        "`ifdef\tFORMAL\n\talways @(*)\n\t\tassert(a);\n\n"
        "\talways @(*)\n\t\tassert(!a);\n`endif\nendmodule\n")


# ---- the held-out test asks only for new facts (21 Dec 2026)
# Real blocks reuse parts: wb2axip's axlite2wbsp holds axilrd2wbsp and
# axilwr2wbsp (training blocks), three test blocks hold sfifo (a 28 Oct
# seed). In a test block, helpers inside such reused code stay in, given;
# only the helpers in code never used before are taken out.

SUB = """\
module sub(input wire i_clk, output reg [3:0] o_count);
\tinitial o_count = 0;
\talways @(posedge i_clk)
\tif (o_count == 4'd5)
\t\to_count <= 0;
\telse
\t\to_count <= o_count + 1;
`ifdef\tFORMAL
\talways @(*)
\t\tassert(o_count <= 4'd5);
`endif
endmodule
"""

TOP = """\
module top(input wire i_clk, output wire [3:0] o_a, output reg [3:0] o_b);
\tsub u(.i_clk(i_clk), .o_count(o_a));
\tinitial o_b = 0;
\talways @(posedge i_clk)
\tif (o_b == 4'd5)
\t\to_b <= 0;
\telse
\t\to_b <= o_b + 1;
`ifdef\tFORMAL
\talways @(*)
\t\tassert(o_b <= 4'd5);
\talways @(*)
\t\tassert(o_a + o_b <= 4'd10);
`endif
endmodule
"""


@real_tools
def test_real_tool_a_test_version_takes_out_only_the_helpers_in_new_code(tmp_path):
    (tmp_path / "rtl").mkdir()
    (tmp_path / "bench" / "formal").mkdir(parents=True)
    (tmp_path / "rtl" / "top.v").write_text(TOP)
    (tmp_path / "rtl" / "sub.v").write_text(SUB)
    sby = tmp_path / "bench" / "formal" / "top.sby"
    sby.write_text(SBY.replace("read -formal tiny.v", "read -formal sub.v\nread -formal top.v")
                   .replace("prep -top tiny", "prep -top top")
                   .replace("../../rtl/tiny.v", "../../rtl/top.v\n../../rtl/sub.v"))
    row = sp.study_block("top", sby, "prf", tmp_path / "work", timeout=120, pdr_timeout=60)
    assert row["helpers"] == [0, 2]         # top's o_b <= 5 and sub's o_count <= 5
    tv = sp.test_version(row, {"sub.v"}, tmp_path / "work", pdr_timeout=60)
    assert (tv["helpers_taken_out"], tv["helpers_given"]) == ([0], [2])
    assert "o_b <= 4'd5" not in tv["stuck_files"]["top.v"]
    assert "assert(o_count <= 4'd5);" in tv["stuck_files"]["sub.v"]
    assert tv["stuck_one_step"]["induction"] == "FAIL"
    assert (tv["keep"], tv["reasons"]) == (False, ["pdr proves it alone"])
    assert [h["text"] for h in tv["author_helpers_side_test_only"]] == [
        "assert(o_b <= 4'd5);"]
    # every helper in new code already: the test version is the stuck version
    assert sp.test_version(row, set(), tmp_path / "work", 60) == {
        "helpers_taken_out": [0, 2], "helpers_given": [], "same_as_stuck": True,
        "keep": row["keep"], "reasons": row["reasons"]}


@pytest.mark.parametrize("row, use", [
    ({"pool": "train", "keep": True}, "train"),
    ({"pool": "train", "keep": False}, None),
    ({"pool": "test", "keep": False}, None),
    ({"pool": "test", "keep": True, "test_version": {"keep": True}}, "test"),
    # not a fair test once the reused code's helpers are given: training
    ({"pool": "test", "keep": True, "test_version": {"keep": False}}, "train"),
    # 23 Dec 2026: no test block may hold a training block or a copy of one
    ({"pool": "test", "keep": True, "test_version": {"keep": True},
      "holds_training_blocks": ["axilrd2wbsp"]}, "train"),
    ({"pool": "test", "keep": True, "test_version": {"keep": True},
      "holds_training_blocks": []}, "test"),
])
def test_what_each_block_is_used_for(row, use):
    assert sp.use_of(row) == use


def test_a_training_block_is_held_by_its_file_or_a_copy_of_its_code():
    training = {"rd": sp._code("module rd(input a); // reads\nendmodule\n")}
    assert sp.held_blocks({"top.v": "module top; endmodule",
                           "rd.v": "module rd(input a); endmodule"},
                          "top", training) == ["rd"]
    # the same code under another name: comments and spaces do not matter
    assert sp.held_blocks({"copy.v": "module   rd(input a);\n/* x */ endmodule"},
                          "top", training) == ["rd"]
    # a shared part that is no training block itself (skidbuffer, sfifo)
    assert sp.held_blocks({"skidbuffer.v": "module skidbuffer; endmodule"},
                          "top", training) == []
    # a block does not hold itself
    assert sp.held_blocks({"rd.v": "module rd(input a); endmodule"},
                          "rd", training) == []


def test_blocks_holding_a_training_block_move_until_nothing_changes():
    files = {"rd": {"rd.v": "module rd; endmodule"},
             "both": {"both.v": "module both; endmodule",
                      "rd.v": "module rd; endmodule"},
             "outer": {"outer.v": "module outer; endmodule",
                       "both.v": "module both; endmodule"},
             "alone": {"alone.v": "module alone; endmodule",
                       "skidbuffer.v": "module skidbuffer; endmodule"}}
    test = {"pool": "test", "keep": True, "test_version": {"keep": True}}
    rows = [{"block": "rd", "pool": "train", "keep": True},
            dict(test, block="both"), dict(test, block="outer"),
            dict(test, block="alone"),
            {"block": "dropped", "pool": "test", "keep": False}]
    sp.mark_held(rows, lambda r: files[r["block"]])
    assert [sp.use_of(r) for r in rows] == ["train", "train", "train", "test", None]
    assert rows[1]["holds_training_blocks"] == ["rd"]
    assert rows[2]["holds_training_blocks"] == ["both"]     # moved in turn
    assert rows[3]["holds_training_blocks"] == []


def test_a_comment_between_two_words_leaves_a_space():
    text = "module m;\n`ifdef\tFORMAL\n\treg/* why */f_x;\n`endif\nendmodule\n"
    assert sp.strip_formal_comments(text) == (
        "module m;\n`ifdef\tFORMAL\n\treg f_x;\n`endif\nendmodule\n")


def test_the_files_used_before_come_from_the_training_designs_and_training_blocks(
        tmp_path):
    corpus = tmp_path / "corpus.jsonl"
    corpus.write_text(
        '{"open_source": {"repo": "wb2axip", "files": ["rtl/a.v", "rtl/sfifo.v"]}}\n'
        '{"open_source": {"repo": "verilog-axi", "files": ["rtl/x.v"]}}\n'
        '{"id": "ours_without_a_source"}\n')
    rows = [{"pool": "train", "own_files": ["b.v", "skidbuffer.v"]},
            {"pool": "test", "own_files": ["c.v", "sfifo.v"]}]
    assert sp.used_files(rows, corpus) == {"a.v", "sfifo.v", "b.v", "skidbuffer.v"}


@real_tools
def test_real_tool_a_row_made_with_covers_is_finished_again_on_clean_files(tmp_path):
    sby = setup_block(tmp_path)
    row = sp.study_block("tiny", sby, "prf", tmp_path / "work", timeout=120,
                         pdr_timeout=60)
    clean = dict(row["stuck_files"])
    old = dict(row, stuck_files={"tiny.v": "cover(o_count <= 4'd5);"})
    del old["empty_statements_left"]
    again = sp.finish_again(old, tmp_path / "work2", pdr_timeout=60)
    assert again["stuck_files"] == clean and again["empty_statements_left"] == 0
    assert again["stuck_one_step"]["induction"] == "FAIL"
    assert (again["keep"], again["reasons"]) == (row["keep"], row["reasons"])
    assert (tmp_path / "work2" / "tiny__prf" / "stuck_one_step" / "tiny.v").read_text() == clean["tiny.v"]


@real_tools
def test_real_tool_finish_and_split_updates_the_log_in_place(tmp_path):
    sby = setup_block(tmp_path)
    row = sp.study_block("tiny", sby, "prf", tmp_path / "work", timeout=120,
                         pdr_timeout=60)
    clean = row["stuck_files"]
    old = dict(row, pool="test", stuck_files={"tiny.v": "cover(o_count <= 4'd5);"})
    del old["empty_statements_left"]
    log = tmp_path / "log.jsonl"
    log.write_text(json.dumps(old) + "\n")
    corpus = tmp_path / "corpus.jsonl"
    corpus.write_text("")
    sp.finish_and_split(log, tmp_path / "work", 60, corpus, say=lambda *a: None)
    rows = [json.loads(ln) for ln in log.read_text().splitlines()]
    assert len(rows) == 1
    assert rows[0]["stuck_files"] == clean and rows[0]["empty_statements_left"] == 0
    # pdr proves the toy alone: not kept, so no test version and no use
    assert "test_version" not in rows[0] and rows[0]["use"] is None


# ---- every passing proof setup, not only a block's first (21 Dec 2026)

@real_tools
def test_real_tool_every_passing_setup_of_a_block_can_be_studied(tmp_path):
    (tmp_path / "rtl").mkdir()
    (tmp_path / "bench" / "formal").mkdir(parents=True)
    (tmp_path / "rtl" / "tiny.v").write_text(DESIGN)
    sby = tmp_path / "bench" / "formal" / "tiny.sby"
    sby.write_text(SBY.replace("prf\ncvr\n", "prf\nprf2\ncvr\n")
                   .replace("prf: depth 1\n", "prf: depth 1\nprf2: mode prove\nprf2: depth 2\n"))
    proofs = tmp_path / "proofs.jsonl"
    proofs.write_text("".join(
        json.dumps({"block": "tiny", "task": t, "verdict": "PASS", "pool": "train"}) + "\n"
        for t in ("prf2", "prf")))
    assert sp._setups(proofs, tmp_path, set()) == [("tiny", "prf", "train", sby)]
    assert sp._setups(proofs, tmp_path, set(), all_tasks=True) == [
        ("tiny", "prf", "train", sby), ("tiny", "prf2", "train", sby)]


def test_a_setup_already_studied_is_skipped_by_block_and_task():
    setups = [("a", "prf", "train", "a.sby"), ("a", "prf2", "train", "a.sby"),
              ("b", "prf", "test", "b.sby")]
    rows = [{"block": "a", "task": "prf"}]
    assert sp._todo(setups, rows) == setups[1:]
