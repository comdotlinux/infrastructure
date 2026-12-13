#!/usr/bin/env bash
# Masks the credentials in the Digger job spec before any step puts the spec into its
# `env:`, which GitHub prints in the public log. Masks apply to the rest of this job.
#
# Masked (Digger v0.6.157, libs/spec/models.go and libs/scheduler/json_models.go):
#   backend_job_token and backend_hostname, under .backend and .job, plus the bare host
#   of backend_hostname; .variables[].value where is_secret is true.
# Fails closed when the spec, the job token or the backend hostname is missing.
#
# Input: GITHUB_EVENT_PATH (workflow_dispatch event; the spec is `.inputs.spec`).
set -euo pipefail

fail() { echo "digger-mask: $*" >&2; exit 1; }

: "${GITHUB_EVENT_PATH:?GITHUB_EVENT_PATH is not set}"
spec=$(jq -er '.inputs.spec | strings' "$GITHUB_EVENT_PATH") || fail "event has no inputs.spec"
n=$(jq '[.backend.backend_job_token, .backend.backend_hostname | strings | select(. != "")] | length' \
  <<<"$spec" 2>/dev/null) || fail "spec is not JSON"
[[ "$n" == 2 ]] || fail "spec lacks the backend job token or hostname"

values=$(jq -r '
  [ .backend.backend_job_token, .backend.backend_hostname,
    .job.backend_job_token, .job.backend_hostname,
    (.backend.backend_hostname | sub("^[a-z]+://"; "") | sub("[/:].*$"; "")),
    ((.variables // [])[] | select(.is_secret == true) | .value) ]
  | map(strings | select(. != "")) | unique | .[]' <<<"$spec") || fail "could not read the spec"

# One mask per line, so multi-line secret values are covered line by line.
while IFS= read -r line; do
  if [[ -n "$line" ]]; then echo "::add-mask::$line"; fi
done <<<"$values"
echo "digger-mask: spec credentials masked"
