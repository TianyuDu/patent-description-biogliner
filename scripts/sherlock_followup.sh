#!/usr/bin/env bash
# The Stanford follow-up run: descriptions for grant years 1991-2015, then the
# abstracts of all years. It does the work of Patrick's scripts/followup.sh
# through the same scripts/worker.sh steps and leaves the same tables, scores
# and receipts. Only the packing into Slurm jobs differs, to meet Sherlock's
# rules. Run it through scripts/sherlock.sh, which supplies the Sherlock
# settings, in two stages:
#
#   bash scripts/sherlock.sh followup test    # stage 1: two jobs, about one GPU-hour
#   bash scripts/sherlock.sh followup rest    # stage 2: all the scoring, once stage 1 has passed
#
# With DRY_RUN=1 in front, either command prints its sbatch requests and
# submits nothing.
#
# Stage 1 runs every preparation step and a first piece of scoring, so that each
# part of the pipeline has run once on real data before the long jobs are queued:
#   c15d_years   the 25 year tables for 1991-2015, one after another, then their text audit
#   c15a_pilot   on one GPU: the description pilot, the abstract tables and their text
#                audit, the abstract pilot, then the eight abstract scoring tasks of 1976
# Stage 2 refuses to start until both have passed. It submits:
#   c15d_score   the 200 description scoring tasks (120-319), as in followup.sh
#   c15d_check   the description span audit
#   c15a_score   48 jobs, each with the eight abstract scoring tasks of one grant year (1977-2024)
#   c15a_check   the abstract span audit
# Abstract scoring waits for the description audit, as in followup.sh.
#
# Why not followup.sh itself: Sherlock requires automated tools to bundle short
# tasks so that a job's work lasts at least ten minutes (/etc/agents/AGENTS.md,
# rule 10). followup.sh submits every year table as its own job (1 to 9 minutes
# each in the first run), each GPU pilot as one (7 minutes in the first run),
# and the abstracts as 392 scoring jobs, many of which would do little more
# than load the model (an estimate; they have not been timed).
#
# The description pilot is the one followup.sh runs. With the first run's
# pilot/1976 in place, it finds those blocks acceptable (code/window_repair.py),
# scores nothing and rewrites the receipt under the current code. If that
# folder is renamed before stage 1, it scores its 12 documents with this code.
#
# Rerunning after a failure: find the cause first. Finished stage-1 jobs and a
# finished description or abstract run are recognised by their receipts and not
# submitted again. Once scoring has started, name what is left, so that
# finished tasks are not queued again only to load the model:
#   TASKS=131,140-143 bash scripts/sherlock.sh followup rest       # description tasks, 120-319
#   ABSTRACT_YEARS=7,20-22 bash scripts/sherlock.sh followup rest  # grant years counted from 1976, 0-48
# The launcher refuses to start while follow-up jobs are queued or running.
# ALLOW_SECOND_LAUNCH=1 overrides that for a rerun that does not overlap them.
# ABSTRACT_GPU_TIME is the time limit of one abstract job (default 1 day);
# MAIL_TO is an address for Slurm's mails.
set -euo pipefail
umask 077
cd "$(dirname "${BASH_SOURCE[0]}")/.."
mode=${1:-}
case "$mode" in
    test|rest) ;;
    *) echo "Usage: bash scripts/sherlock.sh followup test|rest" >&2; exit 2 ;;
esac
for setting in CPU_PARTITION GPU_PARTITION GPU_CONSTRAINT GPU_CMODE GPU_TIME MAX_GPUS; do
    if [[ -z ${!setting:-} ]]; then
        echo "$setting is not set. Start this through scripts/sherlock.sh." >&2
        exit 2
    fi
done
[[ $MAX_GPUS =~ ^[1-9][0-9]*$ ]] || { echo "MAX_GPUS must be a positive number." >&2; exit 2; }

