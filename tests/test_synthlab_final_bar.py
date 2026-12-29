"""The final hard set: claims that also stand when pdr gets 10 minutes."""
import json
import subprocess
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "synthlab" / "done"))
import checks                                                    # noqa: E402
import final_bar                                                 # noqa: E402
import score                                                     # noqa: E402
from checks import Result                                        # noqa: E402


@pytest.fixture
def claims(tmp_path, monkeypatch):
    """Three HARD claims; pdr says what `says` holds for each design."""
    monkeypatch.setattr(score, "evidence_problems", lambda f: [])
    says, asked = {}, []

    def pdr(row, work, limit_s):
        asked.append((row["id"], limit_s))
        ok = says.get(row["id"], True)
        return Result(ok, "" if ok else "pdr proves it" if ok is False else
                      "it crashed", {"pdr_limit_s": limit_s}, {"pdr": "log\n"})
    monkeypatch.setattr(checks, "too_hard_for_pdr", pdr)
    for i in ("a", "b", "c"):
        folder = tmp_path / "evidence" / i
        folder.mkdir(parents=True)
        (folder / "summary.json").write_text(json.dumps(
            {"id": i, "hard": True, "design_sha256": f"sha of {i}"}))
        (folder / "given.json").write_text(json.dumps({"row": {
            "id": i, "verilog": "", "top_module": "t"}}))

    def go():
        asked.clear()
        got = final_bar.run(tmp_path / "evidence", tmp_path / "final",
                            tmp_path / "work", workers=2)
        return got, sorted(asked)
    go.says, go.at = says, tmp_path
    return go


def test_only_claims_that_stand_for_10_minutes_pass(claims):
    claims.says["b"] = False
    got, asked = claims()
    assert got == {"pass": ["a", "c"], "solved": ["b"], "no answer": []}
    assert asked == [("a", 600), ("b", 600), ("c", 600)]
    s = json.loads((claims.at / "final/a/summary.json").read_text())
    assert s["passes"] is True and s["design_sha256"] == "sha of a"
    assert s["logs"] == {"pdr.log": score._sha("log\n")}
    assert (claims.at / "final/a/pdr.log").read_text() == "log\n"
    assert s["checker"] and s["tools"] and s["machine"]
    assert json.loads((claims.at / "final/b/summary.json").read_text())[
        "passes"] is False


def test_run_again_it_asks_only_what_has_no_answer(claims):
    claims.says["c"] = None
    got, _ = claims()
    assert got["no answer"] == ["c"] and got["pass"] == ["a", "b"]
    claims.says["c"] = True
    got, asked = claims()
    assert got["pass"] == ["a", "b", "c"] and asked == [("c", 600)]


def test_another_design_under_the_same_name_is_asked_anew(claims):
    claims()
    path = claims.at / "evidence/a/summary.json"
    path.write_text(json.dumps({"id": "a", "hard": True,
                                "design_sha256": "changed"}))
    assert claims()[1] == [("a", 600)]


def test_a_claim_with_spoiled_evidence_is_not_asked(claims, monkeypatch):
    monkeypatch.setattr(score, "evidence_problems",
                        lambda f: ["spoiled"] if f.name == "b" else [])
    got, asked = claims()
    assert got["no answer"] == ["b"] and [i for i, _ in asked] == ["a", "c"]


def test_the_script_runs_from_any_folder(tmp_path):
    r = subprocess.run(["bash", str(ROOT / "synthlab/done/final_bar.sh"),
                        "--help"], cwd=tmp_path, capture_output=True, text=True)
    assert r.returncode == 0 and "10 minutes" in r.stdout, r.stderr
