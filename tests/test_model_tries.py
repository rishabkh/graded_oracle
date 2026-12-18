"""Our best model tries each design N times (14 Dec 2026 plan, task A3).

Hard means a design our best model can't solve. initiator/model_tries.py
asks the served model the question it was trained on, checks each answer
at the initiator's acceptance settings, and counts the tries solved: k = 0
is "never", 1-2 of 8 "almost", 3 or more "easy".

The model, the server's model list and the checks are faked here, except
in the last test, which needs sby.
"""
import json
import sys
import time
from pathlib import Path
from types import SimpleNamespace

import pytest

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))
sys.path.insert(0, str(ROOT / "initiator"))
sys.path.insert(0, str(ROOT / "extender"))

import model_tries as mt                                         # noqa: E402
from all_designs import key_of                                   # noqa: E402
from oracle.sby import sby_available                             # noqa: E402
from solver_baseline import SOLVER_PROMPT                        # noqa: E402

JUDGE = "/n/netscratch/lab/judge/merged"
V = """module top(input clk, input rst, output reg [1:0] s);
    // the comment the model was trained with
    initial s = 2'd0;
    always @(posedge clk) s <= rst ? 2'd0 : s + 2'd1;
    always @(posedge clk) assert (s != 2'd3 || 1'b1);
endmodule
"""
GOOD = ["s <= 2'd3"]


def _row(id_, verilog=V):
    return {"id": id_, "verilog": verilog, "top_module": "top",
            "clock": "clk", "antecedents": [], "sanity_covers": [],
            "invariants": GOOD, "metrics": {"engine_alone": "timed_out"}}


class FakeSolve:
    """The served model: answers from its script in order; an Exception in
    the script is raised, as a dropped connection would be."""

    def __init__(self, answers):
        self.answers = list(answers)
        self.prompts = []

    def __call__(self, prompt_text):
        n = len(self.prompts)
        self.prompts.append(prompt_text)
        answer = self.answers[min(n, len(self.answers) - 1)]
        if isinstance(answer, Exception):
            raise answer
        return answer


class FakeGrade:
    def __init__(self, tier="PROVEN", sleep_s=0.0):
        self.tier = tier
        self.sleep_s = sleep_s
        self.calls = []
        self.limits = []

    def __call__(self, row, invariants, workdir_root, timeout_s=None):
        self.calls.append((row["id"], tuple(invariants)))
        self.limits.append((row["id"], timeout_s))
        if self.sleep_s:
            time.sleep(self.sleep_s)
        return {"tier": self.tier, "solved": self.tier == "PROVEN",
                "reason": f"fake {self.tier}", "grade_wall_s": 0.5,
                "malformed": False}


def _listing(root):
    return SimpleNamespace(data=[SimpleNamespace(id="llm", root=root)])


@pytest.fixture
def served(monkeypatch):
    """A server, an endpoint and sby, all ready; returns a function that
    installs the fakes for the model and the checks."""
    monkeypatch.setenv("QWEN_BASE_URL", "http://localhost:8000/v1")
    monkeypatch.setenv("QWEN_API_KEY", "none")
    monkeypatch.setenv("QWEN_MODEL", "llm")
    monkeypatch.setattr(mt, "sby_available", lambda: True)

    def install(answers=((GOOD, None),), tier="PROVEN", root=JUDGE,
                sleep_s=0.0):
        solve = FakeSolve(answers)
        grade = FakeGrade(tier, sleep_s)
        monkeypatch.setattr(mt, "solve", solve)
        monkeypatch.setattr(mt, "grade_answer", grade)
        monkeypatch.setattr(mt, "list_models", lambda: _listing(root))
        return solve, grade
    return install


def _files(tmp_path, ids, rows=None):
    rows = rows or [_row(i) for i in ids]
    corpus = tmp_path / "corpus.jsonl"
    corpus.write_text("".join(json.dumps(r) + "\n" for r in rows))
    ids_file = tmp_path / "ids.txt"
    ids_file.write_text("".join(i + "\n" for i in ids))
    return corpus, ids_file


def _args(tmp_path, corpus, ids_file, tries=8, workers=1, expect=JUDGE,
          summary=True):
    argv = ["--corpus", str(corpus), "--ids-file", str(ids_file),
            "--tries", str(tries), "--workers", str(workers),
            "--out", str(tmp_path / "tries.jsonl"),
            "--expect-model", expect]
    if summary:
        argv += ["--summary", str(tmp_path / "summary.jsonl")]
    return argv


