#!/usr/bin/env bash
# Cancels Digger Workflow runs in status `waiting` (waiting for the owner's
# `production` approval) that were created more than 60 minutes ago. GitHub itself
# waits up to 30 days, and the guard job checked the pull request head only when the
# run started. A token can cancel a run, not reject a review: after a cancel, comment
# `digger plan` or `digger apply` again. Needs GH_TOKEN with actions: write.
set -euo pipefail

now=${NOW:-$(date +%s)} # NOW (epoch seconds) is set only by the self-test
runs=$(gh api "repos/$GITHUB_REPOSITORY/actions/workflows/digger_workflow.yml/runs?status=waiting&per_page=100" |
  jq -r '.workflow_runs[] | "\(.id) \(.created_at | fromdateiso8601)"')

while read -r id created; do
  [[ -n $id ]] || continue
  age=$((now - created))
  ((age > 3600)) || continue
  gh api -X POST "repos/$GITHUB_REPOSITORY/actions/runs/$id/cancel" >/dev/null
  echo "cancelled run $id, waiting $((age / 60)) min"
done <<<"$runs"
