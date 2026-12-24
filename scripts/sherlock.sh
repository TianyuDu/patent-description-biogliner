#!/usr/bin/env bash
# Sherlock settings for this run, in one place. scripts/submit.sh stays
# site-neutral; this file supplies what Sherlock needs and then calls it.
#
#   bash scripts/sherlock.sh toy                  # one short GPU job, no patents
#   START_YEAR=2016 bash scripts/sherlock.sh all  # the 2016-2024 handoff run
#   bash scripts/sherlock.sh score                # scoring tasks and final audit only
#   TASKS=344,350-352 bash scripts/sherlock.sh score   # rerun chosen tasks
#   AFTER=<text audit job ID> bash scripts/sherlock.sh score   # queue behind a running text audit
#   bash scripts/sherlock.sh followup test        # second run, stage 1: preparation and pilots
#   bash scripts/sherlock.sh followup rest        # second run, stage 2: all the scoring
#
# `score` is for a chain whose year tables, text audit and pilot already passed.
# It submits no year, text-audit or pilot jobs, so it adds no short jobs, and
# TASKS takes any Slurm array list. Use it to replace queued scoring jobs or to
# rerun failed tasks; finished row groups are skipped either way. With AFTER,
# scoring waits for that job to succeed and is cancelled if it fails.
#
# `followup` (test, then rest) is the second Stanford run: descriptions for
# 1991-2015, then the abstracts of all years. It is started from this checkout
# after a `git pull` and hands the settings below to
# scripts/sherlock_followup.sh, which does the work of Patrick's
# scripts/followup.sh in fewer, longer jobs; that file explains why and how.
# New description results go beside the 2016-2024 ones (years/, scored/);
# everything for the abstracts goes under abstracts/.
#
# What it sets. Each can be overridden from the environment:
#   Python      container/bin/python: .venv inside the Rocky 9 image, because
#               Sherlock's glibc 2.17 is too old for four pinned packages.
#   Partition   owners,athey for GPU and CPU jobs: Slurm starts each job in
#               whichever of the two can run it first. The public gpu partition
#               is left out. It rejects the 200-task scoring array
#               (QOSMaxSubmitJobPerUserLimit) and any job that requests no GPU.
#   GPU count   -G 1 (GPUS). Sherlock's rules for automated tools,
#               /etc/agents/AGENTS.md, require this form for GPU jobs.
#   GPU cards   24 GB or more, compute capability 7.0 or higher.
#   GPU mode    --gpu_cmode=shared. Sherlock sets GPUs to Exclusive Process by
#               default, which lets one process use a card. The scoring launcher
#               starts up to three per card, so the others would fail at start
#               and be rerun one after another. GPU_CMODE=exclusive restores
#               Sherlock's default.
#   Requeue     --requeue --open-mode=append on every job. `owners` preempts
#               jobs; a requeued job skips its finished row groups and keeps
#               one log. Without it, one preemption cancels the dependency chain.
#   Limits      GPU_TIME=2-00:00:00 per scoring task (the owners maximum) and
#               MAX_GPUS=32 scoring tasks at a time.
#   Years       `all` and `production`: 2016-2024 only (tasks 320-391); earlier
#               years are refused. `followup`: 1991-2015 (tasks 120-319) and
#               the abstracts of all years, as in scripts/followup.sh.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
test -f code/score.py

image="${BIOGLINER_IMAGE:-$PWD/rocky9.sif}"
if [[ ! -f $image || ! -x .venv/bin/python ]]; then
    echo "Missing $image or .venv/bin/python. Finish README step 1 first." >&2
    exit 1
fi
export PATH="$PWD/container/bin:$PATH"
export GPU_PARTITION="${GPU_PARTITION:-owners,athey}"
export CPU_PARTITION="${CPU_PARTITION:-owners,athey}"
mem="GPU_MEM:24GB|GPU_MEM:32GB|GPU_MEM:40GB|GPU_MEM:48GB|GPU_MEM:80GB|GPU_MEM:141GB"
cc="GPU_CC:7.0|GPU_CC:7.5|GPU_CC:8.0|GPU_CC:8.6|GPU_CC:8.9|GPU_CC:9.0"
export GPU_CONSTRAINT="${GPU_CONSTRAINT:-($mem)&($cc)}"
export GPU_CMODE="${GPU_CMODE:-shared}"
export GPUS="${GPUS:-1}"
export GPU_TIME="${GPU_TIME:-2-00:00:00}"
export MAX_GPUS="${MAX_GPUS:-32}"
export REQUEUE="${REQUEUE:-1}"
mkdir -p logs

