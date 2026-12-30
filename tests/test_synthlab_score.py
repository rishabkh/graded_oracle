"""synthlab/done/score.py: one batch scored against DEFINITION.md, with
the evidence for every HARD design (28 Dec 2026)."""
import gzip
import json
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "synthlab" / "done"))
import checks                                                     # noqa: E402
import logic                                                      # noqa: E402
import score                                                      # noqa: E402
from checks import Result                                         # noqa: E402

needs_tools = pytest.mark.skipif(shutil.which("sby") is None,
                                 reason="needs sby and yosys")
V = """module three (input wire clk, input wire go, input wire [3:0] d,
              output wire [3:0] shown, output wire busy);
    reg [3:0] a = 4'd0, b = 4'd0, c = 4'd0, e = 4'd0;
    always @(posedge clk) if (go) begin
        a <= a + 4'd1; b <= b + 4'd1; c <= c + 4'd1; e <= e + 4'd1;
    end
    assign shown = a ^ b ^ c ^ d;
    assign busy = go && a[0];
    always @(posedge clk) assert (a != 4'd3 || e == 4'd3);
endmodule
"""
FACTS = ["a == b", "b == c", "c == e", "(a + 4'd0) == b"]
OTHER = """module other (input wire clk, output reg q = 1'b0);
    always @(posedge clk) q <= !q;
    always @(*) assert (q == 1'b0 || q == 1'b1);
endmodule
"""


LOGS = {"proven": ["proven_with_every_fact_given", "proven_with_its_facts"],
        "each_fact_needed": [f"without_fact_0{i}" for i in (1, 2, 3)],
        "needs_facts": ["without_facts"], "busy": ["busy_run"],
        "needs_a_new_fact": ["with_only_the_parents_facts"],
        "too_hard_for_pdr": ["pdr", "pdr_again_1", "pdr_again_2",
                             "pdr_again_3"]}
ALL_FAKE_PDR = {n: "log\n" for n in LOGS["too_hard_for_pdr"]}


def start(i, verilog=V, facts=FACTS, top="three", **more):
    return {"id": f"p0_{i:03d}", "generation": 0, "parent": None,
            "source_run_id": "run", "source_attempt": i, "verilog": verilog,
            "top_module": top, "clock": "clk", "invariants": facts,
            "construct": "Up counter: counts", "metrics": {}, **more}


def record(row, model="openai:gpt-6.1-sol"):
    return {"run_id": row["source_run_id"], "attempt": row["source_attempt"],
            "model": model, "construct": row.get("construct"),
            "raw_json": json.dumps(
                {k: row[k] for k in ("verilog", "invariants", "top_module")})}


def grown(i, parent, verilog=OTHER, facts=("q == q",), **more):
    return {"id": f"p1_{i:03d}", "generation": 1, "parent": parent["id"],
            "source_extension_id": f"e{i}", "verilog": verilog,
            "top_module": "other", "clock": "clk", "invariants": list(facts),
            "metrics": {}, **more}


def ext_record(row, model="openai:gpt-6.1-sol"):
    return {"extension_id": row["source_extension_id"], "model": model,
            "parent_id": row["parent"], "parent2_id": row.get("parent2"),
            "child_verilog": row["verilog"], "invariants": row["invariants"]}


def lines(path, rows):
    path.write_text("".join(json.dumps(r) + "\n" for r in rows))
    return str(path)


@pytest.fixture
def batch(tmp_path):
    """Files for a batch: rows, tries that were not kept, labels, kinds."""
    def make(rows, failed_tries=0, labels=None, extra=()):
        starts = [r for r in rows if r["generation"] == 0]
        kids = [r for r in rows if r["generation"]]
        lost = [{"run_id": "run", "attempt": 900 + i, "raw_json": None,
                 "model": "openai:gpt-6.1-sol"} for i in range(failed_tries)]
        (tmp_path / "lists").mkdir(exist_ok=True)
        (tmp_path / "lists" / "kinds_unseen_t.txt").write_text(
            "Card shuffler: deals\n")
        labels = labels or {r["id"]: "good" for r in rows}
        return ["--designs", lines(tmp_path / "d.jsonl", rows),
                "--initiator-log", lines(tmp_path / "i.jsonl",
                                         [record(r) for r in starts] + lost),
                "--extender-log", lines(tmp_path / "x.jsonl",
                                        [ext_record(r) for r in kids]),
                "--labels", lines(tmp_path / "l.jsonl", [
                    {"key": k, "label": v} for k, v in labels.items()]),
                "--held-out-lists", str(tmp_path / "lists"),
                "--kept-before", "none", "--parents", "none",
                "--work", str(tmp_path / "work"),
                "--evidence", str(tmp_path / "evidence"),
                "--out", str(tmp_path / "scores.json"), *extra]
    return make


