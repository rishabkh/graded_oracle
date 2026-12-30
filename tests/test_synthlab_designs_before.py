"""The list of designs a new one may not copy (synthlab/done/
designs_before.py)."""
import json
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "synthlab" / "done"))
import designs_before                                            # noqa: E402


def row(i, text):
    return {"id": i, "top_module": "m", "verilog": text}


def put(path, *rows):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("".join(json.dumps(r) + "\n" for r in rows))


def test_the_designs_of_the_first_three_runs_come_after_the_others(tmp_path):
    def git(*a):
        return subprocess.run(
            ["git", "-c", "user.name=t", "-c", "user.email=t@t", *a],
            cwd=tmp_path, check=True, capture_output=True, text=True).stdout
    git("init", "-q", "-b", "main")
    for n, text in ((1, "module m; one"), (2, "module m; two")):
        put(tmp_path / f"synthlab/batches/2026-12-30_run{n}/designs.jsonl",
            row(f"2026-12-30_run{n}_d0_000", text),
            row(f"2026-12-30_run{n}_d0_001", "module m;  known"))
    git("add", "-A")
    git("commit", "-qm", "the first runs")
    commit = git("rev-parse", "HEAD").strip()
    git("rm", "-rq", "synthlab")            # they are on no branch of ours
    put(tmp_path / "extender/corpus_a.jsonl", row("a", "module m; known"))
    got = designs_before.collect(tmp_path, commit)
    assert [(r["id"], r["found_in"]) for r in got] == [
        ("before_0000_a", "corpus_a.jsonl"),
        ("before_0001_2026-12-30_run1_d0_000",
         "synthlab/batches/2026-12-30_run1/designs.jsonl"),
        ("before_0002_2026-12-30_run2_d0_000",
         "synthlab/batches/2026-12-30_run2/designs.jsonl")]


def test_a_copy_of_a_design_of_the_first_three_runs_never_counts_as_new():
    """The list in git holds them, and the logic behind their properties."""
    import make_batch
    import score
    rows = make_batch._lines(ROOT / make_batch.BEFORE)
    mine = [r for r in rows if "_2026-12-30_run" in r["id"]]
    assert len(mine) == 87
    logic = {r["design"] for r in make_batch._lines(
        ROOT / make_batch.BEFORE_LOGIC)}
    assert all(score.Shapes.key(r) in logic for r in mine)
