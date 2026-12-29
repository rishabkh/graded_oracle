#!/usr/bin/env bash
# The weekly model test, on a Cannon login node, from ~/graded_oracle:
#   bash synthlab/done/model_check.sh        send the job; run it again later
#                                            to see where it is or the result
#   bash synthlab/done/model_check.sh new    a new test, once one is over
#
# Our current model tries 50 random HARD designs once each. The designs come
# from the sprint's branch at GitHub; this copy of the repo stays as it is.
# The job is training/serve_and_judge_tries.sbatch, the one that already
# tests our models: it loads the model from holylabs, first replays 40
# designs the laptop judged and stops if Cannon judges any differently, then
# asks and checks. It runs by itself: nothing here has to stay open.
set -euo pipefail
cd "$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel)"
source training/our_models.sh
if command -v module >/dev/null; then module load python/3.12.8-fasrc01; fi
python=$HOME/envs/vllm/bin/python
tests=runs/model_check
mkdir -p "$tests"
last=$(ls "$tests" | sort | tail -n 1)

if [ -n "$last" ] && "$python" synthlab/done/model_check.py over "$tests/$last" \
        && [ "${1:-}" != new ]; then
    "$python" synthlab/done/model_check.py report "$tests/$last"
    exit 0
fi
if [ -n "$last" ] && [ -f "$tests/$last/job" ]; then
    job=$(cat "$tests/$last/job")
    state=$(squeue -h -j "$job" -o %T 2>/dev/null || true)
    if [ -n "$state" ]; then
        echo "job $job is $state"
        "$python" synthlab/done/model_check.py report "$tests/$last"
        exit 0
    fi
fi
if [ ! -d "$CURRENT_MODEL" ]; then
    echo "there is no model at $CURRENT_MODEL; nothing was sent" >&2
    exit 1
fi
# a test whose job ended early goes on with its own designs
if [ -z "$last" ] || "$python" synthlab/done/model_check.py over "$tests/$last"; then
    last=$(date +%Y-%m-%d_%Hh%Mm%Ss)
    while [ -e "$tests/$last" ]; do     # never on top of an earlier test
        sleep 1
        last=$(date +%Y-%m-%d_%Hh%Mm%Ss)
    done
    "$python" synthlab/done/model_check.py pick "$last"
fi
in=$tests/$last
sent=$(sbatch --partition=seas_gpu,gpu,gpu_requeue \
    --gres=gpu:nvidia_a100-sxm4-80gb:2 --requeue \
    --export=ALL,MODEL="$CURRENT_MODEL",TRIES=1,CORPUS="$in/designs.jsonl",IDS="$in/ids.txt",TIMES="$in/times.jsonl",OUT="$in/tries.jsonl",SUMMARY="$in/summary.jsonl" \
    training/serve_and_judge_tries.sbatch)
echo "${sent##* }" > "$in/job"
echo "$sent; its designs are in $in"
echo "run bash synthlab/done/model_check.sh again to see where it is, or the result"