def _read(path):
    return [json.loads(l) for l in Path(path).read_text().splitlines()]


def test_grade_settings_match_acceptance():
    import run
    assert mt.GRADE == run.GRADE_KWARGS


def test_classes():
    assert [mt.model_class(k, 8) for k in (0, 1, 2, 3, 8)] == \
        ["never", "almost", "almost", "easy", "easy"]


def test_plan_order_and_resume():
    assert mt.plan_jobs(["a", "b"], 2, {("a", 0)}) == \
        [("a", 1), ("b", 0), ("b", 1)]


def test_the_question_is_the_one_it_was_trained_on(served, tmp_path):
    solve, _ = served()
    corpus, ids = _files(tmp_path, ["p0_000"])
    assert mt.main(_args(tmp_path, corpus, ids, tries=1)) == 0
    [prompt] = solve.prompts
    # build_sft.build_pair: the design as written, comments and all
    assert prompt == SOLVER_PROMPT.format(verilog=V)
    assert "the comment the model was trained with" in prompt


def test_refuses_other_served_model(served, tmp_path, capsys):
    solve, grade = served(root="/n/netscratch/lab/other/merged")
    corpus, ids = _files(tmp_path, ["p0_000"])
    assert mt.main(_args(tmp_path, corpus, ids)) == 2
    assert solve.prompts == [] and grade.calls == []
    assert not (tmp_path / "tries.jsonl").exists()
    assert "other/merged" in capsys.readouterr().err


def test_a_trailing_slash_is_the_same_model(served, tmp_path):
    served(root=JUDGE + "/")
    corpus, ids = _files(tmp_path, ["p0_000"])
    assert mt.main(_args(tmp_path, corpus, ids, tries=1)) == 0


def test_malformed_counts_as_not_solved(served, tmp_path):
    solve, grade = served(answers=[
        (None, "truncated at 16000 tokens: '...'"),
        (["nosuch_signal == 1'b0"], None),
        (GOOD, None)])
    corpus, ids = _files(tmp_path, ["p0_000"])
    assert mt.main(_args(tmp_path, corpus, ids, tries=3)) == 0
    rows = sorted(_read(tmp_path / "tries.jsonl"), key=lambda r: r["try"])
    assert [(r["solved"], r["malformed"]) for r in rows] == \
        [(False, True), (False, True), (True, False)]
    assert "nosuch_signal" in rows[1]["reason"]
    # neither malformed answer reached the checker
    assert grade.calls == [("p0_000", tuple(GOOD))]
    [s] = _read(tmp_path / "summary.jsonl")
    assert (s["tries"], s["solved"], s["malformed"]) == (3, 1, 2)


class SlowServer:
    """The served model's endpoint, through solve_qwen's own client: every
    answer takes `answer_s` seconds and runs to the length limit, as a
    looping answer does. A request whose time limit (the client's default:
    600 s) is shorter raises the client's timeout error."""

    def __init__(self, answer_s):
        self.answer_s = answer_s
        self.limits = []
        self.chat = SimpleNamespace(completions=SimpleNamespace(
            create=self.create))

    def create(self, **kw):
        import httpx
        import openai
        limit = kw.get("timeout", 600)
        self.limits.append(limit)
        if limit is not None and limit < self.answer_s:
            raise openai.APITimeoutError(
                request=httpx.Request("POST", "http://localhost:8000/v1"))
        return SimpleNamespace(choices=[SimpleNamespace(
            message=SimpleNamespace(content="{\"invariants\": [\"s =="),
            finish_reason="length")])


