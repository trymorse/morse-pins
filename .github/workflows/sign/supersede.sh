#!/usr/bin/env bash
set -euo pipefail
# why: job-level cancel-in-progress on a fail-fast: false matrix cancels only one round, letting
# the older run's next round cancel the newer run; cancelling older runs whole prevents ping-pong.
for status in in_progress queued; do
  runs=$(gh api "repos/$GITHUB_REPOSITORY/actions/workflows/sign.yml/runs?branch=main&status=$status&per_page=100" \
    --jq ".workflow_runs[] | select(.run_number < $GITHUB_RUN_NUMBER and .id != $GITHUB_RUN_ID) | .id") || {
    echo "::warning::could not list $status sign.yml runs to supersede"
    continue
  }
  for run_id in $runs; do
    [ -n "$run_id" ] || continue
    echo "cancelling older sign.yml run $run_id before keep-alive starts"
    gh api -X POST "repos/$GITHUB_REPOSITORY/actions/runs/$run_id/cancel" >/dev/null ||
      echo "::warning::could not cancel older sign.yml run $run_id"
  done
done
