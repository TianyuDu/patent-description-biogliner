#!/usr/bin/env bash
# Submit from a clean checkout. On Sherlock, clone it inside the completed run.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
mode=${1:-}
case "$mode" in
    both|descriptions|abstracts) ;;
    *) echo "Usage: bash scripts/followup.sh both|descriptions|abstracts" >&2; exit 2 ;;
esac
parent=$(dirname "$PWD")
if [[ -x "$parent/container/bin/python" ]]; then
    # Use the prior Sherlock container, which binds the parent checkout and its children.
    export PYTHON="$parent/container/bin/python" C15_CACHE="$parent/.hf-cache"
    test -x "$parent/.venv/bin/python"
    test -f "${BIOGLINER_IMAGE:-$parent/rocky9.sif}"
    : "${CPU_PARTITION:=owners}" "${GPU_PARTITION:=owners}" "${GPU_CMODE:=shared}" "${REQUEUE:=1}"
    mem="GPU_MEM:24GB|GPU_MEM:32GB|GPU_MEM:40GB|GPU_MEM:48GB|GPU_MEM:80GB|GPU_MEM:141GB"
    cc="GPU_CC:7.0|GPU_CC:7.5|GPU_CC:8.0|GPU_CC:8.6|GPU_CC:8.9|GPU_CC:9.0"
    : "${GPU_CONSTRAINT:=($mem)&($cc)}"
    if [[ $mode != abstracts && ! -s input/zenodo_15062212.json ]]; then
        cp "$parent/input/zenodo_15062212.json" input/
    fi
else
    export PYTHON="$(command -v python)" C15_CACHE="$PWD/.hf-cache"
fi
test -d "$C15_CACHE" || { echo "Missing model cache: $C15_CACHE" >&2; exit 1; }
unset PYTHONOPTIMIZE
cap=${MAX_GPUS:-10}
[[ $cap =~ ^[1-9][0-9]*$ ]] || exit 2
mkdir -p logs
queued=$(squeue --me -h -n c15d_years,c15d_text,c15d_pilot,c15d_score,c15d_check,c15a_build,c15a_pilot,c15a_score,c15a_check -o %F)
if [[ -n "$queued" ]]; then
    echo "A follow-up job is already active. Inspect squeue --me before retrying." >&2
    exit 1
fi
base=(--parsable --chdir="$PWD" --output=logs/%x_%A_%a.out --error=logs/%x_%A_%a.err --kill-on-invalid-dep=yes)
cpu=(--cpus-per-task=2 --mem=16G)
gpu=(--gpus=1 --mem=32G)
if [[ -n ${ACCOUNT:-} ]]; then base+=(--account="$ACCOUNT"); fi
if [[ -n ${MAIL_TO:-} ]]; then base+=(--mail-user="$MAIL_TO" --mail-type=BEGIN,END,FAIL); fi
if [[ ${REQUEUE:-0} == 1 ]]; then base+=(--requeue --open-mode=append); fi
if [[ -n ${CPU_PARTITION:-} ]]; then cpu+=(--partition="$CPU_PARTITION"); fi
if [[ -n ${GPU_PARTITION:-} ]]; then gpu+=(--partition="$GPU_PARTITION"); fi
if [[ -n ${GPU_CMODE:-} ]]; then gpu+=(--gpu_cmode="$GPU_CMODE"); fi
if [[ -n ${GPU_CONSTRAINT:-} ]]; then gpu+=(--constraint="$GPU_CONSTRAINT"); fi
job() {
    local response
    response=$(sbatch "${base[@]}" "$@") || return 1
    response=${response%%;*}
    [[ $response =~ ^[0-9]+$ ]] || return 1
    echo "$response"
}
after=()
if [[ $mode != abstracts ]]; then
    test -s input/zenodo_15062212.json
    mkdir -p archives years pilot
    "$PYTHON" code/roster.py
    # Include 2006 for an independent comparison with the Helix scores.
    first=$((1991 - 1976))
    last=$((2015 - 1976))
    shards="$((first * 8))-$((last * 8 + 7))"
    years=$(job "${cpu[@]}" -J c15d_years -t 07:00:00 --array="0,$first-$last%3" scripts/worker.sh year)
    texts=$(job "${cpu[@]}" -J c15d_text -t 02:00:00 --dependency="afterok:$years" scripts/worker.sh audit texts "$shards")
    pilot=$(job "${gpu[@]}" -J c15d_pilot --cpus-per-task=2 -t 00:30:00 --dependency="afterok:${years}_0" scripts/worker.sh pilot)
    score=$(job "${gpu[@]}" -J c15d_score --cpus-per-task=4 -t "${GPU_TIME:-24:00:00}" \
        --array="$shards%$cap" --dependency="afterok:$texts:$pilot" scripts/worker.sh full "$shards")
    audit=$(job "${cpu[@]}" -J c15d_check -t 04:00:00 --dependency="afterok:$score" scripts/worker.sh audit scores "$shards")
    echo "Descriptions: build $years, text check $texts, pilot $pilot, score $score, audit $audit"
    after=(--dependency="afterok:$audit")
fi
if [[ $mode != descriptions ]]; then
    mkdir -p abstracts/{logs,pilot}
    build=$(job "${cpu[@]}" -J c15a_build -t 06:00:00 ${after[@]+"${after[@]}"} scripts/worker.sh abstracts build)
    pilot=$(job "${gpu[@]}" -J c15a_pilot --cpus-per-task=2 -t 00:30:00 --dependency="afterok:$build" scripts/worker.sh abstracts pilot)
    score=$(job "${gpu[@]}" -J c15a_score --cpus-per-task=4 -t "${ABSTRACT_GPU_TIME:-06:00:00}" \
        --array="0-391%$cap" --dependency="afterok:$pilot" scripts/worker.sh abstracts score)
    audit=$(job "${cpu[@]}" -J c15a_check -t 04:00:00 --dependency="afterok:$score" scripts/worker.sh abstracts audit)
    echo "Abstracts: build and text check $build, pilot $pilot, score $score, audit $audit"
fi
