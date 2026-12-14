"""Chosen designs added to a training file (task A12 of the
harder-starting-designs plan, 14 Dec 2026).

Step 4 of that plan asks whether hard designs teach our solving model more
than easy ones: the best set's file, byte for byte, plus the hard arm's
designs, against the same file plus the easy arm's. A design is added
under the rule build_sft.py --clean applies: its facts must pass the
1-step check (training/one_step.py), and the scoring checker must read
every fact. A design the base already holds, or one never put through the
1-step check, stops the run, since either would quietly change what the
two arms compare."""
import json
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))
sys.path.insert(0, str(ROOT / "training"))
sys.path.insert(0, str(ROOT / "extender"))

import add_designs_to_set as A                                   # noqa: E402
from solver_baseline import SOLVER_PROMPT                        # noqa: E402

FACTS = {"a": ["c <= 2'd3"], "b": ["c != 2'd2", "c <= 2'd3"],
         "c": ["c <= 2'd3"], "base1": ["c <= 2'd1"]}


def design(name):
    return (f"module {name}(input clk);\n  reg [1:0] c = 0;\n"
            "  always @(posedge clk) c <= c + 1;\nendmodule\n")


def base_line(name, held=False):
    return json.dumps({"prompt": SOLVER_PROMPT.format(verilog=design(name)),
                       "completion": json.dumps({"invariants": FACTS[name]}),
                       "holdout": held})


def row(name, invariants=None):
    return {"id": f"p0_{name}", "generation": 0, "verilog": design(name),
            "top_module": name,
            "invariants": FACTS[name] if invariants is None else invariants}


def one_step_lines(name, passes=True, clauses=None):
    """The 1-step check's lines for a design: its full answer (-1), the
    20-step control (-2), and each fact dropped in turn."""
    clauses = FACTS[name] if clauses is None else clauses
    tier = "INDUCTIVE" if passes else "NOT_INDUCTIVE"
    rid = f"p0_{name}"
    lines = [{"id": rid, "dropped": -1, "clause": None,
              "n_clauses": len(clauses), "tier": tier, "clock_edge_fix": True},
             {"id": rid, "dropped": -2, "clause": None,
              "n_clauses": len(clauses), "tier": "INDUCTIVE",
              "clock_edge_fix": True}]
    lines += [{"id": rid, "dropped": i, "clause": c,
               "n_clauses": len(clauses), "tier": "NOT_INDUCTIVE",
               "clock_edge_fix": True, "trace": f"step 0: without {c}"}
              for i, c in enumerate(clauses)]
    return [dict({"trace": None}, **line) for line in lines]


def write(path, rows):
    path.write_text("".join((r if isinstance(r, str) else json.dumps(r))
                            + "\n" for r in rows))
    return path


@pytest.fixture
def files(tmp_path):
    base = write(tmp_path / "base.jsonl", [base_line("base1"),
                                           base_line("base1", held=True)])
    corpus = write(tmp_path / "corpus.jsonl",
                   [row("a"), row("b"), row("c"), row("base1")])
    ids = tmp_path / "ids.txt"
    ids.write_text("# the arm\np0_a\np0_b\n")
    log = write(tmp_path / "one_step.jsonl",
                one_step_lines("a") + one_step_lines("b")
                + one_step_lines("c"))
    out = tmp_path / "out.jsonl"
    argv = ["--base", str(base), "--corpus", str(corpus), "--ids-file",
            str(ids), "--one-step", str(log), "--out", str(out)]
    return base, ids, log, out, argv


def test_base_lines_identical(files):
    base, _, _, out, argv = files
    A.main(argv)
    assert out.read_bytes()[:len(base.read_bytes())] == base.read_bytes()


def test_appended_pairs_trained_on(files):
    """The added designs follow the base as solver questions with their own
    facts, every one trained on (holdout false)."""
    base, _, _, out, argv = files
    A.main(argv)
    added = [json.loads(l) for l in
             out.read_text().splitlines()[len(base.read_text().splitlines()):]]
    assert added == [
        {"prompt": SOLVER_PROMPT.format(verilog=design(n)),
         "completion": json.dumps({"invariants": FACTS[n]}),
         "holdout": False} for n in ("a", "b")]


