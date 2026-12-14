"""Extra [script] lines in a proof job (14 Dec 2026 plan, task A1).

abc refuses a design whose bits can be undefined ("Design contains 'x' or
'z' bits. Use 'setundef'"); the prover reading tool reruns such a design
with "setundef -anyseq" right after "prep". With no extra lines the job
text must stay exactly what it was.
"""
import subprocess

from oracle.sby import make_sby_text, run_sby

# today's text for this call, written out by hand from make_sby_text
EXPECTED_TODAY = (
    "[options]\n"
    "mode prove\n"
    "depth 20\n"
    "timeout 120\n"
    "\n"
    "[engines]\n"
    "smtbmc yices\n"
    "\n"
    "[script]\n"
    "read -formal d.sv\n"
    "prep -top top\n"
    "\n"
    "[files]\n"
    "d.sv\n"
)


def _script_lines(text):
    return text.split("[script]\n")[1].split("\n\n")[0].splitlines()


def test_default_text_unchanged():
    assert make_sby_text("d.sv", "top", "prove", 20, 120) == EXPECTED_TODAY
    assert make_sby_text("d.sv", "top", "prove", 20, 120,
                         script_extra=()) == EXPECTED_TODAY


def test_extra_lines_follow_prep():
    text = make_sby_text("d.sv", "top", "prove", 20, 120, engine="abc pdr",
                         script_extra=("setundef -anyseq",))
    assert _script_lines(text) == [
        "read -formal d.sv", "prep -top top", "setundef -anyseq"]


def test_run_sby_writes_the_extra_lines_into_the_job(monkeypatch, tmp_path):
    monkeypatch.setattr(
        "oracle.sby.subprocess.run",
        lambda *a, **k: subprocess.CompletedProcess(args=a, returncode=0,
                                                    stdout="", stderr=""))
    sv = tmp_path / "d.sv"
    sv.write_text("module top; endmodule\n")
    out = run_sby("d", sv, "top", "prove", 20, 120, tmp_path / "runs",
                  engine="abc pdr", script_extra=("setundef -anyseq",))
    job = (out.workdir.parent / "job.sby").read_text()
    assert _script_lines(job) == [
        "read -formal d.sv", "prep -top top", "setundef -anyseq"]
