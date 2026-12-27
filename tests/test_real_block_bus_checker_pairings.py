"""Bus checker pairings (24 Dec 2026, step 4a of the AFRA lessons plan).

A real bus block that ships with no proof of its own (verilog-axi,
verilog-i2c, ultraembedded) gets ZipCPU's AXI-lite bus checkers on its
ports, in a formal-only section: the bus rules become the checks to prove.
A pairing that breaks no rule in 20 steps from reset, that our 1-step check
cannot prove and that pdr cannot prove alone, is a new stuck proof for
training. Most tests use text only; the last ones need sby and ZipCPU's
checker files.
"""
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))
sys.path.insert(0, str(ROOT / "initiator"))
sys.path.insert(0, str(ROOT / "training"))
sys.path.insert(0, str(ROOT / "real_blocks"))

import bus_checker_pairings as bp                               # noqa: E402
import solving_rounds as sr                                     # noqa: E402
from oracle.sby import sby_available                            # noqa: E402

real_tools = pytest.mark.skipif(
    not sby_available() or not (bp.CHECKERS / "faxil_slave.v").exists(),
    reason="needs sby (hwtools) and ZipCPU's checker files (wb2axip)")

# the bus signals a slave port takes in, and those it drives
SLAVE_IN = ["awvalid", "awaddr", "awprot", "wvalid", "wdata", "wstrb", "bready",
            "arvalid", "araddr", "arprot", "rready"]
SLAVE_OUT = ["awready", "wready", "bvalid", "bresp", "arready", "rvalid", "rdata", "rresp"]


def slave_ports(name="s_axil_{sig}", skip=()):
    return {**{name.format(sig=s, io="i"): "input" for s in SLAVE_IN if s not in skip},
            **{name.format(sig=s, io="o"): "output" for s in SLAVE_OUT if s not in skip}}


def master_ports(name="m_axil_{sig}"):
    return {**{name.format(sig=s): "output" for s in SLAVE_IN},
            **{name.format(sig=s): "input" for s in SLAVE_OUT}}


SLAVE = {"checker": "faxil_slave", "names": "s_axil_{sig}", "data": "DATA_WIDTH",
         "addr": "ADDR_WIDTH"}

# a small correct AXI-lite slave, written for these tests only: it answers
# every write and read one clock later, with zeros
TINY_SLAVE = """\
`default_nettype none
module tiny_slave #(parameter ADDR_WIDTH = 4, parameter DATA_WIDTH = 32) (
    input  wire clk, input wire rst,
    input  wire s_axil_awvalid, output wire s_axil_awready,
    input  wire [ADDR_WIDTH-1:0] s_axil_awaddr, input wire [2:0] s_axil_awprot,
    input  wire s_axil_wvalid, output wire s_axil_wready,
    input  wire [DATA_WIDTH-1:0] s_axil_wdata, input wire [DATA_WIDTH/8-1:0] s_axil_wstrb,
    output wire s_axil_bvalid, input wire s_axil_bready, output wire [1:0] s_axil_bresp,
    input  wire s_axil_arvalid, output wire s_axil_arready,
    input  wire [ADDR_WIDTH-1:0] s_axil_araddr, input wire [2:0] s_axil_arprot,
    output wire s_axil_rvalid, input wire s_axil_rready,
    output wire [DATA_WIDTH-1:0] s_axil_rdata, output wire [1:0] s_axil_rresp);
    reg bvalid = 1'b0, rvalid = 1'b0;
    assign s_axil_awready = s_axil_awvalid && s_axil_wvalid && (!bvalid || s_axil_bready);
    assign s_axil_wready = s_axil_awready;
    always @(posedge clk)
        if (rst) bvalid <= 1'b0;
        else if (s_axil_awready) bvalid <= 1'b1;
        else if (s_axil_bready) bvalid <= 1'b0;
    assign s_axil_bvalid = bvalid;
    assign s_axil_bresp = 2'b00;
    assign s_axil_arready = !rvalid || s_axil_rready;
    always @(posedge clk)
        if (rst) rvalid <= 1'b0;
        else if (s_axil_arvalid && s_axil_arready) rvalid <= 1'b1;
        else if (s_axil_rready) rvalid <= 1'b0;
    assign s_axil_rvalid = rvalid;
    assign s_axil_rdata = {DATA_WIDTH{1'b0}};
    assign s_axil_rresp = 2'b00;
endmodule
"""

TINY = {"name": "tiny_slave_small", "repo": "repo", "folder": "repo", "top": "tiny_slave",
        "clock": "clk", "reset_n": "!rst", "params": {"ADDR_WIDTH": 8},
        "ports": [SLAVE], "note": "a block written for the tests"}


# ---------------------------------------------------------------- files