@pytest.fixture
def fakes(monkeypatch):
    """Every tool check says yes, unless told otherwise; calls are noted."""
    calls, answers = [], {}

    def fake(name, **numbers):
        def check(row, *a):
            calls.append((name, row["id"]))
            got = answers.get((name, row["id"]), answers.get(name))
            return got or Result(True, numbers=numbers, logs={
                n: "log\n" for n in LOGS.get(name, ())})
        return check
    for name, numbers in {"no_tricks": {}, "input_rules": {},
                          "proven": {"facts": ["a", "b", "c"], "removed": []},
                          "needs_facts": {},
                          "each_fact_needed": {"facts_needed": 3,
                                               "different_facts": 2},
                          "needs_a_new_fact": {}, "busy": {},
                          "too_hard_for_pdr": {"pdr_seconds": 61,
                                               "pdr_limit_s": 60}}.items():
        monkeypatch.setattr(checks, name, fake(name, **numbers))
    monkeypatch.setattr(logic, "new_logic", fake(
        "new_logic", properties=1, new_properties=1,
        closest_for_each_property=[[None, 0.0]]))
    monkeypatch.setattr(logic, "shapes", lambda v, t: [frozenset({v[:40]})])
    monkeypatch.setattr(score, "state_bits", lambda v, t: 64)
    return calls, answers


def run(args, tmp_path):
    score.main(args)
    return json.loads((tmp_path / "scores.json").read_text())


# --- what counts -----------------------------------------------------------

def test_shares_are_out_of_all_tries(batch, fakes, tmp_path):
    a, b = start(1), start(2, OTHER, top="other")
    fakes[1][("busy", "p0_002")] = Result(False, "still")
    got = run(batch([a, b], failed_tries=2), tmp_path)
    assert got["tries"] == 4 and got["kept"] == 2 and got["hard"] == 1
    assert got["kept_share"] == 0.5 and got["hard_share"] == 0.25
    assert got["variety"] == 1.0
    assert got["median_state_bits"] == 64
    assert got["not_hard_because"] == {"busy": 1}
    assert got["designs"]["p0_002"]["why"] == "still"


def test_no_answer_is_never_hard_and_is_counted_apart(batch, fakes, tmp_path):
    fakes[1]["too_hard_for_pdr"] = Result(None, "pdr crashed")
    got = run(batch([start(1)]), tmp_path)
    assert got["hard"] == 0 and got["no_answer"] == {"too_hard_for_pdr": 1}
    assert not (tmp_path / "evidence").exists()


def test_part_of_a_batch_gives_no_shares(batch, fakes, tmp_path):
    args = batch([start(1), start(2, OTHER, top="other")])
    got = run(args + ["--only", "p0_001"], tmp_path)
    assert got["hard"] == 1 and got["kept"] == 1
    assert got["hard_share"] is None and got["kept_share"] is None


def test_a_check_that_crashes_is_no_answer(batch, fakes, tmp_path, monkeypatch):
    def boom(*a):
        raise RuntimeError("disk full")
    monkeypatch.setattr(checks, "busy", boom)
    got = run(batch([start(1)]), tmp_path)
    assert got["hard"] == 0 and got["no_answer"] == {"busy": 1}
    assert "disk full" in got["designs"]["p0_001"]["why"]
    # and a rerun asks again
    monkeypatch.setattr(checks, "busy", lambda *a: Result(True))
    assert run(batch([start(1)]), tmp_path)["hard"] == 1


