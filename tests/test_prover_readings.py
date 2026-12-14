"""A prover reading for every design (14 Dec 2026 plan, task A2).

32 of the 201 sound pilot starts have no reading from the prover alone
(abc pdr, no facts): 27 were never tried, because k-induction without facts
ran out of its 300 s first, and 5 stopped with abc's "Design contains 'x' or
'z' bits". extender/prover_readings.py runs the missing reading: the design
as written, mode prove, abc pdr, 120 s - the checker's own second opinion.

The proof runs are faked here (no tools needed), except the last test.
"""
import json
import sys
import time
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))
sys.path.insert(0, str(ROOT / "extender"))

import prover_readings as pr                                     # noqa: E402
from all_designs import key_of                                   # noqa: E402
from build_corpus import engine_word                             # noqa: E402
from oracle.sby import PDR_ENGINE, SbyOutcome, sby_available     # noqa: E402

V = """module top(input clk, input d);
    reg q = 1'b0;
    always @(posedge clk) q <= d;
    always @(posedge clk) assert (q == q);
endmodule
"""
XZ = ("ERROR: Design contains 'x' or 'z' bits. Use 'setundef' to replace "
      "those bits with constants.")
PARSE = "ERROR: Parser error in line top.sv:3: syntax error, unexpected ';'"


class FakeSby:
    """Stands in for oracle.sby.run_sby: answers with the next (rc,
    log_text, stdout) of its script and keeps every call. Its outcomes
    carry every SbyOutcome field, and the run folder holds the two text
    files the real run_sby writes there."""

    def __init__(self, script, sleep_s=0.0):
        self.script = list(script)
        self.calls = []
        self.sleep_s = sleep_s

    def __call__(self, name, sv_path, top_module, mode, depth, timeout_s,
                 workdir_root, engine="smtbmc yices", options=(),
                 script_extra=()):
        n = len(self.calls)
        self.calls.append(dict(
            name=name, sv_text=Path(sv_path).read_text(),
            top_module=top_module, mode=mode, depth=depth,
            timeout_s=timeout_s, engine=engine, options=tuple(options),
            script_extra=tuple(script_extra)))
        if self.sleep_s:
            time.sleep(self.sleep_s)
        rc, log_text, stdout = self.script[min(n, len(self.script) - 1)]
        rundir = Path(workdir_root) / f"{name}_{mode}_{n:08x}"
        rundir.mkdir(parents=True)
        (rundir / "sby_stdout.txt").write_text(stdout)
        (rundir / "sby_stderr.txt").write_text("")
        return SbyOutcome(rc=rc, duration_s=1.25, workdir=rundir / "job",
                          log_text=log_text, trace_paths=[], engine=engine,
                          log_path=None)


@pytest.fixture
def fake_sby(monkeypatch):
    def install(*script, sleep_s=0.0):
        fake = FakeSby(script, sleep_s=sleep_s)
        monkeypatch.setattr(pr, "run_sby", fake)
        monkeypatch.setattr(pr, "sby_available", lambda: True)
        return fake
    return install


def _row(id_, reading=None, verilog=V):
    metrics = {"state_bits": 3}
    if reading is not None:
        metrics["engine_alone"] = reading
    return {"id": id_, "verilog": verilog, "top_module": "top",
            "metrics": metrics}


def _write(path, rows):
    path.write_text("".join(json.dumps(r) + "\n" for r in rows))
    return path


def _read(path):
    return [json.loads(l) for l in Path(path).read_text().splitlines()]


def test_needs_reading_cases():
    assert pr.needs_reading({"metrics": {}})
    assert pr.needs_reading({})
    assert pr.needs_reading({"metrics": {"engine_alone": "not_tried"}})
    assert pr.needs_reading({"metrics": {"engine_alone": "error"}})
    assert not pr.needs_reading({"metrics": {"engine_alone": "timed_out"}})
    assert not pr.needs_reading({"metrics": {"engine_alone": "proved"}})


def test_engine_word_matches_old_mapping():
    assert [engine_word(rc) for rc in (0, 8, None, 2, 16)] == \
        ["proved", "timed_out", "timed_out", "error", "error"]
    # a run that does not say its rc is an error, never a time-out
    assert engine_word("missing") == "error"


