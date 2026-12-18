"""The judge's solved tries kept as extra training answers (18 Dec 2026,
from the training-data review he pasted: "run the judge's tries 8 times
per design ... and keep every successful try as an extra answer").
"""
import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))
sys.path.insert(0, str(ROOT / "training"))
sys.path.insert(0, str(ROOT / "initiator"))
sys.path.insert(0, str(ROOT / "extender"))

import extra_answers_from_judge_tries as xa                      # noqa: E402
from all_designs import key_of                                   # noqa: E402
from solver_baseline import SOLVER_PROMPT                        # noqa: E402

V = """module top(input clk, output reg [1:0] s);
    reg [1:0] t;
    always @(posedge clk) begin s <= s + 2'd1; t <= t + 2'd1; end
    always @(posedge clk) assert (s == t);
endmodule
"""
W = V.replace("output reg [1:0] s", "output reg [1:0] s, output wire u")


def _design(i, v, facts):
    return {"id": i, "verilog": v, "top_module": "top", "invariants": facts}


def _try(i, v, t, facts, solved=True):
    return {"id": i, "key": key_of(v), "try": t, "solver_invariants": facts,
            "tier": "PROVEN" if solved else "NOT_INDUCTIVE", "solved": solved}


def _files(tmp_path, designs, tries):
    corpus, log = tmp_path / "corpus.jsonl", tmp_path / "tries.jsonl"
    corpus.write_text("".join(json.dumps(d) + "\n" for d in designs))
    log.write_text("".join(json.dumps(t) + "\n" for t in tries))
    return corpus, log


def _read(path):
    return [json.loads(l) for l in Path(path).read_text().splitlines()]


def _run(tmp_path, designs, tries, *extra):
    corpus, log = _files(tmp_path, designs, tries)
    out = tmp_path / "extra.jsonl"
    code = xa.main(["--tries", str(log), "--corpus", str(corpus),
                    "--out", str(out), *extra])
    return code, out


def test_one_pair_per_different_answer(tmp_path):
    designs = [_design("d0", V, ["s == t"])]
    tries = [_try("d0", V, 0, ["s <= 2'd3", "s==t"]),
             _try("d0", V, 1, ["s == t", "s <= 2'd3"]),     # the same facts
             _try("d0", V, 2, ["t == s"]),
             _try("d0", V, 3, ["s != t"], solved=False)]
    code, out = _run(tmp_path, designs, tries)
    assert code == 0
    got = _read(out)
    assert [(r["id"], r["try"]) for r in got] == [("d0", 0), ("d0", 2)]
    assert got[0]["prompt"] == SOLVER_PROMPT.format(verilog=V)
    assert got[0]["completion"] == json.dumps(
        {"invariants": ["s <= 2'd3", "s==t"]})
    assert all(r["holdout"] is False for r in got)


def test_the_planted_answer_is_not_added_again(tmp_path):
    designs = [_design("d0", V, ["s == t", "s <= 2'd3"])]
    tries = [_try("d0", V, 0, ["s <= 2'd3", "s == t"]),
             _try("d0", V, 1, ["t == s"])]
    _, out = _run(tmp_path, designs, tries)
    assert [r["try"] for r in _read(out)] == [1]


def test_a_try_on_another_version_of_the_design_is_left_out(tmp_path,
                                                            capsys):
    designs = [_design("d0", V, ["s == t"])]
    tries = [_try("d0", W, 0, ["t == s"])]
    code, out = _run(tmp_path, designs, tries)
    assert code == 0 and _read(out) == []
    assert "another version" in capsys.readouterr().out


def test_ids_file_and_a_cap_per_design(tmp_path):
    designs = [_design("d0", V, ["s == t"]), _design("d1", W, ["s == t"])]
    tries = [_try("d0", V, 0, ["t == s"]), _try("d0", V, 1, ["s <= 2'd3"]),
             _try("d1", W, 0, ["t == s"])]
    ids = tmp_path / "ids.txt"
    ids.write_text("d0\n")
    _, out = _run(tmp_path, designs, tries, "--ids-file", str(ids),
                  "--max-per-design", "1")
    assert [(r["id"], r["try"]) for r in _read(out)] == [("d0", 0)]


def test_never_writes_over_and_stops_on_an_unknown_design(tmp_path):
    designs = [_design("d0", V, ["s == t"])]
    code, out = _run(tmp_path, designs, [_try("dX", V, 0, ["t == s"])])
    assert code == 2 and not out.exists()
    out.write_text("keep me\n")
    code, _ = _run(tmp_path, designs, [_try("d0", V, 0, ["t == s"])])
    assert code == 2 and out.read_text() == "keep me\n"
