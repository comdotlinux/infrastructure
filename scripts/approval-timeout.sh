#!/usr/bin/env bash
# Cancels Digger Workflow runs in status `waiting` (waiting for the owner's
# `production` approval) that started more than 60 minutes ago (run_started_at, so a
# re-run gets a fresh hour). GitHub itself waits up to 30 days, and the guard job
# checked the pull request head only when the run started. A token can cancel a run,
# not reject a review: after a cancel, comment `digger plan` or `digger apply` again.
# Needs GH_TOKEN with actions: write.
set -euo pipefail

now=${NOW:-$(date +%s)} # NOW (epoch seconds) is set only by the self-test
# --paginate prints one JSON object per page; jq reads each as a separate input.
runs=$(gh api --paginate "repos/$GITHUB_REPOSITORY/actions/workflows/digger_workflow.yml/runs?status=waiting&per_page=100" |
  jq -r '.workflow_runs[] | "\(.id) \(.run_started_at | fromdateiso8601)"')

status=0
while read -r id started; do
  [[ -n $id ]] || continue
  age=$((now - started))
  ((age > 3600)) || continue
  # Cancel also stops a run in progress, so skip runs approved since the list call.
  # A small window remains between this check and the cancel.
  [[ $(gh api "repos/$GITHUB_REPOSITORY/actions/runs/$id" | jq -r .status) == waiting ]] || continue
  if gh api -X POST "repos/$GITHUB_REPOSITORY/actions/runs/$id/cancel" >/dev/null; then
    echo "cancelled run $id, waiting $((age / 60)) min"
  else
    echo "cancel $id failed" >&2
    status=1
  fi
done <<<"$runs"
exit "$status"