def test_the_reading_is_the_checkers_second_opinion(fake_sby, tmp_path):
    fake = fake_sby((8, "", ""))
    r = pr.read_alone(V, "top", tmp_path)
    assert r == {"engine_alone": "timed_out", "rc": 8, "wall_s": 1.25,
                 "setundef": False}
    [call] = fake.calls
    assert call["sv_text"] == V          # the design as written, no facts
    assert (call["mode"], call["engine"], call["timeout_s"],
            call["top_module"]) == ("prove", PDR_ENGINE, 120, "top")
    assert call["script_extra"] == ()


@pytest.mark.parametrize("where", ["log_text", "sby_stdout.txt"])
def test_xz_error_retries_with_setundef(fake_sby, tmp_path, where):
    first = (16, XZ, "") if where == "log_text" else (16, "", XZ)
    fake = fake_sby(first, (0, "", ""))
    r = pr.read_alone(V, "top", tmp_path)
    assert r["engine_alone"] == "proved" and r["setundef"] is True
    assert r["rc"] == 0
    # techmap first: sby's own aig step makes the x bits in its techmap,
    # after the job's script, so setundef alone finds nothing (checked with
    # the real tools, 14 Dec 2026; see the last test)
    assert [c["script_extra"] for c in fake.calls] == \
        [(), ("techmap", "setundef -anyseq")]


def test_other_errors_stay_errors(fake_sby, tmp_path):
    fake = fake_sby((16, PARSE, PARSE))
    r = pr.read_alone(V, "top", tmp_path)
    assert r["engine_alone"] == "error" and r["setundef"] is False
    assert len(fake.calls) == 1


def test_a_setundef_rerun_that_fails_stays_an_error(fake_sby, tmp_path):
    fake = fake_sby((16, XZ, ""), (16, PARSE, ""))
    r = pr.read_alone(V, "top", tmp_path)
    assert (r["engine_alone"], r["setundef"], r["rc"]) == ("error", True, 16)
    assert len(fake.calls) == 2


def test_out_refuses_existing_file(fake_sby, tmp_path):
    fake = fake_sby((0, "", ""))
    corpus = _write(tmp_path / "corpus.jsonl", [_row("p0_000", "not_tried")])
    out = tmp_path / "out.jsonl"
    out.write_text("already here\n")
    assert pr.main(["--corpus", str(corpus), "--out", str(out),
                    "--log", str(tmp_path / "log.jsonl")]) == 2
    assert out.read_text() == "already here\n"
    assert fake.calls == []


def test_without_sby_nothing_is_run(monkeypatch, tmp_path, capsys):
    fake = FakeSby([(0, "", "")])
    monkeypatch.setattr(pr, "run_sby", fake)
    monkeypatch.setattr(pr, "sby_available", lambda: False)
    corpus = _write(tmp_path / "corpus.jsonl", [_row("p0_000", "not_tried")])
    out = tmp_path / "out.jsonl"
    assert pr.main(["--corpus", str(corpus), "--out", str(out)]) == 2
    assert "activate hwtools first, nothing was run" in capsys.readouterr().err
    assert not out.exists() and fake.calls == []


def test_rows_with_readings_copied_unchanged(fake_sby, tmp_path):
    fake = fake_sby((0, "", ""))
    kept = [_row("p0_000", "proved"), _row("p0_001", "timed_out")]
    kept[1]["extra"] = {"nested": [1, 2]}
    corpus = _write(tmp_path / "corpus.jsonl",
                    kept + [_row("p0_002", "not_tried")])
    out = tmp_path / "out.jsonl"
    assert pr.main(["--corpus", str(corpus), "--out", str(out),
                    "--log", str(tmp_path / "log.jsonl")]) == 0
    lines = out.read_text().splitlines()
    assert lines[:2] == [json.dumps(r) for r in kept]
    assert len(fake.calls) == 1


def test_filled_rows_say_how_they_were_filled(fake_sby, tmp_path):
    fake_sby((16, XZ, ""), (8, "", ""))
    corpus = _write(tmp_path / "corpus.jsonl", [_row("p0_000", "error")])
    out = tmp_path / "out.jsonl"
    assert pr.main(["--corpus", str(corpus), "--out", str(out),
                    "--log", str(tmp_path / "log.jsonl")]) == 0
    [row] = _read(out)
    assert row["metrics"]["engine_alone"] == "timed_out"
    filled = row["metrics"]["engine_alone_filled"]
    assert filled["timeout_s"] == 120 and filled["setundef"] is True
    assert filled["rc"] == 8 and filled["wall_s"] == 1.25
    assert len(filled["made"]) == 10 and filled["made"][4] == "-"
    assert row["metrics"]["state_bits"] == 3          # the rest is kept