def test_it_stops_at_the_first_no_and_pdr_comes_last(batch, fakes, tmp_path):
    calls, answers = fakes
    answers["proven"] = Result(False, "no")
    run(batch([start(1)]), tmp_path)
    assert [c for c, _ in calls] == ["no_tricks", "input_rules", "new_logic",
                                     "proven"]


def test_every_rule_can_be_asked_for(batch, fakes, tmp_path):
    calls, answers = fakes
    answers["busy"] = Result(False, "no")
    got = run(batch([start(1)], extra=["--every-rule"]), tmp_path)
    assert calls[-1][0] == "too_hard_for_pdr" and got["hard"] == 0


# --- who made it, its label, its kind, its copies --------------------------

def test_the_text_must_be_what_the_log_says_gpt_wrote(batch, fakes, tmp_path):
    row = start(1)
    args = batch([row])
    changed = dict(row, verilog=V.replace("4'd3", "4'd5"))
    lines(tmp_path / "d.jsonl", [changed])
    got = run(args, tmp_path)
    assert got["not_hard_because"] == {"made_by_gpt": 1}


def test_a_design_with_no_record_or_another_model_does_not_count(
        batch, fakes, tmp_path):
    row = start(1)
    args = batch([row])
    lines(tmp_path / "i.jsonl", [record(row, model="claude-opus")])
    assert run(args, tmp_path)["not_hard_because"] == {"made_by_gpt": 1}
    lines(tmp_path / "i.jsonl", [record(start(7))])
    assert run(args, tmp_path)["no_answer"] == {"made_by_gpt": 1}


def test_labels_later_files_correct_earlier_ones(batch, fakes, tmp_path):
    args = batch([start(1)], labels={"p0_001": "wrong"})
    assert run(args, tmp_path)["not_hard_because"] == {"labeled": 1}
    fix = lines(tmp_path / "fix.jsonl", [{"key": "p0_001", "label": "weak"}])
    at = args.index("--labels") + 2
    assert run(args[:at] + [fix] + args[at:], tmp_path)["hard"] == 1


def test_a_grown_design_takes_its_first_parents_kind(batch, fakes, tmp_path):
    a = start(1, construct="Card shuffler: deals")
    kid = grown(1, a)
    got = run(batch([a, kid]), tmp_path)
    assert got["not_hard_because"] == {"kind_allowed": 2}
    assert "Card" not in (tmp_path / "scores.json").read_text()


def test_a_grown_design_is_held_against_both_parents(batch, fakes, tmp_path,
                                                     monkeypatch):
    seen = []
    monkeypatch.setattr(checks, "needs_a_new_fact", lambda r, facts, w: (
        seen.append(facts), Result(True))[1])
    a = start(1, facts=["f1", "f2", "f3"])
    b = start(2, OTHER.replace("q <= !q", "q <= 1'b1 && !q || q && 1'b0"),
              facts=["g1"], top="other")
    kid = grown(1, a, parent2=b["id"])
    args = batch([a, b, kid])
    assert run(args, tmp_path)["hard"] == 3 and seen == [["f1", "f2", "f3", "g1"]]
    # its parent is nowhere to be found: no answer
    lines(tmp_path / "d.jsonl", [kid])
    assert run(args, tmp_path)["hard"] == 0


def test_the_same_design_twice_counts_once(batch, fakes, tmp_path):
    a = start(1)
    twin = start(2, V.replace("shown", "seen_out").replace("4'd3", "4'd9"))
    args = batch([a, twin])
    got = run(args, tmp_path)
    assert got["hard"] == 1 and got["variety"] == 0.5
    assert got["not_hard_because"] == {"not_a_copy": 1}
    before = lines(tmp_path / "kept.jsonl", [dict(a, id="old")])
    got = run(args + ["--kept-before", before], tmp_path)
    assert got["hard"] == 0 and got["variety"] == 0.0


