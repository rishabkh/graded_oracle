#!/usr/bin/env bash
# Train the model twice on one file and put both through the benchmark, on a
# Cannon login node, from ~/graded_oracle (31 Dec 2026):
#   bash training/train_and_test.sh extender/sft_train_<set>.jsonl
# Run the same line again later: it says where the jobs are, sends again what
# broke off, and shows the result once both are tested. Nothing has to stay
# open in between.
#
# Two trainings a set (seeds 0 and 1), three passes of the benchmark each. The
# job files are the ones every earlier score came from: train32b.sbatch, which
# always starts from the untrained model, and serve_and_score.sbatch.
#
# A second word says what weighs the same in training: `pair` (each design, the
# default) or `word` (each word of the answers, as in every training so far).
# With `word`, long answers take over: the storage designs of November were 24%
# of the examples but 79% of the answer text, and the easy score fell by 5.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
set_file="${1:?name the training file, extender/sft_train_<set>.jsonl}"
count="${2:-pair}"
case "$count" in word|pair) ;;
    *) echo "count each word or pair, not $count" >&2; exit 1 ;;
esac
if [ ! -f "$set_file" ]; then
    echo "there is no $set_file here: git pull first; nothing was sent" >&2
    exit 1
fi
if command -v module >/dev/null; then module load python/3.12.8-fasrc01; fi
python=$HOME/envs/vllm/bin/python
scratch="${SCRATCH_RUNS:-/n/netscratch/amin_lab/Lab/$USER/hardware-formal-disco}"
name=$(basename "$set_file" .jsonl)
name=${name#sft_train_}_counting_each_$count
state=runs/train_and_test/$name
mkdir -p "$state"
"$python" training/train_and_test.py model_there "$scratch/models"

card=--gres=gpu:nvidia_a100-sxm4-80gb:2
queued() {      # the state of the job whose number is in this file, if any
    if [ -f "$1" ]; then squeue -h -j "$(cat "$1")" -o %T 2>/dev/null || true; fi
}
for seed in 0 1; do
    out=$scratch/runs/${name}_seed$seed
    if [ -e "$out/merged" ] && [ ! -f "$out/run.json" ] \
            && [ -z "$(queued "$state/train$seed")" ]; then
        echo "$out holds a model that was only half saved. Look at it, remove" \
             "that folder, and run this again; nothing more was sent" >&2
        exit 1
    fi
done
for seed in 0 1; do
    out=$scratch/runs/${name}_seed$seed
    train=$state/train$seed test=$state/test$seed
    if [ -f "$test" ] && "$python" training/train_and_test.py over "$(cat "$test")"; then
        echo "seed $seed: trained and tested"
        continue
    fi
    now=$(queued "$train")
    if [ -n "$now" ]; then
        echo "seed $seed: the training, job $(cat "$train"), is $now"
        continue
    fi
    now=$(queued "$test")
    if [ -n "$now" ]; then
        echo "seed $seed: trained; the test, job $(cat "$test"), is $now"
        continue
    fi
    wait=()
    if [ ! -f "$out/run.json" ]; then
        sbatch --parsable --partition=seas_gpu,gpu,gpu_requeue "$card" --requeue \
            --export=ALL,MODEL=Qwen/Qwen2.5-Coder-32B-Instruct,PAIRS="$set_file",OUT="$out",SEED=$seed,COUNT_EACH="$count" \
            training/train32b.sbatch > "$train"
        wait=(--dependency="afterok:$(cat "$train")" --kill-on-invalid-dep=yes)
        echo "seed $seed: sent the training, job $(cat "$train")"
    fi
    # never on gpu_requeue: a test that is started over repeats its passes
    sbatch --parsable ${wait[@]+"${wait[@]}"} --partition=seas_gpu,gpu "$card" \
        --export=ALL,MODEL="$out/merged",PASSES=3 \
        training/serve_and_score.sbatch > "$test"
    echo "seed $seed: sent the test, job $(cat "$test")"
done
"$python" training/train_and_test.py report "$state" "$scratch/runs/$name" \
    || echo "run the same line again later to see where it is, or the result"
