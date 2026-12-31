"""What train_and_test.sh asks on Cannon's login node: is the untrained model
whole, is a test over, and what came out (31 Dec 2026). Only the standard
library, so a login node can run it."""
import json
import re
import sys
from pathlib import Path
from statistics import mean

BASE = "Qwen/Qwen2.5-Coder-32B-Instruct"
PASSES, QUESTIONS = 3, 3 * (31 + 78)
KEPT = "/n/holylabs/amin_lab/Lab/$USER/hardware-formal-disco/runs"
BEST = ("the best set so far (5 Nov, counting each word): hard 4.11 (its three "
        "trainings: 3.33, 4.00, 5.00), easy 13.56 (11.67, 14.67, 14.33)")


def missing(models):
    """What is gone of the untrained model: scratch is emptied after 60 days."""
    kept = Path(models) / "hub" / ("models--" + BASE.replace("/", "--"))
    gone = ["the whole model"]
    for snap in kept.glob("snapshots/*"):
        index = snap / "model.safetensors.index.json"
        if not index.exists():
            gone = [index.name]
            continue
        need = {*json.loads(index.read_text())["weight_map"].values(),
                "config.json", "tokenizer.json", "tokenizer_config.json"}
        gone = sorted(n for n in need if not (snap / n).exists())
        if not gone:
            return []
    return gone


def read(job):
    """(the passes as (hard, easy), is it over, questions its own model got)."""
    log = Path("runs") / f"score_{job}.out"
    text = log.read_text(errors="replace") if log.exists() else ""
    solved = [int(n) for n in re.findall(r"^solved (\d+)/\d+", text, re.M)]
    asked = re.search(r"model answered: (\d+)", text)
    over = f"done: {PASSES} pass(es)" in text and asked is not None \
        and len(solved) == 2 * PASSES
    return (list(zip(solved[::2], solved[1::2])), over,
            int(asked.group(1)) if asked else 0)


def report(state, models):
    said, scores, whole = [], [], True
    for seed in (0, 1):
        job = Path(state) / f"test{seed}"
        passes, over, asked = read(job.read_text().strip()) \
            if job.exists() else ([], False, 0)
        if not over:
            return None
        hard, easy = zip(*passes)
        said.append(f"seed {seed}: hard {mean(hard):.2f} "
                    f"({', '.join(map(str, hard))}), easy {mean(easy):.2f} "
                    f"({', '.join(map(str, easy))})")
        if asked != QUESTIONS:
            whole = False
            said.append(f"  only {asked} of {QUESTIONS} questions reached this "
                        "model, so its numbers don't count: look at its log")
        scores.append((mean(hard), mean(easy)))
    if whole:
        said.append(f"both: hard {mean(s[0] for s in scores):.2f}, "
                    f"easy {mean(s[1] for s in scores):.2f}")
        said.append(BEST)
    said += ["", "Scratch is emptied after 60 days. To keep the two models:"]
    said += [f"  cp -r {models}_seed{seed} {KEPT}/" for seed in (0, 1)]
    return "\n".join(said)


if __name__ == "__main__":
    what, *rest = sys.argv[1:]
    if what == "model_there":
        gone = missing(rest[0])
        if gone:
            sys.exit(f"the untrained model is not whole on scratch: "
                     f"{', '.join(gone[:3])} missing. Get it again, then run "
                     f"this again; nothing was sent:\n"
                     f"  module load python/3.12.8-fasrc01\n"
                     f"  HF_HOME={rest[0]} $HOME/envs/disco/bin/"
                     f"huggingface-cli download {BASE}")
    elif what == "over":
        sys.exit(0 if read(rest[0])[1] else 1)
    else:
        got = report(*rest)
        if got is None:
            sys.exit(1)
        print(got)
