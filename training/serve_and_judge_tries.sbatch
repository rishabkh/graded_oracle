#!/bin/bash
#SBATCH --job-name=disco-tries
#SBATCH --partition=gpu
#SBATCH --account=amin_lab
#SBATCH --gres=gpu:2
#SBATCH --nodes=1
#SBATCH --ntasks=1
#SBATCH --cpus-per-task=32
#SBATCH --mem=192G
#SBATCH --time=12:00:00
#SBATCH --output=runs/judge_tries_%j.out
# The judge's tries in one job (18 Dec 2026): serve the judge, check its
# answers here on the cluster, stop the server. No laptop and no tunnel,
# so the job may wait in the line as long as it likes. (18 Dec: the
# server sat in the line while Rishab waited at the laptop, which did the
# checks. Jobs that run on their own may wait; the ones that need him
# should not.)
#
# Once, on a login node (it needs the internet): the tool bundle the
# laptop uses, in its Linux build, as in training/README.md ("Making
# designs on the cluster"):
#   cd ~ && curl -L -O https://github.com/YosysHQ/oss-cad-suite-build/releases/download/2026-07-10/oss-cad-suite-linux-x64-20260710.tgz
#   tar -xzf oss-cad-suite-linux-x64-20260710.tgz && ~/oss-cad-suite/bin/yosys -V
#
# What the job does, in order:
#   1. checks the tool bundle and every input file; a missing one stops
#      the job before the model loads;
#   2. starts the judge exactly as serve.sbatch does, on this job's own
#      port;
#   3. while the model loads, replays the 40 designs the laptop judged
#      (initiator/checker_calibrate.py, its file in results/); any
#      difference stops the job before the judge is asked anything. The
#      replay also prints how fast this machine checks against the laptop;
#   4. the tries (initiator/model_tries.py), with every core but 4
#      checking. The same command again goes on from the tries already in
#      OUT, so a job bumped from gpu_requeue loses only the tries it was
#      in the middle of;
#   5. stops the server, however the job ends.
#
# From ~/graded_oracle, every input named (none has a default):
#   sbatch --partition=seas_gpu,gpu,gpu_requeue --gres=gpu:nvidia_a100-sxm4-80gb:2 --requeue \
#     --export=ALL,MODEL=<judge's merged folder>,CORPUS=<designs>,IDS=<ids file>,TIMES=<rehearsal log>,OUT=<tries log>,SUMMARY=<summary> \
#     training/serve_and_judge_tries.sbatch
# TRIES (default 8) and WORKDIR (the proof folders; default on scratch,
# named after OUT, so they stay out of home) may be set the same way.
# OUT and SUMMARY are written on the cluster; copy them to the laptop with
# scp afterwards.
set -euo pipefail

: "${MODEL:?set MODEL to the merged folder of the judge}"
: "${CORPUS:?set CORPUS to the designs the judge tries}"
: "${IDS:?set IDS to the file of design ids to try}"
: "${TIMES:?set TIMES to the rehearsal log the time limits come from}"
: "${OUT:?set OUT to the tries log (a rerun goes on from it)}"
: "${SUMMARY:?set SUMMARY to the summary file (never written over)}"
TRIES="${TRIES:-8}"
TOOLS="${OSS_CAD_SUITE:-$HOME/oss-cad-suite}"
[ -f "$TOOLS/environment" ] || { echo "no tool bundle at $TOOLS - see training/README.md"; exit 1; }

cd "$HOME/graded_oracle"
source training/our_models.sh
MODEL="$(kept_copy "$MODEL")"
mkdir -p runs
echo "code $(git rev-parse --short HEAD 2>/dev/null || echo unknown)"
for f in "$CORPUS" "$IDS" "$TIMES"; do
    [ -f "$f" ] || { echo "no $f here: git pull, or copy it from the laptop; the model was not loaded"; exit 1; }
done

module load python/3.12.8-fasrc01 cuda/12.4.1-fasrc01
source "$HOME/envs/vllm/bin/activate"
export CUDA_HOME=$(dirname $(dirname $(which nvcc)))
export VLLM_USE_FLASHINFER_SAMPLER=0
export HF_HOME="/n/netscratch/amin_lab/Lab/$USER/hardware-formal-disco/models"
export NCCL_P2P_DISABLE=1
export NCCL_SHM_DISABLE=1
export NCCL_DEBUG=WARN

# the tool bundle puts its own python3 first on the path, and that one has
# none of the packages: always this environment's python, by its full name
PY="$HOME/envs/vllm/bin/python"
# 4 cores are left for the server, the run and the tools' own helpers; a
# check is one or two busy processes
CORES=${SLURM_CPUS_PER_TASK:-8}
CHECK_SLOTS=$(( CORES > 5 ? CORES - 4 : 1 ))
WORKDIR="${WORKDIR:-/n/netscratch/amin_lab/Lab/$USER/hardware-formal-disco/judge_tries_proofs/$(basename "$OUT" .jsonl)}"
echo "judge: $MODEL; $TRIES tries a design; $CHECK_SLOTS checks at once; proofs in $WORKDIR"
nvidia-smi --query-gpu=index,name,memory.total --format=csv,noheader

VLOG="runs/judge_tries_${SLURM_JOB_ID}_vllm.log"
# each job its own port, as in serve_and_score.sbatch (30 Oct 2026)
PORT=$(( 20000 + SLURM_JOB_ID % 20000 ))
vllm serve "$MODEL" --served-model-name llm \
    --max-model-len 32768 --tensor-parallel-size 2 --port "$PORT" > "$VLOG" 2>&1 &
VLLM_PID=$!
trap 'kill $VLLM_PID 2>/dev/null; wait $VLLM_PID 2>/dev/null || true' EXIT

# while the model loads: the checker, and proof that it judges like the
# laptop's (yosys, sby, yices: the same builds as the laptop's)
source "$TOOLS/environment"
"$PY" -u initiator/checker_calibrate.py --slots "$CHECK_SLOTS" || {
    echo "this machine does not judge like the laptop (above); nothing was asked of the judge"
    exit 1
}

# give the model up to 45 minutes to load; stop early if the server dies
for _ in $(seq 1 270); do
    curl -sf "http://localhost:$PORT/v1/models" > /dev/null && break
    if ! kill -0 "$VLLM_PID" 2>/dev/null; then
        echo "server died while loading - see $VLOG"; exit 1
    fi
    sleep 10
done
if ! curl -sf "http://localhost:$PORT/v1/models" > /dev/null; then
    echo "server never became ready - see $VLOG"; exit 1
fi
echo "server ready on port $PORT"

export QWEN_BASE_URL=http://localhost:$PORT/v1 QWEN_API_KEY=none QWEN_MODEL=llm
"$PY" -u initiator/model_tries.py --corpus "$CORPUS" --ids-file "$IDS" \
    --tries "$TRIES" --workers "$CHECK_SLOTS" --expect-model "$MODEL" \
    --time-limits-from "$TIMES" --out "$OUT" --summary "$SUMMARY" \
    --workdir "$WORKDIR"
echo "done: the tries are in $OUT and the summary in $SUMMARY; stopping the server"
echo "questions this job's model answered: $(grep -c 'POST /v1' "$VLOG" || true)"