def test_log_resume_skips_done_ids(fake_sby, tmp_path):
    fake = fake_sby((0, "", ""))
    rows = [_row("p0_000", "not_tried"), _row("p0_001", "not_tried")]
    corpus = _write(tmp_path / "corpus.jsonl", rows)
    log = tmp_path / "log.jsonl"
    done = {"id": "p0_000", "key": key_of(V), "engine_alone": "timed_out",
            "rc": 8, "wall_s": 120.4, "setundef": False, "timeout_s": 120,
            "made": "2026-12-15"}
    log.write_text(json.dumps(done) + "\n")
    out = tmp_path / "out.jsonl"
    assert pr.main(["--corpus", str(corpus), "--out", str(out),
                    "--log", str(log)]) == 0
    assert len(fake.calls) == 1                       # p0_001 only
    first, second = _read(out)
    # the finished reading is taken from the log, not read again
    assert first["metrics"]["engine_alone"] == "timed_out"
    assert first["metrics"]["engine_alone_filled"]["made"] == "2026-12-15"
    assert second["metrics"]["engine_alone"] == "proved"
    # the log was appended to, never rewritten
    logged = _read(log)
    assert logged[0] == done
    assert [l["id"] for l in logged] == ["p0_000", "p0_001"]


def test_a_cut_off_last_log_line_is_skipped_and_kept_apart(fake_sby, tmp_path,
                                                           capsys):
    """A run killed while writing leaves half a line at the end of the log.
    The rerun says so, skips it, reads that design again, and starts its
    own lines on a fresh line, so the half line never swallows one."""
    fake = fake_sby((0, "", ""))
    rows = [_row("p0_000", "not_tried"), _row("p0_001", "not_tried")]
    corpus = _write(tmp_path / "corpus.jsonl", rows)
    log = tmp_path / "log.jsonl"
    done = {"id": "p0_000", "key": key_of(V), "engine_alone": "timed_out",
            "rc": 8, "wall_s": 120.4, "setundef": False, "timeout_s": 120,
            "made": "2026-12-15"}
    half = json.dumps({"id": "p0_001", "key": key_of(V),
                       "engine_alone": "proved"})[:30]
    log.write_text(json.dumps(done) + "\n" + half)
    out = tmp_path / "out.jsonl"
    assert pr.main(["--corpus", str(corpus), "--out", str(out),
                    "--log", str(log)]) == 0
    assert len(fake.calls) == 1                       # p0_001 again
    lines = log.read_text().splitlines()
    assert lines[:2] == [json.dumps(done), half]      # nothing rewritten
    assert json.loads(lines[2])["id"] == "p0_001"
    assert len(lines) == 3 and log.read_text().endswith("\n")
    assert "1 line(s) could not be read" in capsys.readouterr().out


def test_a_log_line_for_another_design_is_not_reused(fake_sby, tmp_path):
    fake = fake_sby((0, "", ""))
    corpus = _write(tmp_path / "corpus.jsonl", [_row("p0_000", "not_tried")])
    log = tmp_path / "log.jsonl"
    log.write_text(json.dumps({"id": "p0_000", "key": "0123456789ab",
                               "engine_alone": "timed_out", "rc": 8,
                               "wall_s": 1.0, "setundef": False,
                               "timeout_s": 120, "made": "2026-12-15"}) + "\n")
    out = tmp_path / "out.jsonl"
    assert pr.main(["--corpus", str(corpus), "--out", str(out),
                    "--log", str(log)]) == 0
    assert len(fake.calls) == 1
    assert _read(out)[0]["metrics"]["engine_alone"] == "proved"


def test_rows_without_an_id_go_by_their_key(fake_sby, tmp_path):
    fake_sby((0, "", ""))
    row = _row("x", "not_tried")
    del row["id"]
    corpus = _write(tmp_path / "corpus.jsonl", [row])
    log = tmp_path / "log.jsonl"
    out = tmp_path / "out.jsonl"
    assert pr.main(["--corpus", str(corpus), "--out", str(out),
                    "--log", str(log)]) == 0
    assert _read(log)[0]["id"] == key_of(V)
    assert "id" not in _read(out)[0]