valid_list() {  # $1 = Slurm array list, $2 and $3 = lowest and highest index allowed
    local item low high
    [[ $1 =~ ^[0-9]+(-[0-9]+)?(,[0-9]+(-[0-9]+)?)*$ ]] || return 1
    for item in ${1//,/ }; do
        low=${item%-*}
        high=${item#*-}
        (( 10#$low >= $2 && 10#$high <= $3 && 10#$low <= 10#$high )) || return 1
    done
}
started() {  # true when $1 holds a folder for a grant year from $2 to $3
    local year
    for year in $(seq "$2" "$3"); do
        if [[ -d $1/$year ]]; then return 0; fi
    done
    return 1
}
shards=120-319  # grant years 1991-2015; 2006 is included for the comparison with Helix
tasks=${TASKS:-$shards}
years=${ABSTRACT_YEARS:-1-48}
limit=${ABSTRACT_GPU_TIME:-1-00:00:00}
valid_list "$tasks" 120 319 || { echo "TASKS must be a Slurm array list within 120-319, such as 131,140-143." >&2; exit 2; }
valid_list "$years" 0 48 || { echo "ABSTRACT_YEARS must be a Slurm array list within 0-48, such as 7,20-22." >&2; exit 2; }

export PYTHON="$PWD/container/bin/python" C15_CACHE="$PWD/.hf-cache"
test -d "$C15_CACHE" || { echo "Missing model cache: $C15_CACHE" >&2; exit 1; }
unset PYTHONOPTIMIZE  # Patrick's code checks its results with Python assertions
mkdir -p logs

# Decide what is left to submit, and refuse before anything is submitted.
if [[ $mode == test ]]; then
    for needed in input/zenodo_15062212.json years/1976.json; do
        test -s "$needed" || { echo "Missing $needed from the first run." >&2; exit 1; }
    done
    tables=1
    pilots=1
    if [[ -s texts_years_1991_2015.json ]]; then tables=0; fi
    if [[ -s abstracts/logs/stage1_passed ]]; then pilots=0; fi
    if (( ! tables && ! pilots )); then
        echo "Stage 1 has passed already. Next: bash scripts/sherlock.sh followup rest"
        exit 0
    fi
else
    for needed in texts_years_1991_2015.json pilot/1976/PASS.json abstracts/texts_complete.json \
        abstracts/pilot/1976/PASS.json abstracts/logs/stage1_passed; do
        if [[ ! -s $needed ]]; then
            echo "Missing $needed. Stage 1 has to pass first: bash scripts/sherlock.sh followup test" >&2
            exit 1
        fi
    done
    descriptions=1
    abstracts=1
    if [[ -s scores_tasks_120_319.json ]]; then descriptions=0; fi
    if [[ -s abstracts/scores_complete.json ]]; then abstracts=0; fi
    if (( ! descriptions && ! abstracts )); then
        echo "Both span audits have passed. Nothing is left to submit."
        exit 0
    fi
    if (( descriptions )) && [[ -z ${TASKS:-} ]] && started scored 1991 2015; then
        echo "Description scoring has run here before. Name the tasks that are left, for example" >&2
        echo "  TASKS=131,140-143 bash scripts/sherlock.sh followup rest" >&2
        exit 1
    fi
    if (( abstracts )) && [[ -z ${ABSTRACT_YEARS:-} ]] && started abstracts/scored 1977 2024; then
        echo "Abstract scoring has run here before. Name the grant years that are left, for example" >&2
        echo "  ABSTRACT_YEARS=7,20-22 bash scripts/sherlock.sh followup rest" >&2
        exit 1
    fi
fi

# The job names are those of scripts/followup.sh, so that launcher also refuses
# to start while jobs of this one are queued or running.
names=c15d_years,c15d_text,c15d_pilot,c15d_score,c15d_check,c15a_build,c15a_pilot,c15a_score,c15a_check
queued=$(squeue --me -h -n "$names" -o %F | sort -u | tr '\n' ' ')
if [[ -n ${queued// /} && -z ${ALLOW_SECOND_LAUNCH:-} ]]; then
    echo "Follow-up jobs are already queued or running: $queued" >&2
    echo "Look at squeue --me before launching again." >&2
    exit 1
fi

base=(--parsable --chdir="$PWD" --output=logs/%x_%A_%a.out --error=logs/%x_%A_%a.err
    --kill-on-invalid-dep=yes --requeue --open-mode=append)
if [[ -n ${MAIL_TO:-} ]]; then base+=(--mail-user="$MAIL_TO" --mail-type=BEGIN,END,FAIL); fi
cpu=(--partition="$CPU_PARTITION" --cpus-per-task=2 --mem=16G)
# One GPU per job: the scoring launcher refuses any other count.
gpu=(--partition="$GPU_PARTITION" -G 1 --constraint="$GPU_CONSTRAINT" --gpu_cmode="$GPU_CMODE"
    --cpus-per-task=4 --mem=32G)

submitted=()
last=""
rehearsed=0
submit() {  # sbatch with the common options; the job ID is left in $last
    local response
    if [[ -n ${DRY_RUN:-} ]]; then
        last=$((rehearsed += 1))
        echo "DRY RUN, not submitted (stand-in job ID $last): sbatch ${base[*]} $*"
        return 0
    fi
    response=$(sbatch "${base[@]}" "$@")
    last=${response%%;*}
    if [[ ! $last =~ ^[0-9]+$ ]]; then
        echo "Unexpected answer from sbatch: $response" >&2
        return 1
    fi
    submitted+=("$last")
}
cancel_partial() {  # a chain with a missing link is of no use: take back what was submitted
    local status=$?
    if (( status != 0 && ${#submitted[@]} > 0 )); then
        echo "The launch stopped early. Cancelling the jobs it had submitted: ${submitted[*]}" >&2
        scancel "${submitted[@]}" || echo "scancel failed. Cancel them by hand: scancel ${submitted[*]}" >&2
    fi
}
trap cancel_partial EXIT

if [[ $mode == test ]]; then
    mkdir -p archives years pilot abstracts/logs abstracts/pilot
    "$PYTHON" code/roster.py
    if (( tables )); then
        submit "${cpu[@]}" -J c15d_years -t 12:00:00 scripts/sherlock_bundle.sh years 1991 2015 "$shards"
        echo "Year tables and their text audit: job $last"
    else
        echo "Year tables: built and audited already (texts_years_1991_2015.json), not submitted again."
    fi
    if (( pilots )); then
        submit "${gpu[@]}" -J c15a_pilot -t "$limit" scripts/sherlock_bundle.sh pilots
        echo "Pilots, abstract tables and the 1976 abstracts: job $last"
    else
        echo "Pilots and the 1976 abstracts: passed already, not submitted again."
    fi
    exit 0
fi

after=()
if (( descriptions )); then
    submit "${gpu[@]}" -J c15d_score -t "$GPU_TIME" --array="$tasks%$MAX_GPUS" scripts/worker.sh full "$shards"
    score=$last
    submit "${cpu[@]}" -J c15d_check -t 04:00:00 --dependency="afterok:$score" scripts/worker.sh audit scores "$shards"
    echo "Descriptions: scoring $score, audit $last"
    after=(--dependency="afterok:$last")
else
    echo "Descriptions: scored and audited already (scores_tasks_120_319.json), not submitted again."
fi
if (( abstracts )); then
    submit "${gpu[@]}" -J c15a_score -t "$limit" --array="$years%$MAX_GPUS" ${after[@]+"${after[@]}"} \
        scripts/sherlock_bundle.sh abstracts
    score=$last
    submit "${cpu[@]}" -J c15a_check -t 04:00:00 --dependency="afterok:$score" scripts/worker.sh abstracts audit
    echo "Abstracts: scoring $score, audit $last"
else
    echo "Abstracts: scored and audited already (abstracts/scores_complete.json), not submitted again."
fi