def test_a_block_needs_its_own_file_those_of_the_modules_it_places_and_its_includes(tmp_path):
    (tmp_path / "top.v").write_text(
        '`include "defs.v"\n'
        "module top(input wire clk);\n"
        "    // in_a_comment #(.W(1)) u0 (.clk(clk));\n"
        "    sub #(.W(2)) u1 (.clk(clk));\n"
        "    plain u2 (.clk(clk));\n"
        "    not_in_the_folder u3 (.clk(clk));\n"
        "endmodule\n")
    (tmp_path / "sub.v").write_text(
        "module sub #(parameter W = 1) (input wire clk);\n    plain u (.clk(clk));\nendmodule\n")
    (tmp_path / "plain.v").write_text("module plain(input wire clk);\nendmodule\n")
    (tmp_path / "in_a_comment.v").write_text("module in_a_comment(input wire clk);\nendmodule\n")
    (tmp_path / "defs.v").write_text("`define X 1\n")
    (tmp_path / "unused.v").write_text("module unused;\nendmodule\n")
    assert bp.needed_files("top", tmp_path) == (["plain.v", "sub.v", "top.v"], ["defs.v"])


def test_a_blocks_ports_are_read_in_both_header_styles():
    one_per_line = ("module blk #(parameter ADDR_WIDTH = 8) (\n"
                    "    input  wire                   clk,\n"
                    "    input  wire [ADDR_WIDTH-1:0]  s_axil_awaddr,\n"
                    "    output wire                   s_axil_awready,\n"
                    "    output reg  [1:0]             s_axil_bresp\n"
                    ");\nendmodule\n")
    commas_first = ("module other(input wire x);\nendmodule\n"
                    "module blk\n(\n    // Inputs\n     input          clk_i\n"
                    "    ,input  [31:0]  cfg_awaddr_i\n    // Outputs\n"
                    "    ,output         cfg_awready_o\n);\nendmodule\n")
    assert bp.ports_of(one_per_line, "blk") == {
        "clk": "input", "s_axil_awaddr": "input", "s_axil_awready": "output",
        "s_axil_bresp": "output"}
    assert bp.ports_of(commas_first, "blk") == {
        "clk_i": "input", "cfg_awaddr_i": "input", "cfg_awready_o": "output"}


# ---------------------------------------------------------------- wiring

def test_a_slave_port_is_wired_to_the_checker_signal_by_signal_in_the_checkers_order():
    wiring = bp.port_wiring(SLAVE, slave_ports())
    assert len(wiring) == 19
    assert wiring[:5] == [("awvalid", "s_axil_awvalid"), ("awready", "s_axil_awready"),
                          ("awaddr", "s_axil_awaddr"), ("awprot", "s_axil_awprot"),
                          ("wvalid", "s_axil_wvalid")]


def test_a_master_port_has_its_directions_the_other_way_round():
    group = dict(SLAVE, checker="faxil_master", names="m_axil_{sig}")
    assert dict(bp.port_wiring(group, master_ports()))["bvalid"] == "m_axil_bvalid"


def test_a_name_can_carry_the_ports_direction_and_a_missing_protection_signal_is_tied_to_zero():
    ports = slave_ports("cfg_{sig}_{io}", skip=("awprot", "arprot"))
    wiring = dict(bp.port_wiring(dict(SLAVE, names="cfg_{sig}_{io}"), ports))
    assert (wiring["awvalid"], wiring["awready"]) == ("cfg_awvalid_i", "cfg_awready_o")
    assert (wiring["awprot"], wiring["arprot"]) == ("3'h0", "3'h0")


def test_a_missing_bus_signal_stops_the_pairing():
    with pytest.raises(ValueError, match="s_axil_bvalid"):
        bp.port_wiring(SLAVE, slave_ports(skip=("bvalid",)))


def test_a_port_facing_the_wrong_way_stops_the_pairing():
    group = dict(SLAVE, names="m_axil_{sig}")              # a slave checker on a master's ports
    with pytest.raises(ValueError, match="m_axil_awvalid is an output"):
        bp.port_wiring(group, master_ports())


def test_a_port_shared_by_several_bus_ports_is_wired_slice_by_slice():
    wiring = dict(bp.port_wiring(dict(SLAVE, count="S_COUNT"), slave_ports()))
    assert wiring["awvalid"] == "s_axil_awvalid[f_port]"
    assert wiring["awaddr"] == "s_axil_awaddr[f_port*ADDR_WIDTH +: ADDR_WIDTH]"
    assert wiring["wstrb"] == "s_axil_wstrb[f_port*(DATA_WIDTH/8) +: (DATA_WIDTH/8)]"
    assert wiring["bresp"] == "s_axil_bresp[f_port*2 +: 2]"


# ---------------------------------------------------------------- section

