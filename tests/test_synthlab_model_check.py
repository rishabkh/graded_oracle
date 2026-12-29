"""The weekly model test (synthlab/done/model_check.sh): our current model
tries 50 random HARD designs once, on Cannon (29 Dec 2026)."""
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
DONE = ROOT / "synthlab" / "done"
sys.path.insert(0, str(DONE))
import model_check                                               # noqa: E402


def sh(cwd, *cmd):
    return subprocess.run(cmd, cwd=cwd, check=True, capture_output=True,
                          text=True).stdout


def claim(root, i, hard=True, by="initiator"):
    folder = root / "synthlab" / "evidence" / i
    folder.mkdir(parents=True)
    row = {"id": i, "verilog": f"module {i} (input clk); endmodule",
           "top_module": i, "invariants": ["a == b"]}
    given = json.dumps({"row": row, "record": {}, "parents": []})
    (folder / "given.json").write_text(given)
    (folder / "design.sv").write_text(row["verilog"])
    (folder / "summary.json").write_text(json.dumps(
        {"id": i, "hard": hard, "made_by": {"by": by},
         "design_sha256": model_check.sha(row["verilog"])}))
    (folder / "proven_with_its_facts.log").write_text(
        "$ sby -f job.sby\n[options]\nmode prove\ntimeout 120\n")


@pytest.fixture
def cannon(tmp_path):
    """GitHub with a synthlab-sprint branch that holds evidence, and a copy
    of the repo on Cannon that stays on main."""
    github, lab, here = (tmp_path / n for n in ("github", "lab", "cannon"))
    sh(tmp_path, "git", "init", "-q", "--bare", "-b", "main", str(github))
    sh(tmp_path, "git", "clone", "-q", str(github), str(lab))
    for k, v in (("user.name", "t"), ("user.email", "t@t")):
        sh(lab, "git", "config", k, v)
    for name in ("synthlab/done/model_check.py", "synthlab/done/model_check.sh",
                 "training/our_models.sh"):
        (lab / name).parent.mkdir(parents=True, exist_ok=True)
        shutil.copy(ROOT / name, lab / name)
    sh(lab, "git", "add", "."), sh(lab, "git", "commit", "-qm", "main")
    sh(lab, "git", "push", "-q", "origin", "main")
    sh(tmp_path, "git", "clone", "-q", str(github), str(here))
    sh(lab, "git", "checkout", "-qb", "synthlab-sprint")
    for n in range(60):
        claim(lab, f"d{n}", by="extender" if n % 3 == 0 else "initiator")
    claim(lab, "gone", hard=False)
    sh(lab, "git", "add", "."), sh(lab, "git", "commit", "-qm", "designs")
    sh(lab, "git", "push", "-q", "origin", "synthlab-sprint")
    return here


def test_it_picks_50_hard_designs_from_the_sprints_branch(cannon):
    folder = model_check.pick(cannon, "week_one")
    rows = [json.loads(l) for l in open(folder / "designs.jsonl")]
    ids = (folder / "ids.txt").read_text().split()
    assert len(rows) == len(set(ids)) == 50
    assert [r["id"] for r in rows] == ids and "gone" not in ids
    # Cannon's own copy of the repo stays as it was
    assert sh(cannon, "git", "branch", "--show-current").strip() == "main"
    assert not (cannon / "synthlab" / "evidence").exists()


def test_two_weeks_do_not_pick_the_same_designs(cannon):
    a, b = (model_check.pick(cannon, n) for n in ("one", "two"))
    assert (a / "ids.txt").read_text() != (b / "ids.txt").read_text()


def test_all_of_them_when_there_are_fewer(cannon):
    folder = model_check.pick(cannon, "week_one", n=100)
    assert len((folder / "ids.txt").read_text().split()) == 60


def test_a_design_that_is_not_the_one_checked_is_refused(cannon, tmp_path):
    lab = tmp_path / "lab"
    p = lab / "synthlab" / "evidence" / "d0" / "given.json"
    p.write_text(p.read_text().replace("endmodule", "wire w; endmodule"))
    sh(lab, "git", "commit", "-qam", "changed")
    sh(lab, "git", "push", "-q", "origin", "synthlab-sprint")
    with pytest.raises(SystemExit, match="d0"):
        model_check.pick(cannon, "week_one", n=100)


def test_no_hard_design_yet_says_so(cannon, tmp_path):
    lab = tmp_path / "lab"
    sh(lab, "git", "rm", "-rq", "synthlab/evidence")
    sh(lab, "git", "commit", "-qm", "none")
    sh(lab, "git", "push", "-q", "origin", "synthlab-sprint")
    with pytest.raises(SystemExit, match="no HARD design"):
        model_check.pick(cannon, "week_one")


def test_the_right_answer_always_has_time(cannon):
    """model_tries.py gives an answer 3 times what the rehearsal took: the
    limit our own facts were proven within stands in for it."""
    sys.path.insert(0, str(ROOT / "initiator"))
    from model_tries import time_limits
    folder = model_check.pick(cannon, "week_one")
    rows = {r["id"]: r for r in map(json.loads, open(folder / "designs.jsonl"))}
    times = [json.loads(l) for l in open(folder / "times.jsonl")]
    limits = time_limits(times, rows, 300)
    assert set(limits) == set(rows) and set(limits.values()) == {360}


def tries(folder, **tiers):
    ids = (folder / "ids.txt").read_text().split()
    with open(folder / "tries.jsonl", "w") as f:
        for i in ids:
            tier = tiers.get(i, "NOT_INDUCTIVE")
            if tier:
                f.write(json.dumps(
                    {"id": i, "try": 0, "tier": tier,
                     "solved": tier == "PROVEN",
                     "malformed": tier == "MALFORMED"}) + "\n")
    return ids