JUNK = """    reg [7:0] j = 8'd1, k = 8'd0; reg [3:0] st = 4'd0;
    always @(posedge clk) begin
        j <= {j[6:0], j[7] ^ j[5] ^ j[4] ^ j[3]};
        case (st)
            4'd0: if (go) st <= 4'd3;
            4'd3: begin k <= j ^ k; st <= d[0] ? 4'd5 : 4'd0; end
            4'd5: begin k <= k + j; st <= 4'd9; end
            default: begin k <= k - 8'd3; st <= 4'd0; end
        endcase
    end
    assign junk = k ^ {4'd0, st};
"""


@needs_tools
def test_a_copy_with_an_unused_block_added_is_a_copy(batch, tmp_path,
                                                     monkeypatch):
    """The hole he closed on 28 Dec (rule 5c): the whole texts are not
    alike, but the logic the property depends on is."""
    monkeypatch.setattr(checks, "too_hard_for_pdr", lambda row, work, limit:
                        Result(True, numbers={"pdr_limit_s": limit},
                               logs=ALL_FAKE_PDR))
    padded = V.replace("output wire busy", "output wire busy, "
                       "output wire [7:0] junk").replace(
        "    always @(posedge clk) assert",
        JUNK + "    always @(posedge clk) assert")
    got = run(batch([start(1), start(2, padded)]), tmp_path)
    assert got["designs"]["p0_002"]["answers"]["not_a_copy"] is True
    assert got["not_hard_because"] == {"new_logic": 1}
    assert "p0_001" in got["designs"]["p0_002"]["why"]
    # variety counts it as a copy too
    assert got["variety"] == 0.5
    # what was worked out once is read back, also from a saved file
    monkeypatch.setattr(logic, "shapes", lambda *a: 1 / 0)
    known = shutil.copy(tmp_path / "work" / "shapes.jsonl",
                        tmp_path / "known.jsonl")
    (tmp_path / "work" / "shapes.jsonl").unlink()
    again = run(batch([start(1), start(2, padded)],
                      extra=["--known-logic", str(known)]), tmp_path)
    assert again["not_hard_because"] == {"new_logic": 1}


# --- picking up where it stopped -------------------------------------------

def test_a_rerun_does_only_what_is_missing(batch, fakes, tmp_path, monkeypatch):
    calls, _ = fakes
    args = batch([start(1)])
    first = run(args, tmp_path)
    n = len(calls)
    with open(tmp_path / "work" / "results.jsonl", "a") as fh:
        fh.write('{"id": "p0_0')                     # stopped while writing
    assert run(args, tmp_path)["hard"] == first["hard"] == 1
    assert len(calls) == n
    monkeypatch.setattr(score, "fingerprint", lambda: "another checker")
    run(args, tmp_path)
    assert len(calls) == 2 * n


def test_a_longer_limit_runs_only_pdr_again(batch, fakes, tmp_path):
    calls, _ = fakes
    args = batch([start(1)])
    run(args, tmp_path)
    del calls[:]
    fakes[1]["too_hard_for_pdr"] = Result(
        True, "", {"pdr_limit_s": 600}, ALL_FAKE_PDR)
    got = run(args + ["--limit", "600"], tmp_path)
    assert [c for c, _ in calls] == ["too_hard_for_pdr"]
    assert got["pdr_limit_s"] == 600


def test_never_more_checks_than_cores(monkeypatch):
    monkeypatch.setattr(score, "cores", lambda: 4)
    assert score.workers(None) == 4 and score.workers(2) == 2
    assert score.workers(99) == 4


# --- the evidence ----------------------------------------------------------

def test_evidence_holds_every_log_and_number(batch, fakes, tmp_path):
    long = "x\n" * 200_000
    fakes[1]["too_hard_for_pdr"] = Result(True, "", 
                                          {"pdr_seconds": 61, "pdr_limit_s": 60},
                                          {**ALL_FAKE_PDR, "pdr": long})
    run(batch([start(1)]), tmp_path)
    folder = tmp_path / "evidence" / "p0_001"
    s = json.loads((folder / "summary.json").read_text())
    assert s["hard"] is True and s["made_by"]["model"] == "openai:gpt-6.1-sol"
    assert s["checks"]["too_hard_for_pdr"]["pdr_seconds"] == 61
    assert s["checker"]["commit"] and s["tools"]
    assert set(s["checks"]) == set(score.RULES) - {"needs_a_new_fact"}
    assert (folder / "design.sv").read_text() == V
    assert set(s["logs"]) == {p.name for p in folder.glob("*.log*")}
    assert gzip.decompress((folder / "pdr.log.gz").read_bytes()).decode() == long
    assert score.evidence_problems(folder) == []