def test_the_section_adds_one_checker_per_port_with_its_counts_on_the_blocks_own_wires():
    text = bp.formal_section(TINY, slave_ports())
    assert text.startswith("`ifdef FORMAL\n") and text.rstrip().endswith("`endif")
    assert "localparam F_AXIL_LGDEPTH = 4;" in text
    assert ("wire [F_AXIL_LGDEPTH-1:0] faxil_s_axil_rd_outstanding, "
            "faxil_s_axil_wr_outstanding, faxil_s_axil_awr_outstanding;") in text
    assert "faxil_slave #(.C_AXI_DATA_WIDTH(DATA_WIDTH), .C_AXI_ADDR_WIDTH(ADDR_WIDTH)," in text
    assert ".F_OPT_ASSUME_RESET(1), .F_OPT_NO_RESET(1)) faxil_s_axil (" in text
    assert ".i_clk(clk), .i_axi_reset_n(!rst)," in text
    assert ".i_axi_awvalid(s_axil_awvalid)," in text
    assert ".f_axi_awr_outstanding(faxil_s_axil_awr_outstanding));" in text


def test_ports_shared_by_several_bus_ports_get_one_checker_each_in_a_named_loop():
    pairing = dict(TINY, lgdepth=6, ports=[dict(SLAVE, count="S_COUNT")])
    text = bp.formal_section(pairing, slave_ports())
    assert "localparam F_AXIL_LGDEPTH = 6;" in text
    assert "genvar f_port;" in text
    assert ("generate for (f_port = 0; f_port < S_COUNT; f_port = f_port + 1) "
            "begin : F_S_AXIL") in text
    assert "wire [F_AXIL_LGDEPTH-1:0] rd_outstanding, wr_outstanding, awr_outstanding;" in text
    assert ".i_axi_awaddr(s_axil_awaddr[f_port*ADDR_WIDTH +: ADDR_WIDTH])," in text


def test_a_port_on_its_own_clock_is_checked_on_that_clock_and_reset():
    pairing = dict(TINY, ports=[dict(SLAVE, clock="b_clk", reset_n="!b_rst")])
    assert ".i_clk(b_clk), .i_axi_reset_n(!b_rst)," in bp.formal_section(pairing, slave_ports())


# ---------------------------------------------------------------- setup

def test_the_setup_puts_the_section_in_the_top_module_and_ships_the_checker_unchanged(tmp_path):
    (tmp_path / "repo").mkdir()
    (tmp_path / "repo" / "tiny_slave.v").write_text(
        TINY_SLAVE + "module after_it(input wire x);\nendmodule\n")
    checkers = tmp_path / "checkers"
    checkers.mkdir()
    (checkers / "faxil_slave.v").write_text("module faxil_slave; // as shipped\nendmodule\n")
    sby = bp.make_setup(TINY, tmp_path / "setup", rtl_root=tmp_path, checker_dir=checkers)
    assert sby == tmp_path / "setup" / "formal" / "tiny_slave_small.sby"
    top = (tmp_path / "setup" / "rtl" / "tiny_slave.v").read_text()
    assert top.index("`ifdef FORMAL") < top.index("endmodule") < top.index("module after_it")
    assert top.count("endmodule") == 2
    assert (tmp_path / "setup" / "formal" / "faxil_slave.v").read_text() == \
        (checkers / "faxil_slave.v").read_text()
    cfg = sby.read_text()
    assert "[tasks]\nfrom_reset\nprf\n" in cfg
    assert "from_reset: mode bmc\nfrom_reset: depth 20\nprf: mode prove\nprf: depth 1\n" in cfg
    assert ("read -formal tiny_slave.v faxil_slave.v\nchparam -set ADDR_WIDTH 8 tiny_slave\n"
            "prep -top tiny_slave\n") in cfg
    assert cfg.endswith("[files]\n../rtl/tiny_slave.v\nfaxil_slave.v\n")


# ---------------------------------------------------------------- deciding

def _run(verdict, induction=None, failed_at=()):
    return {"verdict": verdict, "induction": induction, "failed_at": list(failed_at)}


STUCK, HARD = _run("UNKNOWN", induction="FAIL"), _run("OUR_TIME_LIMIT")


def test_a_pairing_that_breaks_a_bus_rule_from_reset_is_dropped_with_the_place():
    keep, why = bp.decide_pairing(_run("FAIL", failed_at=["faxil_slave.v:679.3-679.40"]),
                                  None, None)
    assert (keep, why) == (False, ["a run of 20 steps from reset breaks a check: "
                                   "faxil_slave.v:679.3-679.40"])


def test_a_pairing_whose_run_from_reset_gives_no_answer_is_dropped():
    assert bp.decide_pairing(_run("ERROR"), None, None) == (
        False, ["the run of 20 steps from reset gave ERROR"])


