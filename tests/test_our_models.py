"""Our trained models load from their copies on holylabs (28 Dec 2026):
Cannon's scratch deletes files 60 days after they were made, and on 10 Dec
it had already emptied v1, v3, v4a and v4b."""
import os
import re
import subprocess
from pathlib import Path

import pytest

TRAINING = Path(__file__).resolve().parent.parent / "training"
SCRIPT = TRAINING / "our_models.sh"
SCRATCH = "/n/netscratch/amin_lab/Lab/tester/hardware-formal-disco/runs"
CURRENT = ("good_weak_open_source_unlabeled_not_wrong_remaining_good_weak_"
           "2026-11-05_seed2/merged")


def shell(line, models=None):
    env = {"PATH": os.environ["PATH"], "USER": "tester"}
    if models:
        env["OUR_MODELS"] = str(models)
    r = subprocess.run(["bash", "-euo", "pipefail", "-c",
                        f'source "{SCRIPT}"; {line}'],
                       capture_output=True, text=True, env=env)
    assert r.returncode == 0, r.stderr
    return r.stdout.strip()


def test_the_copies_are_on_holylabs():
    assert shell('echo "$OUR_MODELS"') == \
        "/n/holylabs/amin_lab/Lab/tester/hardware-formal-disco/runs"


def test_the_current_model_is_named_in_one_place():
    assert shell('echo "$CURRENT_MODEL"') == \
        f"/n/holylabs/amin_lab/Lab/tester/hardware-formal-disco/runs/{CURRENT}"


def test_a_scratch_path_is_swapped_for_its_copy(tmp_path):
    (tmp_path / "x_seed0" / "merged").mkdir(parents=True)
    assert shell(f'kept_copy {SCRATCH}/x_seed0/merged', tmp_path) == \
        str(tmp_path / "x_seed0" / "merged")


@pytest.mark.parametrize("path", [
    f"{SCRATCH}/no_copy_of_this/merged",     # stays, and vllm says it is gone
    "Qwen/Qwen2.5-Coder-32B-Instruct", "runs/v2/adapter"])
def test_anything_without_a_copy_is_left_alone(tmp_path, path):
    assert shell(f"kept_copy {path}", tmp_path) == path


@pytest.mark.parametrize("job, name", [
    ("serve.sbatch", "MODEL"), ("serve_and_score.sbatch", "MODEL"),
    ("serve_and_judge_tries.sbatch", "MODEL"), ("train_dpo.sbatch", "MODEL"),
    ("merge.sbatch", "ADAPTER")])
def test_every_job_that_loads_one_of_ours_uses_the_copy(job, name):
    code = [l for l in (TRAINING / job).read_text().splitlines()
            if not l.lstrip().startswith("#")]
    at = {k: next(i for i, l in enumerate(code) if re.search(p, l))
          for k, p in {"home": r'cd "\$HOME/graded_oracle"',
                       "source": r"^source training/our_models\.sh$",
                       "swap": rf'^{name}="?\$\(kept_copy "\${name}"\)"?$',
                       "use": r"vllm serve|^python training/"}.items()}
    assert at["home"] < at["source"] < at["swap"] < at["use"]
