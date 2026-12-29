"""The judge's tries in one cluster job: serve the judge, check its answers
on the cluster, stop the server (18 Dec 2026).

On 18 Dec the judge's server sat in the cluster's line while he waited at
the laptop: the laptop did the checks, so the run needed him there when
the server started. Rishab: jobs that run on their own may wait as long
as they like; the ones that need him should not ("do that, fix it"). This
job does the whole run on the cluster, like serve_and_score.sbatch:
  - the server starts exactly as serve.sbatch starts it, on its own port;
  - every input is checked before the model loads, and so is the tool
    bundle;
  - while the model loads, the cluster's checker replays 40 designs the
    laptop judged; any difference stops the job before the judge is asked
    anything (the cluster's checker had never been run, 18 Dec);
  - then the tries, with the laptop's time limits and the judge's path
    named, using every core but 4 for checks;
  - the server stops however the job ends."""
import re
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
TRAINING = ROOT / "training"
JOB = TRAINING / "serve_and_judge_tries.sbatch"
TEXT = JOB.read_text() if JOB.exists() else ""
SERVE = (TRAINING / "serve.sbatch").read_text()
# what the shell runs, without the notes
CODE = "\n".join(l for l in TEXT.splitlines() if not l.lstrip().startswith("#"))
SCRATCH = "/n/netscratch/amin_lab/Lab/tester/hardware-formal-disco"


def sbatch(text, key):
    m = re.search(rf"^#SBATCH --{key}=(\S+)", text, re.M)
    return m.group(1) if m else None


def vllm_args(text):
    """Everything after `vllm serve`, up to any redirection or `&`."""
    line = next(l for l in text.replace("\\\n", " ").splitlines()
                if "vllm serve" in l and not l.lstrip().startswith("#"))
    out = []
    for tok in line.split("vllm serve", 1)[1].split():
        if tok in ("&", "2>&1") or tok.startswith(">"):
            break
        out.append(tok)
    return out


def without_port(args):
    i = args.index("--port")
    return args[:i] + args[i + 2:]


# --- the job run for real, with the cluster's programs replaced ---

STUBS = {"module": "", "nvidia-smi": "", "nvcc": "", "curl": "",
         "vllm": 'echo "$@" >> "$VLLM_CALLS"; exec sleep 30'}
# the environment's python: records each call, and the url the tries use;
# the checker replay fails when CALIBRATION_DIFFERS is set
PY = """#!/bin/sh
echo "$@" >> "$CALLS"
case "$2" in
  initiator/model_tries.py) echo "$QWEN_BASE_URL" > "$TRIES_URL" ;;
  initiator/checker_calibrate.py) [ -n "$CALIBRATION_DIFFERS" ] && exit 1 ;;
esac
exit 0
"""


def run_job(tmp_path, tools=True, **env):
    home = tmp_path / "home"
    (home / "graded_oracle" / "training").mkdir(parents=True)
    (home / "graded_oracle" / "training" / "our_models.sh").write_text(
        (TRAINING / "our_models.sh").read_text())
    venv = home / "envs" / "vllm" / "bin"
    venv.mkdir(parents=True)
    (venv / "activate").write_text("")
    (venv / "python").write_text(PY)
    (venv / "python").chmod(0o755)
    if tools:
        (home / "oss-cad-suite").mkdir()
        (home / "oss-cad-suite" / "environment").write_text("")
    stubs = tmp_path / "stubs"
    stubs.mkdir()
    for name, body in STUBS.items():
        (stubs / name).write_text(f"#!/bin/sh\n{body}\n")
        (stubs / name).chmod(0o755)
    inputs = {}
    for name in ("CORPUS", "IDS", "TIMES"):
        inputs[name] = tmp_path / f"{name.lower()}.txt"
        inputs[name].write_text("x\n")
    files = {k: str(v) for k, v in inputs.items()}
    files.update(OUT="extender/logs/tries.jsonl",
                 SUMMARY="extender/logs/tries_summary.jsonl",
                 MODEL="/n/netscratch/lab/judge/merged")
    calls, vllm_calls = tmp_path / "calls.txt", tmp_path / "vllm_calls.txt"
    calls.write_text("")
    vllm_calls.write_text("")
    r = subprocess.run(
        ["bash", str(JOB)], capture_output=True, text=True, timeout=60,
        env={"PATH": f"{stubs}:/usr/bin:/bin", "HOME": str(home),
             "USER": "tester", "SLURM_JOB_ID": "3490400",
             "SLURM_CPUS_PER_TASK": "32", "CALLS": str(calls),
             "VLLM_CALLS": str(vllm_calls),
             "TRIES_URL": str(tmp_path / "tries_url.txt"),
             **files, **env})
    return r, calls.read_text().splitlines(), vllm_calls.read_text()