def test_it_reports_how_many_the_model_fails(cannon):
    folder = model_check.pick(cannon, "week_one", n=60)
    tries(folder, d0="PROVEN", d1="PROVEN", d3="MALFORMED", d4="TIMEOUT")
    said = model_check.report(folder)
    assert "The model failed 58 of 60 HARD designs (97%)" in said
    assert "solved 2" in said
    assert "initiator: failed 39 of 40" in said
    assert "extender: failed 19 of 20" in said
    assert "ran out of time on 1" in said and "could not be read: 1" in said


def test_a_test_that_is_not_over_gives_no_number(cannon):
    folder = model_check.pick(cannon, "week_one", n=60)
    assert "has not started" in model_check.report(folder)
    tries(folder, d5=None, d6=None)
    said = model_check.report(folder)
    assert "58 of 60 tried so far" in said and "%" not in said


# --- the script he runs ----------------------------------------------------

def run(cannon, tmp_path, *args, jobs=""):
    stubs = tmp_path / "stubs"
    stubs.mkdir(exist_ok=True)
    (stubs / "sbatch").write_text(
        f'#!/bin/sh\necho "$PWD: $@" >> "{tmp_path}/sbatch.txt"\n'
        'echo "Submitted batch job 77"\n')
    (stubs / "squeue").write_text(f'#!/bin/sh\necho "{jobs}"\n')
    home = tmp_path / "home"
    (home / "envs" / "vllm" / "bin").mkdir(parents=True, exist_ok=True)
    python = home / "envs" / "vllm" / "bin" / "python"
    if not python.exists():
        python.symlink_to(sys.executable)
    for s in stubs.iterdir():
        s.chmod(0o755)
    models = tmp_path / "models"
    current = subprocess.run(
        ["bash", "-c", f'OUR_MODELS={models}; . training/our_models.sh; '
         'echo "$CURRENT_MODEL"'], cwd=cannon, capture_output=True,
        text=True).stdout.strip()
    Path(current).mkdir(parents=True, exist_ok=True)
    r = subprocess.run(
        ["bash", str(cannon / "synthlab/done/model_check.sh"), *args],
        capture_output=True, text=True, cwd=tmp_path,
        env={"PATH": f"{stubs}:{os.environ['PATH']}", "HOME": str(home),
             "USER": "tester", "OUR_MODELS": str(models)})
    sent = tmp_path / "sbatch.txt"
    return r, sent.read_text().splitlines() if sent.exists() else [], current


def test_one_command_picks_the_designs_and_sends_the_job(cannon, tmp_path):
    r, sent, model = run(cannon, tmp_path)
    assert r.returncode == 0, r.stdout + r.stderr
    assert len(sent) == 1
    assert "training/serve_and_judge_tries.sbatch" in sent[0]
    assert f"MODEL={model}," in sent[0] and "TRIES=1," in sent[0]
    assert "--partition=seas_gpu,gpu,gpu_requeue" in sent[0]
    assert "--gres=gpu:nvidia_a100-sxm4-80gb:2" in sent[0]
    folder = next((cannon / "runs" / "model_check").iterdir())
    for name in ("CORPUS", "IDS", "TIMES"):
        path = sent[0].split(f"{name}=")[1].split(",")[0].split()[0]
        assert (cannon / path).is_file(), name
    assert (folder / "job").read_text().strip() == "77"
    assert "50 HARD designs" in r.stdout and "model_check.sh" in r.stdout


def test_running_it_again_does_not_send_a_second_job(cannon, tmp_path):
    run(cannon, tmp_path)
    r, sent, _ = run(cannon, tmp_path, jobs="PENDING")
    assert r.returncode == 0 and len(sent) == 1
    assert "job 77 is PENDING" in r.stdout


def test_a_job_that_ended_early_goes_on_with_the_same_designs(cannon, tmp_path):
    run(cannon, tmp_path)
    folder = next((cannon / "runs" / "model_check").iterdir())
    first = (folder / "ids.txt").read_text().split()[0]
    tries(folder, **{first: None})
    r, sent, _ = run(cannon, tmp_path)
    assert len(sent) == 2 and sent[0] == sent[1]
    assert len(list((cannon / "runs" / "model_check").iterdir())) == 1


def test_running_it_after_the_job_shows_the_answer(cannon, tmp_path):
    run(cannon, tmp_path)
    folder = next((cannon / "runs" / "model_check").iterdir())
    tries(folder)
    r, sent, _ = run(cannon, tmp_path)
    assert "The model failed 50 of 50 HARD designs (100%)" in r.stdout
    assert len(sent) == 1
    # a new test is asked for by name
    r, sent, _ = run(cannon, tmp_path, "new")
    assert len(sent) == 2
    assert len(list((cannon / "runs" / "model_check").iterdir())) == 2


def test_no_model_there_sends_nothing(cannon, tmp_path):
    (tmp_path / "models").mkdir()
    r, sent, model = run(cannon, tmp_path)
    Path(model).rmdir()
    (tmp_path / "sbatch.txt").unlink()
    shutil.rmtree(cannon / "runs")
    r = subprocess.run(
        ["bash", str(cannon / "synthlab/done/model_check.sh")],
        capture_output=True, text=True,
        env={"PATH": f"{tmp_path / 'stubs'}:{os.environ['PATH']}",
             "HOME": str(tmp_path / "home"), "USER": "tester",
             "OUR_MODELS": str(tmp_path / "models")})
    assert r.returncode != 0 and "no model" in r.stderr
    assert not (tmp_path / "sbatch.txt").exists()
