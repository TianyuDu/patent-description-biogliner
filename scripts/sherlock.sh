#!/usr/bin/env bash
# Sherlock settings for this run, in one place. scripts/submit.sh stays
# site-neutral; this file supplies what Sherlock needs and then calls it.
#
#   bash scripts/sherlock.sh toy                               # one short GPU job, no patents
#   START_YEAR=2016 MAX_GPUS=10 bash scripts/sherlock.sh all   # the 2016-2024 handoff run
#   SHARDS=344-344 bash scripts/sherlock.sh production         # rerun chosen shards
#
# What it sets. Each can be overridden from the environment:
#   Python      container/bin/python: .venv inside the Rocky 9 image, because
#               Sherlock's glibc 2.17 is too old for four pinned packages.
#   Partition   owners only, for GPU and CPU jobs. This is a side project, so
#               nothing is submitted to the group's own athey partition.
#   GPU cards   24 GB or more, compute capability 7.0 or higher.
#   GPU mode    --gpu_cmode=shared. Sherlock sets GPUs to Exclusive Process by
#               default, which lets one process use a card. The scoring launcher
#               starts up to three per card, so the others would fail at start
#               and be rerun one after another. GPU_CMODE=exclusive restores
#               Sherlock's default.
#   Requeue     --requeue --open-mode=append on every job. `owners` preempts
#               jobs; a requeued job skips its finished row groups and keeps
#               one log. Without it, one preemption cancels the dependency chain.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
test -f code/score.py

image="${BIOGLINER_IMAGE:-$PWD/rocky9.sif}"
if [[ ! -f $image || ! -x .venv/bin/python ]]; then
    echo "Missing $image or .venv/bin/python. Finish README step 1 first." >&2
    exit 1
fi
export PATH="$PWD/container/bin:$PATH"
export GPU_PARTITION="${GPU_PARTITION:-owners}"
export CPU_PARTITION="${CPU_PARTITION:-owners}"
mem="GPU_MEM:24GB|GPU_MEM:32GB|GPU_MEM:40GB|GPU_MEM:48GB|GPU_MEM:80GB|GPU_MEM:141GB"
cc="GPU_CC:7.0|GPU_CC:7.5|GPU_CC:8.0|GPU_CC:8.6|GPU_CC:8.9|GPU_CC:9.0"
export GPU_CONSTRAINT="${GPU_CONSTRAINT:-($mem)&($cc)}"
export GPU_CMODE="${GPU_CMODE:-shared}"
export REQUEUE="${REQUEUE:-1}"
mkdir -p logs

if [[ ${1:-} == toy ]]; then
    # Same request shape as the 1976 pilot in submit.sh, but no patent text.
    job=$(sbatch --parsable --partition="$GPU_PARTITION" --gres="${GRES:-gpu:1}" \
        --constraint="$GPU_CONSTRAINT" --gpu_cmode="$GPU_CMODE" \
        --cpus-per-task=2 --mem=16G --time=00:10:00 \
        --requeue --open-mode=append --job-name=toy --chdir="$PWD" --output=logs/toy_%j.out \
        --wrap "HF_HOME='$PWD/.hf-cache' HF_HUB_OFFLINE=1 TRANSFORMERS_OFFLINE=1 '$PWD/container/bin/python' -u code/toy.py")
    job=${job%%;*}
    echo "Toy job $job submitted. Watch: squeue -j $job   Result: cat logs/toy_$job.out"
    exit 0
fi

# The year-build and scoring jobs take file locks in this folder. Fail here,
# not after the queue wait, if the filesystem does not support them.
if command -v flock >/dev/null && ! flock -n logs/.flock-check true; then
    echo "File locking (flock) does not work in $PWD. Move the checkout to a filesystem that supports it." >&2
    exit 1
fi
exec bash scripts/submit.sh "$@"