def test_a_pairing_our_one_step_check_proves_with_no_facts_is_dropped():
    assert bp.decide_pairing(_run("PASS"), _run("PASS", induction="PASS"), HARD) == (
        False, ["our 1-step check passes it with no facts"])


def test_a_pairing_pdr_proves_alone_is_dropped():
    assert bp.decide_pairing(_run("PASS"), STUCK, _run("PASS")) == (
        False, ["pdr proves it alone"])


def test_a_pairing_that_is_stuck_and_beyond_pdr_is_kept():
    assert bp.decide_pairing(_run("PASS"), STUCK, HARD) == (True, [])


def test_a_pairing_pdr_shows_breaking_a_rule_later_from_reset_is_dropped_with_the_step():
    # axil_register, 24 Dec 2026: fine for 20 steps, but the checkers' counts
    # fill up at step 35 when the far side never answers
    tail = ["SBY 16:56:43 [job] summary: engine_0 (abc pdr) returned FAIL",
            "SBY 16:56:43 [job] summary:   failed assertion axil_register.faxil_m_axil."
            "_witness_.check_assert_faxil_master_v_592_166 at faxil_master.v:592.3-592.25 step 35",
            "SBY 16:56:43 [job] DONE (FAIL, rc=2)"]
    pdr = dict(_run("FAIL", failed_at=["faxil_master.v:592.3-592.25"]), tail=tail)
    assert bp.decide_pairing(_run("PASS"), STUCK, pdr) == (
        False, ["pdr finds a run from reset that breaks a check at step 35: "
                "faxil_master.v:592.3-592.25"])


def test_a_rerun_studies_only_the_pairings_not_yet_in_the_log():
    pairings = [{"name": "a"}, {"name": "b"}, {"name": "c"}]
    assert [p["name"] for p in bp.todo(pairings, [{"block": "b"}], only=set())] == ["a", "c"]
    assert [p["name"] for p in bp.todo(pairings, [], only={"c"})] == ["c"]


def test_the_pairings_have_unique_names_and_reach_the_reviews_ten():
    names = [p["name"] for p in bp.PAIRINGS]
    assert len(names) == len(set(names)) >= 10
    assert all(p["note"] for p in bp.PAIRINGS)


# ---------------------------------------------------------------- real tools

def _tiny_repo(tmp_path):
    (tmp_path / "repo").mkdir()
    (tmp_path / "repo" / "tiny_slave.v").write_text(TINY_SLAVE)
    return tmp_path


def _not_counted(counted):
    def count(row, facts, work):
        counted.append(facts)
        return {"steps": None, "kept": None, "set_aside": [], "tries": [],
                "stopped": "not counted in this test"}
    return count


@real_tools
def test_the_small_slave_passes_from_reset_is_stuck_at_one_step_and_pdr_proves_it(tmp_path):
    counted = []
    row = bp.study_pairing(TINY, tmp_path / "work", rtl_root=_tiny_repo(tmp_path),
                           timeout=120, pdr_timeout=120, steps_back=_not_counted(counted))
    assert row["from_reset"]["verdict"] == "PASS"
    assert row["stuck_one_step"]["induction"] == "FAIL"
    assert row["prover_alone"]["verdict"] == "PASS"
    assert (row["keep"], row["reasons"], row["use"]) == (False, ["pdr proves it alone"], None)
    assert counted == []                    # the count is made only for a kept pairing
    assert (row["block"], row["task"], row["pool"]) == ("tiny_slave_small", "prf", "train")
    assert "faxil_slave #(" in row["stuck_files"]["tiny_slave.v"]
    assert list(row["checker_texts"]) == ["faxil_slave.v"]
    assert row["author_helpers_side_test_only"] == [] and row["no_author_proof"] is True


@real_tools
def test_a_kept_pairing_is_counted_with_no_facts_and_marked_for_training(tmp_path, monkeypatch):
    monkeypatch.setattr(bp.sp, "prover_alone", lambda *a, **k: dict(HARD, seconds=0.0))
    counted = []
    row = bp.study_pairing(TINY, tmp_path / "work", rtl_root=_tiny_repo(tmp_path),
                           timeout=120, pdr_timeout=120, steps_back=_not_counted(counted))
    assert (row["keep"], row["reasons"], row["use"]) == (True, [], "train")
    assert counted == [[]]
    assert row["steps_back_no_facts"]["stopped"] == "not counted in this test"


@real_tools
def test_a_pairing_row_is_one_the_solving_rounds_can_check(tmp_path):
    row = bp.study_pairing(TINY, tmp_path / "work", rtl_root=_tiny_repo(tmp_path),
                           timeout=120, pdr_timeout=120, steps_back=_not_counted([]))
    assert sr.check_answer(row, [], tmp_path / "rounds")["tier"] == "NOT_INDUCTIVE"
