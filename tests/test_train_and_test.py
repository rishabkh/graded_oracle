"""One command on Cannon trains a model twice on a file and runs both
through the benchmark (31 Dec 2026). The login node's programs (sbatch,
squeue) are stubs here; nothing reaches a cluster."""
import json
import os
import subprocess
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
SET = "extender/sft_train_my_set.jsonl"


@pytest.fixture
def cannon(tmp_path):
    """~/graded_oracle on a login node, with the untrained model in place."""
    home, repo = tmp_path / "home", tmp_path / "home" / "graded_oracle"
    for name in ("training/train_and_test.sh", "training/train_and_test.py"):
        (repo / name).parent.mkdir(parents=True, exist_ok=True)
        (repo / name).write_text((ROOT / name).read_text())
    (repo / "extender").mkdir()
    (repo / SET).write_text("{}\n")
    stubs = tmp_path / "stubs"
    stubs.mkdir()
    (stubs / "sbatch").write_text(
        f'#!/bin/sh\necho "$@" >> "{tmp_path}/sent"\n'
        f'echo "$(( 100 + $(wc -l < "{tmp_path}/sent") ))"\n')
    (stubs / "squeue").write_text(
        f'#!/bin/sh\nfor a; do last=$a; done\n[ -f "{tmp_path}/queue" ] '
        f'&& cat "{tmp_path}/queue"\nexit 0\n')
    for s in stubs.iterdir():
        s.chmod(0o755)
    python = home / "envs" / "vllm" / "bin" / "python"
    python.parent.mkdir(parents=True)
    python.symlink_to(sys.executable)
    snap = tmp_path / "scratch/models/hub/models--Qwen--Qwen2.5-Coder-32B-Instruct/snapshots/abc"
    snap.mkdir(parents=True)
    (snap / "model.safetensors.index.json").write_text(json.dumps(
        {"weight_map": {"a": "model-1.safetensors", "b": "model-2.safetensors"}}))
    for f in ("model-1.safetensors", "model-2.safetensors", "config.json",
              "tokenizer.json", "tokenizer_config.json"):
        (snap / f).write_text("x")

    def run(*args):
        r = subprocess.run(
            ["bash", str(repo / "training/train_and_test.sh"), *args],
            capture_output=True, text=True, cwd=tmp_path,
            env={"PATH": f"{stubs}:{os.environ['PATH']}", "HOME": str(home),
                 "USER": "tester", "SCRATCH_RUNS": str(tmp_path / "scratch")})
        sent = tmp_path / "sent"
        return r, sent.read_text().splitlines() if sent.exists() else []
    run.repo, run.tmp, run.snap = repo, tmp_path, snap
    return run


def finished_model(cannon, seed, how="pair"):
    out = cannon.tmp / f"scratch/runs/my_set_counting_each_{how}_seed{seed}"
    (out / "merged").mkdir(parents=True)
    (out / "run.json").write_text("{}")
    return out


def score_log(cannon, job, passes, done=True):
    (cannon.repo / "runs").mkdir(exist_ok=True)
    (cannon.repo / "runs" / f"score_{job}.out").write_text(
        "serving /x on node\n" + "".join(
            f"=== pass {n} of 3 ===\n[0] f  PROVEN\n\nsolved {h}/31 (9%)\n"
            f"\nsolved {e}/78 (9%)\n" for n, (h, e) in enumerate(passes, 1))
        + ("done: 3 pass(es) of hard main_experiment scored; stopping\n"
           "questions this job's model answered: 327\n" if done else ""))


def test_it_sends_two_trainings_and_a_test_that_waits_for_each(cannon):
    r, sent = cannon(SET)
    assert r.returncode == 0, r.stdout + r.stderr
    train, score = (sent[0], sent[2]), (sent[1], sent[3])
    assert len(sent) == 4
    for seed, (t, s) in enumerate(zip(train, score)):
        out = f"{cannon.tmp}/scratch/runs/my_set_counting_each_pair_seed{seed}"
        assert t.endswith("training/train32b.sbatch")
        assert "MODEL=Qwen/Qwen2.5-Coder-32B-Instruct," in t
        assert f"PAIRS={SET}," in t and f"OUT={out}," in t
        assert f"SEED={seed}," in t and "COUNT_EACH=pair" in t
        assert "--partition=seas_gpu,gpu,gpu_requeue " in t
        assert "--requeue" in t
        assert s.endswith("training/serve_and_score.sbatch")
        assert f"MODEL={out}/merged," in s and "PASSES=3" in s
        # a test that is started over would answer twice
        assert "--partition=seas_gpu,gpu " in s and "--requeue" not in s
        assert f"--dependency=afterok:{101 + 2 * seed} " in s
        assert "--kill-on-invalid-dep=yes" in s
        for line in (t, s):
            assert "--gres=gpu:nvidia_a100-sxm4-80gb:2" in line
    assert "again" in r.stdout


