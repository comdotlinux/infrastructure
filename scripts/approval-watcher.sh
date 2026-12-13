#!/usr/bin/env bash
# Runs as the `approval-watcher` job of the Digger Workflow, next to `digger-job`.
# Every 60 seconds it asks GitHub whether this run still has a deployment waiting for
# the owner's `production` approval (GET .../actions/runs/{run_id}/pending_deployments).
#   - Nothing pending any more (approved, rejected, or the gated job ended or was
#     skipped): exit 0, so the watcher never holds an approved run open. An empty
#     answer to the first call is not trusted: GitHub may not have registered the
#     approval yet (watcher and digger-job both start after the guard).
#   - Still pending 60 minutes after the watcher started: cancel this run, exit 0.
#   - API error: cancel nothing, ask again on the next tick. If the state is still
#     unknown after the 60 minutes, exit 1 without cancelling.
# The hour counts from the watcher's start, not from the run's created_at: each run
# attempt starts its own watcher, and in that attempt the guard has just checked the
# pull request head again, so a fresh hour is what that check allows.
# scripts/approval-timeout.sh (scheduled, by created_at) stays as a second net.
# Prints only fixed text and numbers: run titles and other API text can come from the
# pull request author. Needs GH_TOKEN with actions: write, GITHUB_REPOSITORY and
# GITHUB_RUN_ID.
set -euo pipefail

interval=${WATCH_INTERVAL:-60} # WATCH_INTERVAL and WATCH_LIMIT: self-test only
limit=${WATCH_LIMIT:-3600}
run="repos/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID"
start=$(date +%s)
polls=0

while :; do
  # Number of pending deployments, or empty when the call or the JSON fails.
  pending=$(gh api "$run/pending_deployments" 2>/dev/null | jq -er 'length' 2>/dev/null) || pending=""
  polls=$((polls + 1))
  if [[ $pending == 0 ]] && ((polls > 1)); then
    echo "no pending approval, watcher done"
    exit 0
  fi
  [[ -n $pending ]] || echo "pending deployments unknown (API error), retrying"
  elapsed=$(($(date +%s) - start))
  if ((elapsed >= limit)); then
    if [[ -z $pending ]]; then
      echo "state still unknown after $((elapsed / 60)) min, nothing cancelled" >&2
      exit 1
    fi
    if gh api -X POST "$run/cancel" >/dev/null 2>&1; then
      echo "cancelled run $GITHUB_RUN_ID, waiting $((elapsed / 60)) min"
      exit 0
    fi
    echo "cancel of run $GITHUB_RUN_ID failed" >&2
    exit 1
  fi
  sleep "$interval"
done