@pytest.mark.parametrize("spoil, word", [
    (lambda f: (f / "busy_run.log").write_text("changed"), "busy_run.log"),
    (lambda f: (f / "busy_run.log").unlink(), "busy_run.log"),
    (lambda f: (f / "design.sv").write_text(OTHER), "design.sv"),
    (lambda f: (f / "summary.json").unlink(), "summary.json"),
    (lambda f: (f / "extra.log").write_text("x"), "extra.log")])
def test_evidence_that_was_touched_is_named(batch, fakes, tmp_path, spoil, word):
    run(batch([start(1)]), tmp_path)
    folder = tmp_path / "evidence" / "p0_001"
    spoil(folder)
    assert word in " ".join(score.evidence_problems(folder))


def test_a_claim_missing_a_rule_is_not_complete(batch, fakes, tmp_path):
    run(batch([start(1)]), tmp_path)
    folder = tmp_path / "evidence" / "p0_001"
    s = json.loads((folder / "summary.json").read_text())
    del s["checks"]["busy"]
    (folder / "summary.json").write_text(json.dumps(s))
    assert "busy" in " ".join(score.evidence_problems(folder))


@needs_tools
def test_a_real_design_from_start_to_recheck(batch, tmp_path, monkeypatch):
    """Everything real but pdr, which solves a toy this small at once."""
    def pdr(row, work, limit):
        return Result(True, numbers={"pdr_seconds": limit, "pdr_limit_s": limit},
                      logs=ALL_FAKE_PDR)
    real = checks.too_hard_for_pdr
    monkeypatch.setattr(checks, "too_hard_for_pdr", pdr)
    got = run(batch([start(1)]), tmp_path)
    assert got["hard"] == 1, got["designs"]
    folder = tmp_path / "evidence" / "p0_001"
    s = json.loads((folder / "summary.json").read_text())
    assert s["checks"]["proven"]["facts"] == FACTS[:3]
    assert s["checks"]["proven"]["removed"] == FACTS[3:]
    assert score.recheck(folder, tmp_path / "again", held_out=str(
        tmp_path / "lists")) == []
    # a number that was made up shows
    s["checks"]["busy"]["registers"] = 40
    (folder / "summary.json").write_text(json.dumps(s))
    assert any("registers" in p for p in score.recheck(
        folder, tmp_path / "again2", held_out=str(tmp_path / "lists")))
    # and so does a design pdr really solves
    monkeypatch.setattr(checks, "too_hard_for_pdr", real)
    s["checks"]["busy"]["registers"] = 4
    (folder / "summary.json").write_text(json.dumps(s))
    assert any("pdr proves it" in p for p in score.recheck(
        folder, tmp_path / "again3", held_out=str(tmp_path / "lists")))


@needs_tools
def test_a_silent_alarm_is_counted_out_and_stays_out_in_the_recheck(
        batch, tmp_path, monkeypatch):
    """Rule 5a since 30 Dec 2026, from the first look to the second."""
    monkeypatch.setattr(checks, "too_hard_for_pdr", lambda row, work, limit:
                        Result(True, numbers={"pdr_limit_s": limit},
                               logs=ALL_FAKE_PDR))
    alarm = V.replace("output wire busy", "output wire bad, output wire busy"
                      ).replace("    assign busy", "    assign bad = a == 4'd3 "
                                "&& e != 4'd3;\n    assign busy").replace(
        "assert (a != 4'd3 || e == 4'd3)", "assert (!bad)")
    got = run(batch([start(1, alarm)]), tmp_path)
    assert got["hard"] == 1, got["designs"]
    folder = tmp_path / "evidence" / "p0_001"
    s = json.loads((folder / "summary.json").read_text())
    assert s["checks"]["busy"]["outputs_the_property_holds_still"] == ["bad"]
    assert "mode prove" in (folder / "output_held_still_01.log").read_text()
    assert score.recheck(folder, tmp_path / "again", held_out=str(
        tmp_path / "lists")) == []


