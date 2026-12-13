#!/usr/bin/env bash
# Refuses Digger jobs unless the Digger GitHub App (or the owner) started the run and the
# owner requested the job for a pull request from a branch of this repository, at the
# pull request's current head commit. Runs in its own job,
# with no secret and no environment, before the Digger job. Fails closed: anything
# unexpected exits non-zero.
#
# Inputs (environment):
#   GITHUB_EVENT_PATH        workflow_dispatch event; the spec is `.inputs.spec` (JSON
#                            written by the Digger backend). Read from the file, not from
#                            `env:`, because GitHub prints a step's env in the public log.
#   GITHUB_REPOSITORY        owner/name of this repository (set by GitHub Actions)
#   GITHUB_REPOSITORY_OWNER  owner login (set by GitHub Actions); the only allowed requester
#   GITHUB_TRIGGERING_ACTOR  account that started this run (set by GitHub Actions)
#   DIGGER_APP_BOT           repository variable: login of the Digger App's bot,
#                            `<slug>[bot]`; the backend dispatches runs as that bot
#   GH_TOKEN                 the job's own github.token, read access to pull requests
#   GITHUB_API_URL           optional, defaults to https://api.github.com
#
# Spec fields used (Digger v0.6.157, libs/spec/models.go and libs/scheduler/json_models.go):
#   .vcs.repo_full_name        VcsSpec.RepoFullname
#   .job.pullRequestNumber     JobJson.PullRequestNumber (*int, null for non-PR jobs)
#   .job.requestedBy           JobJson.RequestedBy: sender of the pull request event or
#                              author of the `digger` comment; empty for jobs without a
#                              GitHub user (for example drift runs)
#   .job.commit, .job.branch   JobJson.Commit / Branch: head SHA and head ref of the PR
set -euo pipefail

fail() { echo "digger-guard: $*" >&2; exit 1; }

: "${GITHUB_EVENT_PATH:?GITHUB_EVENT_PATH is not set}"
: "${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is not set}"
: "${GITHUB_REPOSITORY_OWNER:?GITHUB_REPOSITORY_OWNER is not set}"
: "${GH_TOKEN:?GH_TOKEN is not set}"
: "${GITHUB_TRIGGERING_ACTOR:?GITHUB_TRIGGERING_ACTOR is not set}"
: "${DIGGER_APP_BOT:?DIGGER_APP_BOT is not set (repository variable, see docs/pipeline.md)}"
api="${GITHUB_API_URL:-https://api.github.com}"

[[ "$GITHUB_TRIGGERING_ACTOR" == "$DIGGER_APP_BOT" || "$GITHUB_TRIGGERING_ACTOR" == "$GITHUB_REPOSITORY_OWNER" ]] \
  || fail "run started by '$GITHUB_TRIGGERING_ACTOR', not by '$DIGGER_APP_BOT' or '$GITHUB_REPOSITORY_OWNER'"

spec=$(jq -er '.inputs.spec | strings' "$GITHUB_EVENT_PATH") \
  || fail "event has no inputs.spec"

spec_repo=$(jq -er '.vcs.repo_full_name | strings' <<<"$spec") \
  || fail "spec has no .vcs.repo_full_name"
[[ "$spec_repo" == "$GITHUB_REPOSITORY" ]] \
  || fail "spec repository '$spec_repo' is not '$GITHUB_REPOSITORY'"

requester=$(jq -er '.job.requestedBy | strings | select(. != "")' <<<"$spec") \
  || fail "spec has no .job.requestedBy"
[[ "$requester" == "$GITHUB_REPOSITORY_OWNER" ]] \
  || fail "job requested by '$requester', only '$GITHUB_REPOSITORY_OWNER' may run Digger jobs"

pr=$(jq -er '.job.pullRequestNumber | numbers' <<<"$spec") \
  || fail "spec has no .job.pullRequestNumber (only pull request jobs are allowed)"
[[ "$pr" =~ ^[1-9][0-9]*$ ]] || fail "pull request number '$pr' is not a positive integer"
commit=$(jq -er '.job.commit | strings | select(. != "")' <<<"$spec") \
  || fail "spec has no .job.commit"
branch=$(jq -er '.job.branch | strings | select(. != "")' <<<"$spec") \
  || fail "spec has no .job.branch"

pr_json=$(curl -fsS --max-time 30 \
  -H "Authorization: Bearer $GH_TOKEN" \
  -H "Accept: application/vnd.github+json" \
  "$api/repos/$GITHUB_REPOSITORY/pulls/$pr") \
  || fail "GitHub API request for pull request #$pr failed"

head_repo=$(jq -er '.head.repo.full_name | strings' <<<"$pr_json") \
  || fail "pull request #$pr has no head repository (deleted fork?)"
base_repo=$(jq -er '.base.repo.full_name | strings' <<<"$pr_json") \
  || fail "pull request #$pr has no base repository"
head_sha=$(jq -er '.head.sha | strings' <<<"$pr_json") \
  || fail "pull request #$pr has no head SHA"
head_ref=$(jq -er '.head.ref | strings' <<<"$pr_json") \
  || fail "pull request #$pr has no head ref"

[[ "$base_repo" == "$GITHUB_REPOSITORY" ]] \
  || fail "pull request #$pr targets '$base_repo', not '$GITHUB_REPOSITORY'"
[[ "$head_repo" == "$GITHUB_REPOSITORY" ]] \
  || fail "pull request #$pr comes from '$head_repo', not '$GITHUB_REPOSITORY'; fork pull requests are refused"
[[ "$commit" == "$head_sha" ]] \
  || fail "spec commit '$commit' is not the head '$head_sha' of pull request #$pr"
[[ "$branch" == "$head_ref" ]] \
  || fail "spec branch '$branch' is not the head branch '$head_ref' of pull request #$pr"

echo "digger-guard: pull request #$pr ($head_ref at $head_sha) requested by $requester, allowed"