def test_counting_each_word_is_a_model_of_its_own(cannon):
    cannon(SET)
    r, sent = cannon(SET, "word")
    assert len(sent) == 8 and "COUNT_EACH=word" in sent[4]
    assert "counting_each_word_seed0" in sent[4]
    r, _ = cannon(SET, "each")
    assert r.returncode != 0 and "word or pair" in r.stderr


def test_running_it_again_sends_nothing_while_the_jobs_wait_or_run(cannon):
    cannon(SET)
    (cannon.tmp / "queue").write_text("PENDING\n")
    r, sent = cannon(SET)
    assert len(sent) == 4 and r.returncode == 0
    assert "PENDING" in r.stdout


def test_a_training_that_ended_without_a_model_is_sent_again(cannon):
    cannon(SET)
    finished_model(cannon, 1)
    score_log(cannon, 104, [(4, 13)] * 3)
    r, sent = cannon(SET)
    assert len(sent) == 6
    assert "SEED=0," in sent[4] and "afterok:105" in sent[5]


def test_a_test_that_stopped_early_is_sent_again_without_training(cannon):
    cannon(SET)
    finished_model(cannon, 0), finished_model(cannon, 1)
    score_log(cannon, 102, [(4, 13)], done=False)
    score_log(cannon, 104, [(4, 13)] * 3)
    r, sent = cannon(SET)
    assert len(sent) == 5
    assert sent[4].endswith("serve_and_score.sbatch")
    assert "--dependency" not in sent[4] and "seed0/merged" in sent[4]


def test_the_result_is_shown_beside_the_best_sets(cannon):
    cannon(SET)
    a, b = finished_model(cannon, 0), finished_model(cannon, 1)
    score_log(cannon, 102, [(4, 13), (5, 14), (6, 15)])
    score_log(cannon, 104, [(3, 10), (3, 11), (3, 12)])
    r, sent = cannon(SET)
    assert len(sent) == 4 and r.returncode == 0, r.stderr
    assert "seed 0: hard 5.00 (4, 5, 6), easy 14.00 (13, 14, 15)" in r.stdout
    assert "seed 1: hard 3.00 (3, 3, 3), easy 11.00 (10, 11, 12)" in r.stdout
    assert "both: hard 4.00, easy 12.50" in r.stdout
    assert "4.11" in r.stdout and "13.56" in r.stdout
    # scratch is emptied after 60 days
    assert "holylabs" in r.stdout and str(a) in r.stdout and str(b) in r.stdout


def test_a_model_that_did_not_get_all_its_own_questions_gives_no_result(cannon):
    cannon(SET)
    finished_model(cannon, 0), finished_model(cannon, 1)
    score_log(cannon, 102, [(4, 13)] * 3)
    score_log(cannon, 104, [(4, 13)] * 3)
    log = cannon.repo / "runs" / "score_104.out"
    log.write_text(log.read_text().replace("327", "300"))
    r, _ = cannon(SET)
    assert "300 of 327" in r.stdout and "both:" not in r.stdout


def test_half_a_saved_model_is_never_trained_over(cannon):
    out = cannon.tmp / "scratch/runs/my_set_counting_each_pair_seed0"
    (out / "merged").mkdir(parents=True)
    r, sent = cannon(SET)
    assert r.returncode != 0 and str(out) in r.stderr and sent == []


@pytest.mark.parametrize("gone", ["model-2.safetensors", "tokenizer.json"])
def test_without_the_whole_untrained_model_nothing_is_sent(cannon, gone):
    """Scratch is emptied after 60 days, the untrained model included."""
    (cannon.snap / gone).unlink()
    r, sent = cannon(SET)
    assert r.returncode != 0 and sent == []
    assert gone in r.stderr and "huggingface-cli download" in r.stderr


def test_a_file_that_is_not_there_sends_nothing(cannon):
    r, sent = cannon("extender/sft_train_other.jsonl")
    assert r.returncode != 0 and sent == [] and "git pull" in r.stderr


def test_the_job_files_take_what_the_command_gives_them():
    train = (ROOT / "training/train32b.sbatch").read_text()
    score = (ROOT / "training/serve_and_score.sbatch").read_text()
    for name in ("MODEL", "PAIRS", "OUT", "SEED", "COUNT_EACH"):
        assert "${" + name + ":" in train
    assert "${PASSES:" in score and "runs/score_%j.out" in score
    assert "questions this job's model answered: " in score
    solve = (ROOT / "initiator/benchmark_solve.py").read_text()
    assert 'print(f"\\nsolved {solved}/{len(files)} "' in solve
    assert (ROOT / "training/train_lora.py").read_text().index("run.json") > \
        (ROOT / "training/train_lora.py").read_text().index('out / "merged"')