def test_an_answer_that_runs_long_counts_as_a_cut_off_try(served, tmp_path,
                                                         monkeypatch):
    """16000 tokens from the 32B judge, 6 answers at once, can take longer
    than the client's default 600 s. A timed-out answer is lost and asked
    again, so a design whose answers loop every time would never get its
    summary; given time, the answer stops at the length limit and counts
    as a broken (failed) try, as in scoring."""
    import solver_baseline
    server = SlowServer(answer_s=900)
    monkeypatch.setattr(solver_baseline.solve_qwen, "client", server)
    monkeypatch.setattr(mt, "grade_answer", FakeGrade())
    monkeypatch.setattr(mt, "list_models", lambda: _listing(JUDGE))
    corpus, ids = _files(tmp_path, ["a"])
    assert mt.main(_args(tmp_path, corpus, ids, tries=1)) == 0
    [row] = _read(tmp_path / "tries.jsonl")
    assert (row["tier"], row["solved"], row["malformed"]) == \
        ("MALFORMED", False, True)
    assert row["reason"].startswith("truncated at 16000 tokens")
    assert server.limits == [mt.ANSWER_TIME_S]
    # an hour: 16000 tokens at under 5 a second still finish
    assert mt.ANSWER_TIME_S >= 16000 / 5
    [s] = _read(tmp_path / "summary.jsonl")
    assert (s["tries"], s["solved"], s["malformed"]) == (1, 0, 1)


def test_every_row_records_served_model(served, tmp_path):
    served()
    corpus, ids = _files(tmp_path, ["p0_000", "p0_001"])
    assert mt.main(_args(tmp_path, corpus, ids, tries=2)) == 0
    rows = _read(tmp_path / "tries.jsonl")
    assert len(rows) == 4
    assert {r["served_model"] for r in rows} == {JUDGE}
    for r in rows:
        assert r["key"] == key_of(V)
        assert set(r) >= {"id", "key", "try", "served_model", "tier",
                          "solved", "reason", "solver_invariants",
                          "solve_wall_s", "grade_wall_s", "timestamp"}


def test_workers_run_at_once(served, tmp_path):
    served(sleep_s=0.2)
    corpus, ids = _files(tmp_path, ["p0_000"])
    t0 = time.monotonic()
    assert mt.main(_args(tmp_path, corpus, ids, tries=6, workers=6)) == 0
    assert time.monotonic() - t0 < 0.6
    assert len(_read(tmp_path / "tries.jsonl")) == 6


def test_resume_skips_done_pairs(served, tmp_path):
    solve, _ = served()
    corpus, ids = _files(tmp_path, ["a", "b"])
    out = tmp_path / "tries.jsonl"
    done = {"id": "a", "key": key_of(V), "try": 0, "served_model": JUDGE,
            "tier": "FALSE", "solved": False, "malformed": False,
            "reason": "an earlier run", "solver_invariants": ["s == 2'd1"],
            "solve_wall_s": 3.0, "grade_wall_s": 2.0,
            "timestamp": "2026-12-15T10:00:00"}
    out.write_text(json.dumps(done) + "\n")
    assert mt.main(_args(tmp_path, corpus, ids, tries=2)) == 0
    assert len(solve.prompts) == 3                  # (a,1), (b,0), (b,1)
    rows = _read(out)
    assert rows[0] == done                          # appended, not rewritten
    assert sorted((r["id"], r["try"]) for r in rows) == \
        [("a", 0), ("a", 1), ("b", 0), ("b", 1)]
    summary = {s["id"]: s for s in _read(tmp_path / "summary.jsonl")}
    assert (summary["a"]["tries"], summary["a"]["solved"]) == (2, 1)
    assert (summary["b"]["tries"], summary["b"]["solved"]) == (2, 2)


def test_a_cut_off_last_line_is_skipped_and_kept_apart(served, tmp_path,
                                                       capsys):
    """A run killed while writing leaves half a line at the end of --out.
    The rerun says so, skips it, asks that try again, and starts its own
    lines on a fresh line, so the half line never swallows one."""
    solve, _ = served()
    corpus, ids = _files(tmp_path, ["a"])
    out = tmp_path / "tries.jsonl"
    done = {"id": "a", "key": key_of(V), "try": 0, "served_model": JUDGE,
            "tier": "FALSE", "solved": False, "malformed": False,
            "reason": "an earlier run", "solver_invariants": ["s == 2'd1"],
            "solve_wall_s": 3.0, "grade_wall_s": 2.0,
            "timestamp": "2026-12-15T10:00:00"}
    half = json.dumps(dict(done, try_=1))[:40]
    out.write_text(json.dumps(done) + "\n" + half)
    assert mt.main(_args(tmp_path, corpus, ids, tries=2)) == 0
    assert len(solve.prompts) == 1                  # (a,1) again
    lines = out.read_text().splitlines()
    assert lines[:2] == [json.dumps(done), half]    # nothing rewritten
    assert json.loads(lines[2])["try"] == 1
    assert len(lines) == 3 and out.read_text().endswith("\n")
    [s] = _read(tmp_path / "summary.jsonl")
    assert (s["tries"], s["solved"]) == (2, 1)
    assert "1 line(s) could not be read" in capsys.readouterr().out