def test_ids_file_limits_the_readings(fake_sby, tmp_path):
    fake = fake_sby((0, "", ""))
    rows = [_row("p0_000", "not_tried"), _row("p0_001", "not_tried")]
    corpus = _write(tmp_path / "corpus.jsonl", rows)
    ids = tmp_path / "ids.txt"
    ids.write_text("# chosen\np0_001\n\n")
    out = tmp_path / "out.jsonl"
    assert pr.main(["--corpus", str(corpus), "--out", str(out),
                    "--log", str(tmp_path / "log.jsonl"),
                    "--ids-file", str(ids)]) == 0
    assert len(fake.calls) == 1
    first, second = out.read_text().splitlines()
    assert first == json.dumps(rows[0])
    assert json.loads(second)["metrics"]["engine_alone"] == "proved"


def test_the_end_report_gives_before_and_after_counts(fake_sby, tmp_path,
                                                      capsys):
    fake_sby((8, "", ""))
    rows = [_row("p0_000", "proved"), _row("p0_001", "not_tried"),
            _row("p0_002", None)]
    corpus = _write(tmp_path / "corpus.jsonl", rows)
    assert pr.main(["--corpus", str(corpus), "--out",
                    str(tmp_path / "out.jsonl"),
                    "--log", str(tmp_path / "log.jsonl")]) == 0
    text = capsys.readouterr().out
    assert "before: proved 1, timed_out 0, unmeasured 2" in text
    assert "after: proved 1, timed_out 2, unmeasured 0" in text


def test_workers_read_at_once(fake_sby, tmp_path):
    fake_sby((0, "", ""), sleep_s=0.2)
    rows = [_row(f"p0_{i:03d}", "not_tried") for i in range(6)]
    t0 = time.monotonic()
    filled = pr.fill(rows, tmp_path / "proofs", 6, tmp_path / "log.jsonl")
    assert time.monotonic() - t0 < 0.6
    assert [r["metrics"]["engine_alone"] for r in filled] == ["proved"] * 6


# --- the real tools (run after hwtools) ---

# p0_003's pattern, made small: a 64-bit index into a 4-bit vector. abc
# refuses it ("Design contains 'x' or 'z' bits"), with or without setundef
# alone; the property is true.
X_DESIGN = """module top(input clk, input [63:0] idx, input [3:0] a);
    reg [3:0] en = 4'd0;
    reg hit = 1'b0;
    reg [2:0] cnt = 3'd0;
    wire slot = (idx < 64'd4) && en[idx];
    always @(posedge clk) begin
        en <= a;
        hit <= slot;
        cnt <= (cnt == 3'd5) ? 3'd0 : cnt + 3'd1;
    end
    always @(posedge clk) assert (cnt <= 3'd5 || hit);
endmodule
"""


@pytest.mark.skipif(not sby_available(),
                    reason="sby not on PATH - activate hwtools first")
def test_an_undefined_constant_gets_a_reading(tmp_path):
    r = pr.read_alone(X_DESIGN, "top", tmp_path)
    assert r["setundef"] is True, r          # the first run was refused
    assert r["engine_alone"] == "proved", r


# The same pattern with an asynchronous reset, as many pilot designs have:
# the retry lowers the design (techmap) before sby's own steps for such a
# reset. A true property must still be proved, and a false one must still
# fail (rc 2, "error": never counted as proved or as hard).
X_ASYNC = """module top(input clk, input rst, input [63:0] idx, input [3:0] a);
    reg [3:0] en = 4'd0;
    reg hit = 1'b0;
    reg [2:0] cnt = 3'd0;
    wire slot = (idx < 64'd4) && en[idx];
    always @(posedge clk or posedge rst) begin
        if (rst) begin
            en <= 4'd0;
            hit <= 1'b0;
            cnt <= 3'd0;
        end else begin
            en <= a;
            hit <= slot;
            cnt <= (cnt == 3'd5) ? 3'd0 : cnt + 3'd1;
        end
    end
    always @(posedge clk) assert (cnt <= LIMIT || hit);
endmodule
"""


@pytest.mark.skipif(not sby_available(),
                    reason="sby not on PATH - activate hwtools first")
@pytest.mark.parametrize("limit, word, rc", [("3'd5", "proved", 0),
                                             ("3'd4", "error", 2)])
def test_an_asynchronous_reset_design_with_undefined_bits(tmp_path, limit,
                                                          word, rc):
    r = pr.read_alone(X_ASYNC.replace("LIMIT", limit), "top", tmp_path)
    assert r["setundef"] is True, r          # the first run was refused
    assert (r["engine_alone"], r["rc"]) == (word, rc), r
