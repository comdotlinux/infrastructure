#!/usr/bin/env bash
# Refuses Digger jobs for pull requests whose head branch lives outside this repository
# (forks). Runs as the first step of the Digger job, before any secret is in the
# environment. Fails closed: anything unexpected exits non-zero.
#
# Inputs (environment):
#   DIGGER_SPEC        the workflow_dispatch `spec` input (JSON written by the Digger backend)
#   GITHUB_REPOSITORY  owner/name of this repository (set by GitHub Actions)
#   GH_TOKEN           the job's own github.token, read access to pull requests
#   GITHUB_API_URL     optional, defaults to https://api.github.com
#
# Spec fields used (Digger v0.6.157, libs/spec/models.go and libs/scheduler/json_models.go):
#   .vcs.repo_full_name        VcsSpec.RepoFullname
#   .job.pullRequestNumber     JobJson.PullRequestNumber (*int, null for non-PR jobs)
set -euo pipefail

fail() { echo "digger-guard: $*" >&2; exit 1; }

: "${DIGGER_SPEC:?DIGGER_SPEC is not set}"
: "${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is not set}"
: "${GH_TOKEN:?GH_TOKEN is not set}"
api="${GITHUB_API_URL:-https://api.github.com}"

spec_repo=$(jq -er '.vcs.repo_full_name | strings' <<<"$DIGGER_SPEC") \
  || fail "spec has no .vcs.repo_full_name"
[[ "$spec_repo" == "$GITHUB_REPOSITORY" ]] \
  || fail "spec repository '$spec_repo' is not '$GITHUB_REPOSITORY'"

pr=$(jq -er '.job.pullRequestNumber | numbers' <<<"$DIGGER_SPEC") \
  || fail "spec has no .job.pullRequestNumber (only pull request jobs are allowed)"
[[ "$pr" =~ ^[1-9][0-9]*$ ]] || fail "pull request number '$pr' is not a positive integer"

pr_json=$(curl -fsS --max-time 30 \
  -H "Authorization: Bearer $GH_TOKEN" \
  -H "Accept: application/vnd.github+json" \
  "$api/repos/$GITHUB_REPOSITORY/pulls/$pr") \
  || fail "GitHub API request for pull request #$pr failed"

head_repo=$(jq -er '.head.repo.full_name | strings' <<<"$pr_json") \
  || fail "pull request #$pr has no head repository (deleted fork?)"
base_repo=$(jq -er '.base.repo.full_name | strings' <<<"$pr_json") \
  || fail "pull request #$pr has no base repository"

[[ "$base_repo" == "$GITHUB_REPOSITORY" ]] \
  || fail "pull request #$pr targets '$base_repo', not '$GITHUB_REPOSITORY'"
[[ "$head_repo" == "$GITHUB_REPOSITORY" ]] \
  || fail "pull request #$pr comes from '$head_repo', not '$GITHUB_REPOSITORY'; fork pull requests are refused"

echo "digger-guard: pull request #$pr comes from $head_repo, allowed"