def test_refuses_to_add_to_another_models_tries(served, tmp_path, capsys):
    solve, _ = served()
    corpus, ids = _files(tmp_path, ["a"])
    out = tmp_path / "tries.jsonl"
    out.write_text(json.dumps({"id": "a", "key": key_of(V), "try": 0,
                               "served_model": "/x/other/merged",
                               "solved": True, "malformed": False}) + "\n")
    assert mt.main(_args(tmp_path, corpus, ids, tries=2)) == 2
    assert solve.prompts == []
    assert "/x/other/merged" in capsys.readouterr().err


def test_a_lost_answer_is_not_logged_and_the_summary_waits(served,
                                                            tmp_path):
    solve, _ = served(answers=[ConnectionError("tunnel closed"),
                               (GOOD, None)])
    corpus, ids = _files(tmp_path, ["a"])
    assert mt.main(_args(tmp_path, corpus, ids, tries=2)) == 0
    assert [r["try"] for r in _read(tmp_path / "tries.jsonl")] == [1]
    # one try is missing, so no summary yet; a rerun asks it again
    assert not (tmp_path / "summary.jsonl").exists()
    assert mt.main(_args(tmp_path, corpus, ids, tries=2)) == 0
    assert len(solve.prompts) == 3
    [s] = _read(tmp_path / "summary.jsonl")
    assert (s["tries"], s["solved"]) == (2, 2)


def test_summary_refuses_an_existing_file(served, tmp_path):
    solve, _ = served()
    corpus, ids = _files(tmp_path, ["a"])
    (tmp_path / "summary.jsonl").write_text("old\n")
    assert mt.main(_args(tmp_path, corpus, ids, tries=1)) == 2
    assert solve.prompts == []
    assert (tmp_path / "summary.jsonl").read_text() == "old\n"


def test_summary_counts_each_try_once():
    rows = [{"id": "a", "key": "k", "try": t, "solved": s, "malformed": m,
             "served_model": JUDGE}
            for t, s, m in [(0, False, True), (1, True, False),
                            (1, True, False), (2, True, False)]]
    rows.append({"id": "b", "key": "kb", "try": 0, "solved": False,
                 "malformed": False, "served_model": JUDGE})
    summary = mt.summarize(rows, 2)          # try 2 is past --tries 2
    # 1 of 2 solved is more than a quarter: easy
    assert summary == [
        {"id": "a", "key": "k", "tries": 2, "solved": 1, "malformed": 1,
         "served_model": JUDGE, "class": "easy"},
        {"id": "b", "key": "kb", "tries": 1, "solved": 0, "malformed": 0,
         "served_model": JUDGE, "class": "never"}]


def test_the_summary_names_the_model_that_made_the_tries(served, tmp_path):
    """Step 4 serves four models in turn through the same port: the
    summary says whose tries it counts."""
    served()
    corpus, ids = _files(tmp_path, ["a", "b"])
    assert mt.main(_args(tmp_path, corpus, ids, tries=1)) == 0
    assert {s["id"]: s["served_model"]
            for s in _read(tmp_path / "summary.jsonl")} == \
        {"a": JUDGE, "b": JUDGE}


def test_an_id_missing_from_the_corpus_stops_the_run(served, tmp_path):
    solve, _ = served()
    corpus, _ = _files(tmp_path, ["a"])
    ids = tmp_path / "other_ids.txt"
    ids.write_text("a\nnot_there\n")
    assert mt.main(_args(tmp_path, corpus, ids, tries=1)) == 2
    assert solve.prompts == []


def test_dry_asks_nothing(monkeypatch, tmp_path, capsys):
    monkeypatch.setattr(mt, "list_models", lambda: pytest.fail("asked"))
    monkeypatch.setattr(mt, "solve", lambda p: pytest.fail("asked"))
    corpus, ids = _files(tmp_path, ["a", "b"])
    argv = _args(tmp_path, corpus, ids, tries=8) + ["--dry"]
    assert mt.main(argv) == 0
    assert "16 tries" in capsys.readouterr().out