def test_score_sh_runs_from_any_folder(tmp_path):
    r = subprocess.run(["bash", str(ROOT / "synthlab/done/score.sh"), "--help"],
                       cwd=tmp_path, capture_output=True, text=True)
    assert r.returncode == 0 and "--designs" in r.stdout, r.stderr


# --- things that could look fine and be wrong ------------------------------

def test_two_designs_with_one_id_stop_the_run(batch, fakes, tmp_path):
    """Ids that start again each night: tonight's p0_001 would hide last
    night's from the copy check, and stand in for it as a parent."""
    args = batch([start(1)])
    old = lines(tmp_path / "kept.jsonl", [start(1, OTHER, top="other")])
    for option in ("--kept-before", "--parents"):
        with pytest.raises(SystemExit) as stop:
            score.main(args + [option, old])
        assert "p0_001" in str(stop.value)
    assert not (tmp_path / "scores.json").exists()


def test_a_design_kept_before_is_no_new_design(batch, fakes, tmp_path):
    a = start(1)
    before = lines(tmp_path / "kept.jsonl", [a])
    got = run(batch([a]) + ["--kept-before", before], tmp_path)
    assert got["not_hard_because"] == {"not_a_copy": 1}


def test_evidence_that_no_longer_holds_goes(batch, fakes, tmp_path):
    args, folder = batch([start(1)]), tmp_path / "evidence" / "p0_001"
    fakes[1]["too_hard_for_pdr"] = Result(
        True, "", {"pdr_limit_s": 60}, ALL_FAKE_PDR)
    run(args, tmp_path)
    # pdr needs 5 minutes: still hard at 60 s, so that claim stands
    fakes[1]["too_hard_for_pdr"] = Result(False, "pdr proves it")
    run(args + ["--limit", "600"], tmp_path)
    assert score.evidence_problems(folder) == []
    # a check that broke says nothing against it
    was = checks.busy
    checks.busy = lambda *a: 1 / 0
    shutil.rmtree(tmp_path / "work")
    assert run(args, tmp_path)["no_answer"] and folder.exists()
    checks.busy = was
    # judged wrong after all: the claim goes
    fix = lines(tmp_path / "l.jsonl", [{"key": "p0_001", "label": "wrong"}])
    assert run(args, tmp_path)["hard"] == 0 and fix
    assert not folder.exists()


def test_a_screen_never_replaces_the_longer_run(batch, fakes, tmp_path):
    args, folder = batch([start(1)]), tmp_path / "evidence" / "p0_001"
    for limit in (600, 60):
        fakes[1]["too_hard_for_pdr"] = Result(
            True, "", {"pdr_limit_s": limit}, ALL_FAKE_PDR)
        run(args + ["--limit", str(limit)], tmp_path)
    assert "600 s" in json.loads((folder / "summary.json").read_text())["bar"]


def test_the_checker_may_not_change_during_a_run(batch, fakes, tmp_path,
                                                 monkeypatch):
    prints = iter(["one"] + ["two"] * 9)
    monkeypatch.setattr(score, "fingerprint", lambda: next(prints))
    with pytest.raises(SystemExit) as stop:
        score.main(batch([start(1)]))
    assert "changed" in str(stop.value)
    assert not (tmp_path / "evidence").exists()


def test_the_tools_versions_are_part_of_the_checker(monkeypatch):
    """An answer from another yosys is not this one's."""
    before = score.fingerprint()
    monkeypatch.setattr(score, "tools", lambda: {"yosys": "9.99"})
    assert score.fingerprint() != before


def test_no_answer_is_asked_again(batch, fakes, tmp_path):
    """The machine was busy, or a program hung: that says nothing about the
    design, so the next run asks again."""
    calls, answers = fakes
    answers["busy"] = Result(None, "ran out of time")
    args = batch([start(1)])
    assert run(args, tmp_path)["no_answer"] == {"busy": 1}
    del answers["busy"], calls[:]
    assert run(args, tmp_path)["hard"] == 1
    assert [c for c, _ in calls] == ["busy", "too_hard_for_pdr"]


