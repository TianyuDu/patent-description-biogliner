#!/usr/bin/env bash
# Job script: run several of Patrick's worker steps one after another inside one
# Slurm job. Sherlock requires automated tools to bundle short tasks so that a
# job's work lasts at least ten minutes (/etc/agents/AGENTS.md, rule 10).
# scripts/sherlock_followup.sh submits it with the checkout as working directory.
# Every step is an unchanged scripts/worker.sh call, and the first one that
# fails ends the job with that error.
#
#   sherlock_bundle.sh years 1991 2015 120-319   year tables 1991-2015, then their text audit
#   sherlock_bundle.sh pilots                    description pilot, abstract tables and their
#                                                text audit, abstract pilot, then the eight
#                                                abstract scoring tasks of grant year 1976
#   sherlock_bundle.sh abstracts                 the eight abstract scoring tasks of one grant
#                                                year: 1976 + the job's array index
#
# The abstract tasks of a grant year are numbered 8 x index to 8 x index + 7,
# as in scripts/followup.sh. After a preemption a job starts again from its
# first step; finished year tables and finished row groups are checked and
# skipped by Patrick's code, at the cost of starting each step once more.
set -euo pipefail

year_tasks() {  # $1 = grant year counted from 1976
    local shard
    for shard in 0 1 2 3 4 5 6 7; do
        SLURM_ARRAY_TASK_ID=$(($1 * 8 + shard)) bash scripts/worker.sh abstracts score
    done
}

case "${1:-}" in
    years)
        for year in $(seq "$2" "$3"); do
            bash scripts/worker.sh year "$year"
        done
        bash scripts/worker.sh audit texts "$4" ;;
    pilots)
        bash scripts/worker.sh pilot
        # The abstract text receipt is written last, once the tables passed their audit.
        if [[ ! -s abstracts/texts_complete.json ]]; then
            bash scripts/worker.sh abstracts build
        fi
        bash scripts/worker.sh abstracts pilot
        year_tasks 0
        # Tells scripts/sherlock_followup.sh that every step above has passed.
        date > abstracts/logs/stage1_passed ;;
    abstracts)
        year_tasks "${SLURM_ARRAY_TASK_ID:?Submit this step as an array job, one grant year per index}" ;;
    *)
        echo "Usage: see the header of scripts/sherlock_bundle.sh" >&2
        exit 2 ;;
esac