# --- time limits (15 Dec 2026) ---
# The review he pasted on 15 Dec: give each right answer up to 15 minutes
# in a rehearsal and record how long it takes; then give each design three
# times that in the real run, never under 5 minutes. Three grown designs
# (p1_017, p2_009, p1_048) were kept only by the extender's 900 s second
# check, so at 300 s even a perfect answer may read "not solved".

def test_each_check_gets_the_acceptance_time_limit_by_default(served,
                                                              tmp_path):
    _, grade = served()
    corpus, ids = _files(tmp_path, ["a"])
    assert mt.main(_args(tmp_path, corpus, ids, tries=1)) == 0
    assert grade.limits == [("a", 300)]
    [row] = _read(tmp_path / "tries.jsonl")
    assert row["timeout_s"] == 300


def test_the_rehearsal_gives_each_answer_longer(served, tmp_path):
    _, grade = served()
    corpus, ids = _files(tmp_path, ["a", "b"])
    argv = _args(tmp_path, corpus, ids, tries=1) + ["--timeout-s", "900"]
    assert mt.main(argv) == 0
    assert sorted(grade.limits) == [("a", 900), ("b", 900)]
    assert {r["timeout_s"] for r in _read(tmp_path / "tries.jsonl")} == {900}


def test_the_time_limit_reaches_the_checker(monkeypatch, tmp_path):
    seen = {}

    def fake_grade(sv, prop, **kw):
        seen.update(kw)
        return SimpleNamespace(tier=mt.Tier.PROVEN, reason="fake")
    monkeypatch.setattr(mt, "grade", fake_grade)
    out = mt.grade_answer(_row("a"), GOOD, tmp_path, timeout_s=900)
    assert seen["timeout_s"] == 900
    # the rest stays at the acceptance settings
    assert (seen["pdr_timeout_s"], seen["cover_depth"]) == (120, "auto")
    assert out["solved"] is True


def _rehearsal(tmp_path, entries):
    """A rehearsal's tries log: (id, solved, grade_wall_s[, design])."""
    path = tmp_path / "rehearsal.jsonl"
    lines = []
    for entry in entries:
        id_, solved, wall = entry[:3]
        design = entry[3] if len(entry) > 3 else V
        lines.append(json.dumps({
            "id": id_, "key": key_of(design), "try": 0,
            "served_model": "/stand-in/right_answers",
            "tier": "PROVEN" if solved else "TIMEOUT", "solved": solved,
            "malformed": False, "grade_wall_s": wall}) + "\n")
    path.write_text("".join(lines))
    return path


def test_each_design_gets_three_times_its_right_answers_time(served,
                                                            tmp_path, capsys):
    _, grade = served()
    corpus, ids = _files(tmp_path, ["fast", "slow", "unproven", "absent"])
    log = _rehearsal(tmp_path, [("fast", True, 40.0), ("slow", True, 401.2),
                                ("unproven", False, 900.0)])
    argv = (_args(tmp_path, corpus, ids, tries=1)
            + ["--time-limits-from", str(log)])
    assert mt.main(argv) == 0
    # never under the acceptance setting; 3 x 401.2 s, rounded up
    assert sorted(grade.limits) == [("fast", 300), ("slow", 1204)]
    out = capsys.readouterr().out
    # no answer can be proven where the right one was not: left out, named
    assert "2 design(s) left out" in out
    assert "unproven" in out and "absent" in out
    # the summary holds the designs tried, so it is written
    assert [s["id"] for s in _read(tmp_path / "summary.jsonl")] == \
        ["fast", "slow"]


def test_a_rehearsal_of_another_design_text_gives_no_time(served, tmp_path,
                                                         capsys):
    _, grade = served()
    corpus, ids = _files(tmp_path, ["a", "changed"])
    other = V.replace("s + 2'd1", "s + 2'd2")
    log = _rehearsal(tmp_path, [("a", True, 10.0),
                                ("changed", True, 10.0, other)])
    argv = (_args(tmp_path, corpus, ids, tries=1)
            + ["--time-limits-from", str(log)])
    assert mt.main(argv) == 0
    assert grade.limits == [("a", 300)]
    out = capsys.readouterr().out
    assert "1 design(s) left out" in out and "changed" in out


def test_a_rehearsal_with_no_right_answer_stops_the_run(served, tmp_path):
    solve, _ = served()
    corpus, ids = _files(tmp_path, ["a"])
    log = _rehearsal(tmp_path, [("a", False, 300.0)])
    argv = (_args(tmp_path, corpus, ids, tries=1)
            + ["--time-limits-from", str(log)])
    assert mt.main(argv) == 2
    assert solve.prompts == []
    assert not (tmp_path / "tries.jsonl").exists()