def gut_logs(f, s):
    for name in s["logs"]:
        (f / name).unlink()
    s["logs"] = {}


@pytest.mark.parametrize("change, word", [
    (gut_logs, "pdr"),
    (lambda f, s: s["logs"].pop("without_fact_02.log"), "without_fact_02"),
    (lambda f, s: s.update(bar="pdr has no answer in 600 s"), "bar"),
    (lambda f, s: s["made_by"].update(model="claude"), "made_by"),
    (lambda f, s: s["checker"]["files"].update(
        {"oracle/sby.py": "0" * 64}), "oracle/sby.py"),
    (lambda f, s: s["tools"].update(yosys="Yosys 9.99"), "yosys")])
def test_evidence_that_does_not_back_its_own_claim(batch, fakes, tmp_path,
                                                   change, word):
    run(batch([start(1)]), tmp_path)
    folder = tmp_path / "evidence" / "p0_001"
    s = json.loads((folder / "summary.json").read_text())
    change(folder, s)
    (folder / "summary.json").write_text(json.dumps(s))
    assert word in " ".join(score.recheck(folder, tmp_path / "again",
                                          str(tmp_path / "lists")))


@pytest.mark.parametrize("left_out", ["--kept-before", "--parents", "--labels",
                                      "--initiator-log", "--extender-log"])
def test_nothing_is_left_out_without_saying_so(batch, fakes, tmp_path, capsys,
                                               left_out):
    """Without the designs kept before, an old copy would pass as new."""
    args = batch([start(1)])
    at = args.index(left_out)
    with pytest.raises(SystemExit):
        score.main(args[:at] + args[at + 2:])
    assert left_out in capsys.readouterr().err


def test_hard_designs_with_one_fact_in_pieces_are_counted_apart(
        batch, fakes, tmp_path):
    got = run(batch([start(1)]), tmp_path)
    assert got["hard"] == 1
    assert got["hard_with_fewer_than_3_different_facts"] == ["p0_001"]


def test_empty_lines_do_not_make_a_design_longer(batch, fakes, tmp_path):
    padded = start(1, V.replace("endmodule", "\n" * 300 + "// x\nendmodule"))
    assert run(batch([padded]), tmp_path)["median_lines"] == len(V.splitlines())


# --- made ready for the sprint (29 Dec 2026) --------------------------------

def test_memory_designs_are_counted_apart(batch, fakes, tmp_path):
    fifo = start(0, construct="Synchronous FIFO: keeps words in order")
    plain = start(1, verilog=V.replace("three", "four"), top="four")
    kid = grown(0, plain)
    args = batch([fifo, plain, kid], failed_tries=0)
    log = [json.loads(l) for l in open(args[3])]
    log[0]["construct"] = fifo["construct"]
    log.append({"run_id": "run", "attempt": 77, "raw_json": None,
                "model": "openai:gpt-6.1-sol",
                "construct": "Dual-port RAM: two readers"})
    lines(Path(args[3]), log)
    steps = [json.loads(l) for l in open(args[5])]
    steps[0]["move"] = "STORAGE"
    lines(Path(args[5]), steps)
    s = run(args, tmp_path)
    got = s["memory"]
    assert (got["tried"], got["kept"]) == (3, 2)
    assert got["hard"] == sum(s["designs"][i]["hard"]
                              for i in ("p0_000", "p1_000"))
    assert {i for i, d in s["designs"].items() if d["asked_for_memory"]} == {
        "p0_000", "p1_000"}


def test_an_array_in_the_text_is_noted_too(batch, fakes, tmp_path):
    held = V.replace("module three", "module arr").replace(
        "    assign shown", "    reg [7:0] mem [0:3];\n    assign shown")
    s = run(batch([start(0), start(1, verilog=held, top="arr")]), tmp_path)
    assert [s["designs"][i]["holds_an_array"] for i in ("p0_000", "p0_001")
            ] == [False, True]