def test_duplicate_refused(files, tmp_path):
    """A design the base already holds, even with other spacing, stops the
    run with nothing written."""
    _, ids, log, out, argv = files
    # both have 1-step results, so only the base can stop them
    write(log, one_step_lines("a") + one_step_lines("base1") + [
        dict(line, id="p0_spaced") for line in one_step_lines("base1")])
    ids.write_text("p0_a\np0_base1\n")
    with pytest.raises(SystemExit, match="already in the base file: p0_base1"):
        A.main(argv)
    assert not out.exists()
    spaced = dict(row("base1"), id="p0_spaced",
                  verilog=design("base1").replace("\n  ", "\n      "))
    corpus = write(tmp_path / "corpus2.jsonl", [row("a"), spaced])
    ids.write_text("p0_spaced\n")
    argv = list(argv)
    argv[argv.index("--corpus") + 1] = str(corpus)
    with pytest.raises(SystemExit,
                       match="already in the base file: p0_spaced"):
        A.main(argv)
    assert not out.exists()


def test_missing_one_step_refused(files):
    _, ids, _, out, argv = files
    ids.write_text("p0_a\np0_base1\n".replace("p0_base1", "p0_c"))
    log_without_c = Path(argv[argv.index("--one-step") + 1])
    write(log_without_c, one_step_lines("a"))
    with pytest.raises(SystemExit, match="training/one_step.py") as stop:
        A.main(argv)
    assert "p0_c" in str(stop.value)
    assert not out.exists()


def test_one_step_results_for_another_design_refused(files):
    """The 1-step log is shared and names designs by id only: results whose
    facts are not this design's facts belong to another design."""
    _, _, log, out, argv = files
    write(log, one_step_lines("a")
          + one_step_lines("b", clauses=["c != 2'd2", "c <= 2'd1"]))
    with pytest.raises(SystemExit, match="p0_b"):
        A.main(argv)
    assert not out.exists()


def test_a_design_failing_the_one_step_rule_is_left_out_and_named(
        files, capsys):
    base, _, log, out, argv = files
    write(log, one_step_lines("a") + one_step_lines("b", passes=False))
    A.main(argv)
    added = out.read_text().splitlines()[len(base.read_text().splitlines()):]
    assert [json.loads(l)["prompt"] for l in added] == [
        SOLVER_PROMPT.format(verilog=design("a"))]
    said = capsys.readouterr().out
    assert "left out 1 that fail the 1-step rule: p0_b" in said


def test_an_id_the_corpus_lacks_stops_the_run(files):
    _, ids, _, out, argv = files
    ids.write_text("p0_a\np9_999\n")
    with pytest.raises(SystemExit, match="p9_999"):
        A.main(argv)
    assert not out.exists()


def test_existing_out_refused(files):
    _, _, _, out, argv = files
    out.write_text("a file a model was trained on\n")
    with pytest.raises(SystemExit, match="exists"):
        A.main(argv)
    assert out.read_text() == "a file a model was trained on\n"


def test_the_report_gives_pairs_and_answer_characters(files, capsys):
    """The storage set's lesson: its answers were 79% of the answer text,
    so the report says how much answer text the added designs bring."""
    base, _, _, out, argv = files
    A.main(argv)
    said = capsys.readouterr().out
    base_chars = 2 * len(json.dumps({"invariants": FACTS["base1"]}))
    added_chars = sum(len(json.dumps({"invariants": FACTS[n]}))
                      for n in ("a", "b"))
    assert "added 2 designs" in said
    assert (f"answer characters: {added_chars} added to the base's "
            f"{base_chars}") in said
    share = round(100 * added_chars / (added_chars + base_chars))
    assert f"{share}% of the new file's answer text" in said