def test_a_missing_rehearsal_log_stops_the_run(served, tmp_path):
    solve, _ = served()
    corpus, ids = _files(tmp_path, ["a"])
    argv = (_args(tmp_path, corpus, ids, tries=1)
            + ["--time-limits-from", str(tmp_path / "no_such_log.jsonl")])
    assert mt.main(argv) == 2
    assert solve.prompts == []


def test_dry_shows_the_designs_left_out(monkeypatch, tmp_path, capsys):
    monkeypatch.setattr(mt, "list_models", lambda: pytest.fail("asked"))
    monkeypatch.setattr(mt, "solve", lambda p: pytest.fail("asked"))
    corpus, ids = _files(tmp_path, ["a", "b"])
    log = _rehearsal(tmp_path, [("a", True, 10.0)])
    argv = (_args(tmp_path, corpus, ids, tries=8)
            + ["--dry", "--time-limits-from", str(log)])
    assert mt.main(argv) == 0
    out = capsys.readouterr().out
    assert "1 design(s) left out" in out and "= 8 tries" in out


# --- broken tools (review note 103, 18 Dec 2026) ---
# A checker ERROR counts as a failed try. If the tools break mid-run (a
# full disk, a missing solver), every later check fails and those designs
# would read "never solved", that is, hard. So after an ERROR the tool
# checks a design known to pass; if that fails too, the run stops and the
# broken try is not written.

def test_a_checker_error_with_working_tools_is_a_failed_try(served,
                                                            tmp_path,
                                                            monkeypatch):
    served(tier="ERROR")
    asked = []
    monkeypatch.setattr(mt, "tools_work",
                        lambda workdir: asked.append(workdir) or True)
    corpus, ids = _files(tmp_path, ["a"])
    assert mt.main(_args(tmp_path, corpus, ids, tries=2)) == 0
    rows = _read(tmp_path / "tries.jsonl")
    assert [(r["tier"], r["solved"]) for r in rows] == \
        [("ERROR", False), ("ERROR", False)]
    assert len(asked) == 2
    [s] = _read(tmp_path / "summary.jsonl")
    assert (s["tries"], s["solved"]) == (2, 0)


def test_a_checker_error_with_broken_tools_stops_the_run(served, tmp_path,
                                                         monkeypatch,
                                                         capsys):
    served(tier="ERROR")
    monkeypatch.setattr(mt, "tools_work", lambda workdir: False)
    corpus, ids = _files(tmp_path, ["a", "b"])
    assert mt.main(_args(tmp_path, corpus, ids, tries=2)) == 2
    # nothing a broken checker said is kept, and no summary is written
    assert not (tmp_path / "tries.jsonl").exists() or \
        _read(tmp_path / "tries.jsonl") == []
    assert not (tmp_path / "summary.jsonl").exists()
    assert "known to pass" in capsys.readouterr().err


def test_no_known_good_check_without_a_checker_error(served, tmp_path,
                                                     monkeypatch):
    served(tier="NOT_INDUCTIVE")
    monkeypatch.setattr(mt, "tools_work",
                        lambda workdir: pytest.fail("checked"))
    corpus, ids = _files(tmp_path, ["a"])
    assert mt.main(_args(tmp_path, corpus, ids, tries=1)) == 0


@pytest.mark.skipif(not sby_available(),
                    reason="sby not on PATH - activate hwtools first")
def test_the_known_good_design_passes_with_working_tools(tmp_path):
    assert mt.tools_work(tmp_path) is True


# --- the real checker (run after hwtools) ---

@pytest.mark.skipif(not sby_available(),
                    reason="sby not on PATH - activate hwtools first")
def test_grade_answer_on_the_one_hot_example(tmp_path):
    ex = json.loads((ROOT / "initiator" / "exemplars.json").read_text())
    row = dict(ex["B_onehot"], id="B_onehot")
    good = mt.grade_answer(row, row["invariants"], tmp_path / "good")
    assert (good["tier"], good["solved"]) == ("PROVEN", True)
    bad = mt.grade_answer(row, ["state == 4'b0000"], tmp_path / "bad")
    assert bad["tier"] != "PROVEN" and bad["solved"] is False