def test_an_old_design_yosys_cannot_read_stops_nothing(batch, fakes, tmp_path,
                                                       monkeypatch):
    """One unreadable design from before the sprint would otherwise leave
    every new one without an answer. It is left out and named."""
    old = lines(tmp_path / "old.jsonl", [
        {"id": "before_1", "top_module": "x", "verilog": "module x; oops"},
        {"id": "before_2", "top_module": "y", "verilog": "module y; fine"}])
    real = score.Shapes.of
    monkeypatch.setattr(score.Shapes, "of", lambda self, row: (
        None if row["id"] == "before_1" else real(self, row)))
    args = batch([start(0)])
    args[args.index("--kept-before") + 1] = old
    s = run(args, tmp_path)
    assert s["earlier_designs_whose_logic_could_not_be_read"] == ["before_1"]
    assert "new_logic" not in s["no_answer"]


def test_the_same_yosys_built_for_another_machine_is_the_same(monkeypatch):
    said = {"Darwin": "Yosys 0.67+4 (git sha1 b88b73a99-dirty, Release, "
                      "Clang /usr/local/osxcross/aarch64-apple 18.1.8)",
            "Linux": "Yosys 0.67+4 (git sha1 b88b73a99, Release, "
                     "GNU /usr/bin/x86_64-linux-gnu-g++ 13)"}
    got = []
    for text in said.values():
        score.tools.cache_clear()
        monkeypatch.setattr(score.subprocess, "run", lambda ask, **k: (
            subprocess.CompletedProcess(ask, 0, text + "\n", "")))
        got.append((score.tools()["yosys"], score.Shapes.how()))
    score.tools.cache_clear()
    assert got[0] == got[1] and "b88b73a99" in got[0][0]


def test_two_threads_of_one_core_are_one_core(tmp_path, monkeypatch):
    for cpu, both in ((0, "0-1"), (1, "0-1"), (2, "2-3"), (3, "2-3")):
        d = tmp_path / f"cpu{cpu}" / "topology"
        d.mkdir(parents=True)
        (d / "thread_siblings_list").write_text(both + "\n")
    monkeypatch.setattr(score.sys, "platform", "linux")
    monkeypatch.setattr(score.os, "sched_getaffinity",
                        lambda pid: {0, 1, 2, 3}, raising=False)
    monkeypatch.setattr(score, "CPUS", tmp_path)
    assert score.cores() == 2
    monkeypatch.setattr(score, "CPUS", tmp_path / "nothing")
    assert score.cores() == 4


def test_the_evidence_names_the_processor(batch, fakes, tmp_path):
    run(batch([start(0)]), tmp_path)
    s = json.loads((tmp_path / "evidence/p0_000/summary.json").read_text())
    assert s["machine"]["cpu"] == score.cpu() != ""


def test_a_claim_can_be_withdrawn(batch, fakes, tmp_path):
    s = run(batch([start(0, construct="Synchronous FIFO: keeps order"),
                   start(1, verilog=OTHER, top="other")],
                  failed_tries=2), tmp_path)
    assert (s["hard"], s["hard_share"]) == (2, 0.5)
    s = score.withdraw(s, {"p0_000": ["too_hard_for_pdr", "pdr solves it"]})
    d = s["designs"]["p0_000"]
    assert (d["hard"], d["stopped_by"], d["why"]) == (
        False, "too_hard_for_pdr", "pdr solves it")
    assert (s["hard"], s["hard_share"], s["kept"]) == (1, 0.25, 2)
    assert s["not_hard_because"] == {"too_hard_for_pdr": 1}
    assert s["memory"]["hard"] == 0 and s["memory"]["kept"] == 1
    assert sum(v["hard"] for v in s["hard_by_state_bits"].values()) == 1
    assert s["every_answer"]["too_hard_for_pdr"] == {"yes": 1, "no": 1}
    assert s["withdrawn"] == ["p0_000"]
    # a claim whose files are not what was checked breaks no rule of its own
    s = score.withdraw(s, {"p0_001": ["evidence", "design.sv was changed"]})
    assert s["hard"] == 0 and s["not_hard_because"]["evidence"] == 1