def test_it_asks_for_two_gpus_and_the_cores_its_checks_use():
    assert sbatch(TEXT, "account") == "amin_lab"
    assert sbatch(TEXT, "gres") == "gpu:2"
    assert sbatch(TEXT, "nodes") == "1" and sbatch(TEXT, "ntasks") == "1"
    assert sbatch(TEXT, "cpus-per-task") == "32"
    assert sbatch(TEXT, "mem") == "192G"
    assert sbatch(TEXT, "time") == "12:00:00"
    assert sbatch(TEXT, "output") == "runs/judge_tries_%j.out"


def test_the_shell_reads_it_without_error():
    done = subprocess.run(["bash", "-n", str(JOB)], capture_output=True,
                          text=True)
    assert done.returncode == 0, done.stderr


def test_the_server_starts_with_exactly_the_settings_of_serve_sbatch():
    assert without_port(vllm_args(TEXT)) == without_port(vllm_args(SERVE))
    assert '--port "$PORT"' in CODE
    exports = [{l.strip() for l in t.splitlines()
                if l.strip().startswith("export ")} for t in (SERVE, CODE)]
    assert exports[0] <= exports[1]


def test_every_input_is_named_and_none_has_a_default():
    for name in ("MODEL", "CORPUS", "IDS", "TIMES", "OUT", "SUMMARY"):
        assert f'"${{{name}:?' in CODE, name


def test_a_missing_input_stops_the_job_before_the_model_loads(tmp_path):
    r, calls, vllm = run_job(tmp_path, IDS=str(tmp_path / "nowhere.txt"))
    assert r.returncode != 0
    assert "nowhere.txt" in r.stdout + r.stderr
    assert vllm == "" and calls == []


def test_no_tool_bundle_stops_the_job_before_the_model_loads(tmp_path):
    r, calls, vllm = run_job(tmp_path, tools=False)
    assert r.returncode != 0
    assert "training/README.md" in r.stdout + r.stderr
    assert vllm == "" and calls == []


def test_it_uses_the_environments_own_python_not_the_bundles():
    # the tool bundle puts its own python3 first on the path, and that one
    # has none of the packages (make_designs.sbatch, 10 Nov 2026)
    assert 'PY="$HOME/envs/vllm/bin/python"' in CODE
    assert not re.search(r"^\s*python3?\s", CODE, re.M)


def test_the_bundle_is_loaded_after_the_server_starts():
    # the server keeps the environment serve.sbatch gives it
    assert CODE.index("vllm serve") < CODE.index('source "$TOOLS/environment"')


def test_the_tries_run_after_the_replay_with_the_judge_and_the_limits(
        tmp_path):
    r, calls, vllm = run_job(tmp_path)
    assert r.returncode == 0, r.stdout + r.stderr
    assert "/n/netscratch/lab/judge/merged" in vllm
    assert calls[0] == "-u initiator/checker_calibrate.py --slots 28"
    corpus, ids, times = (str(tmp_path / f"{n}.txt")
                          for n in ("corpus", "ids", "times"))
    assert calls[1:] == [
        f"-u initiator/model_tries.py --corpus {corpus} --ids-file {ids} "
        f"--tries 8 --workers 28 --expect-model /n/netscratch/lab/judge/merged "
        f"--time-limits-from {times} --out extender/logs/tries.jsonl "
        f"--summary extender/logs/tries_summary.jsonl "
        f"--workdir {SCRATCH}/judge_tries_proofs/tries"]
    port = re.search(r"server ready on port (\d+)", r.stdout).group(1)
    assert port != "8000"
    assert (tmp_path / "tries_url.txt").read_text().strip() == \
        f"http://localhost:{port}/v1"


def test_a_checker_that_judges_differently_stops_the_job(tmp_path):
    r, calls, _ = run_job(tmp_path, CALIBRATION_DIFFERS="1")
    assert r.returncode != 0
    assert [c.split()[1] for c in calls] == ["initiator/checker_calibrate.py"]
    assert "nothing was asked" in r.stdout + r.stderr


def test_tries_can_be_set_on_the_sbatch_line(tmp_path):
    r, calls, _ = run_job(tmp_path, TRIES="3")
    assert r.returncode == 0, r.stdout + r.stderr
    assert "--tries 3 " in calls[1]


def test_the_server_is_stopped_however_the_job_ends():
    assert re.search(r"trap .*kill .*EXIT", CODE)