if [[ ${1:-} == toy ]]; then
    # Same request shape as the 1976 pilot in submit.sh, but no patent text.
    # Starting Python and loading the model took about 7 minutes here.
    job=$(sbatch --parsable --partition="$GPU_PARTITION" -G "$GPUS" \
        --constraint="$GPU_CONSTRAINT" --gpu_cmode="$GPU_CMODE" \
        --cpus-per-task=2 --mem=16G --time=00:15:00 \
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

if [[ ${1:-} == followup ]]; then
    # The job chain and the task ranges are in scripts/sherlock_followup.sh.
    shift
    exec bash scripts/sherlock_followup.sh "$@"
fi

if [[ ${1:-} == score ]]; then
    receipts=(original_roster_audit.json pilot/1976/PASS.json)
    if [[ -z ${AFTER:-} ]]; then receipts+=(texts_years_2016_2024.json); fi
    for receipt in "${receipts[@]}"; do
        if [[ ! -s $receipt ]]; then
            echo "Missing $receipt. The year tables, text audit and pilot must pass first." >&2
            exit 1
        fi
    done
    # Two arrays holding the same task would compete for its lock, and one would fail.
    queued=$(squeue --me -h -n desc_score -o %F | sort -u | tr '\n' ' ')
    if [[ -n ${queued// /} && -z ${ALLOW_SECOND_ARRAY:-} ]]; then
        echo "A scoring array is already queued or running: $queued" >&2
        echo "Cancel it (and its span audit) first, or set ALLOW_SECOND_ARRAY=1 if the task lists do not overlap." >&2
        exit 1
    fi
    export PYTHON="$PWD/container/bin/python"
    common=(--parsable --chdir="$PWD" --output=logs/%x_%A_%a.out --error=logs/%x_%A_%a.err
        --kill-on-invalid-dep=yes --requeue --open-mode=append)
    # The two requests below mirror the last two in scripts/submit.sh.
    request=("${common[@]}" --partition="$GPU_PARTITION" -G "$GPUS" --mem=32G
        --constraint="$GPU_CONSTRAINT" --gpu_cmode="$GPU_CMODE" --cpus-per-task=4
        --time="$GPU_TIME" --job-name=desc_score --array="${TASKS:-320-391}%$MAX_GPUS")
    if [[ -n ${AFTER:-} ]]; then request+=(--dependency="afterok:$AFTER"); fi
    score=$(sbatch "${request[@]}" scripts/worker.sh full 320-391)
    score=${score%%;*}
    audit=$(sbatch "${common[@]}" --partition="$CPU_PARTITION" --cpus-per-task=2 --mem=16G \
        --time="${AUDIT_TIME:-04:00:00}" --job-name=desc_span_audit \
        --dependency="afterok:$score" scripts/worker.sh audit scores 320-391)
    echo "Production: $score; span audit: ${audit%%;*}. Tasks: ${TASKS:-320-391}."
    exit 0
fi

# This checkout runs the 2016-2024 handoff. Without this check, `all` with no
# START_YEAR would build and score all 49 years.
if [[ ${1:-} == all || ${1:-} == production ]]; then
    if [[ -z ${START_YEAR:-} && -z ${SHARDS:-} ]]; then
        export START_YEAR=2016
    fi
    first=320
    if [[ ${SHARDS:-} =~ ^([0-9]+)- ]]; then
        first=${BASH_REMATCH[1]}
    elif [[ ${START_YEAR:-} =~ ^[0-9]{4}$ ]]; then
        first=$(( (START_YEAR - 1976) * 8 ))
    fi
    if (( first < 320 )); then
        echo "This run covers 2016-2024 only (tasks 320-391). Refusing an earlier start." >&2
        exit 1
    fi
fi
exec bash scripts/submit.sh "$@"
