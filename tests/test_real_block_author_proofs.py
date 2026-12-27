"""Proof setups run exactly as shipped (step 1b of the AFRA lessons plan,
24 Dec 2026): the 20 Dec spike behind author_proofs_wb2axip_as_shipped,
made a tool for any repo laid out like ZipCPU's. Tests marked real_tools
need sby (hwtools)."""
import json
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
for _p in (ROOT, ROOT / "initiator", ROOT / "training", ROOT / "real_blocks"):
    sys.path.insert(0, str(_p))

import author_proofs as ap                                       # noqa: E402
import stuck_proofs as sp                                        # noqa: E402
from oracle.sby import sby_available                             # noqa: E402

real_tools = pytest.mark.skipif(not sby_available(), reason="needs sby (hwtools)")

TOP = """\
module top(input wire i_clk, output reg [3:0] o_count);
\tinitial o_count = 0;
\talways @(posedge i_clk)
\tif (o_count == 4'd5)
\t\to_count <= 0;
\telse
\t\to_count <= o_count + 1;
`ifdef\tFORMAL
\talways @(*)
\t\tassert(o_count != 4'd12);
\talways @(*)
\t\tassert(o_count <= 4'd5);
`endif
endmodule
"""

SBY = """\
[tasks]
cvr
prf

[options]
cvr: mode cover
prf: mode prove
depth 4

[engines]
smtbmc

[script]
read -formal top.v
prep -top top

[files]
../../rtl/top.v
"""


def _repo(tmp_path, name="toy", top=TOP):
    repo = tmp_path / name
    (repo / "rtl").mkdir(parents=True)
    (repo / "bench" / "formal").mkdir(parents=True)
    (repo / "rtl" / "top.v").write_text(top)
    sby = repo / "bench" / "formal" / "top.sby"
    sby.write_text(SBY)
    return repo, sby


@real_tools
def test_only_full_proof_tasks_count_and_the_first_is_run(tmp_path):
    _, sby = _repo(tmp_path)
    assert ap.prove_tasks(sby) == [("prf", 4)]


@real_tools
def test_a_setup_is_run_as_shipped_and_its_verdict_kept(tmp_path):
    _, sby = _repo(tmp_path)
    got = ap.run_setup("top", sby, "prf", tmp_path / "work", timeout=120)
    assert (got["block"], got["task"], got["depth"], got["verdict"]) == ("top", "prf", 4, "PASS")
    assert got["sby"] == str(sby) and got["tail"] == []
    _, bad = _repo(tmp_path, "broken", TOP.replace("o_count != 4'd12", "o_count != 4'd3"))
    got = ap.run_setup("top", bad, "prf", tmp_path / "work2", timeout=120)
    assert got["verdict"] == "FAIL" and got["tail"]


@real_tools
def test_a_setup_past_the_time_limit_is_marked_as_ours(tmp_path):
    _, sby = _repo(tmp_path)
    got = ap.run_setup("top", sby, "prf", tmp_path / "work", timeout=0.01)
    assert got["verdict"] == "OUR_TIME_LIMIT"


def test_the_setups_are_those_the_kept_apart_check_kept(tmp_path):
    log = tmp_path / "kept_apart.jsonl"
    log.write_text("".join(json.dumps(x) + "\n" for x in (
        {"repo": "sdspi", "setup": "sdspi/bench/formal/sdcmd.sby", "apart": True},
        {"repo": "sdspi", "setup": "sdspi/bench/formal/sdaxil.sby", "apart": False},
        {"repo": "zipcpu", "setup": "zipcpu/bench/mcy/eq.sby", "apart": None},
        {"repo": "zipcpu", "setup": "zipcpu/bench/formal/div.sby", "apart": True})))
    assert ap.kept_setups(log, tmp_path / "pool") == [
        ("sdspi", tmp_path / "pool" / "sdspi/bench/formal/sdcmd.sby"),
        ("zipcpu", tmp_path / "pool" / "zipcpu/bench/formal/div.sby")]


def test_a_rerun_skips_setups_already_run(tmp_path, monkeypatch):
    ran = []

    def run_setup(block, sby, task, work, timeout):
        ran.append(block)
        return {"block": block, "task": task, "verdict": "PASS", "seconds": 1.0}
    monkeypatch.setattr(ap, "run_setup", run_setup)
    monkeypatch.setattr(ap, "prove_tasks", lambda sby: [("prf", 4)])
    setups = [("sdspi", tmp_path / "sdcmd.sby"), ("zipcpu", tmp_path / "div.sby")]
    out = tmp_path / "out.jsonl"
    ap.run_all(setups, out, tmp_path / "work", workers=1, timeout=60, say=lambda *a: None)
    ap.run_all(setups, out, tmp_path / "work", workers=1, timeout=60, say=lambda *a: None)
    assert ran == ["sdcmd", "div"]
    recs = [json.loads(x) for x in out.read_text().splitlines()]
    assert [(r["block"], r["repo"], r["pool"]) for r in recs] == [
        ("sdcmd", "sdspi", "test"), ("div", "zipcpu", "test")]


def test_a_setup_with_no_full_proof_is_recorded_not_run(tmp_path, monkeypatch):
    monkeypatch.setattr(ap, "prove_tasks", lambda sby: [])
    monkeypatch.setattr(ap, "run_setup", lambda *a, **k: pytest.fail("ran"))
    out = tmp_path / "out.jsonl"
    ap.run_all([("zipcpu", tmp_path / "cover_only.sby")], out, tmp_path / "work",
               workers=1, timeout=60, say=lambda *a: None)
    [rec] = [json.loads(x) for x in out.read_text().splitlines()]
    assert (rec["block"], rec["verdict"]) == ("cover_only", "NO_FULL_PROOF")


def test_the_stuck_proof_study_finds_each_setup_where_the_runner_saw_it(tmp_path):
    # a ZipCPU setup is not at <repo>/bench/formal/<block>.sby of one repo
    proofs = tmp_path / "proofs.jsonl"
    sby = tmp_path / "pool" / "dbgbus" / "hexbus" / "bench" / "formal" / "hbexec.sby"
    proofs.write_text(json.dumps({"block": "hbexec", "task": "", "verdict": "PASS",
                                  "pool": "test", "sby": str(sby)}) + "\n")
    assert sp._setups(proofs, "/no/repo", set(), dumptasks=lambda p: [""]) == [
        ("hbexec", "", "test", sby)]
