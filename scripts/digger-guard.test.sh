#!/usr/bin/env bash
# Offline test for digger-guard.sh and digger-mask.sh. curl is replaced with a stub
# that prints $FAKE_PR; each spec is wrapped into a workflow_dispatch event file.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
cat >"$tmp/curl" <<'EOF'
#!/usr/bin/env bash
[[ "${FAKE_PR:-}" == "ERROR" ]] && exit 22
printf '%s' "$FAKE_PR"
EOF
chmod +x "$tmp/curl"

export GITHUB_REPOSITORY=owner/repo GITHUB_REPOSITORY_OWNER=owner GH_TOKEN=dummy PATH="$tmp:$PATH"
export DIGGER_APP_BOT='digger-app-1[bot]' GITHUB_TRIGGERING_ACTOR='digger-app-1[bot]'
export GITHUB_EVENT_PATH="$tmp/event.json"
sha=0123456789abcdef0123456789abcdef01234567
pr_with() { # head-repo
  printf '{"head":{"repo":{"full_name":"%s"},"sha":"%s","ref":"feature"},"base":{"repo":{"full_name":"owner/repo"}}}' "$1" "$sha"
}
same=$(pr_with owner/repo)
fork=$(pr_with attacker/repo)
nohead='{"head":{"repo":null,"sha":"'$sha'","ref":"feature"},"base":{"repo":{"full_name":"owner/repo"}}}'
job='"pullRequestNumber":7,"requestedBy":"owner","commit":"'$sha'","branch":"feature"'
spec_with() { # extra-job-fields-overriding (jq object)
  jq -nc --argjson o "$1" '{vcs:{repo_full_name:"owner/repo"},
    job:({'"$job"'} + $o),
    backend:{backend_job_token:"cli:secret-token",backend_hostname:"https://digger.example.org"},
    variables:[{name:"A",value:"plain",is_secret:false},{name:"B",value:"hidden",is_secret:true}]}'
}
spec=$(spec_with '{}')

failures=0
check() { # expected-exit name spec pr-json [script]
  local want=$1 name=$2 got=0
  if [[ $3 == "NOEVENT" ]]; then echo '{"inputs":{}}' >"$GITHUB_EVENT_PATH"
  else jq -n --arg s "$3" '{inputs:{spec:$s}}' >"$GITHUB_EVENT_PATH"; fi
  FAKE_PR=$4 "$here/${5:-digger-guard.sh}" >"$tmp/out" 2>&1 || got=$?
  if { [[ $want == 0 ]] && [[ $got == 0 ]]; } || { [[ $want != 0 ]] && [[ $got != 0 ]]; }; then
    echo "ok   $name: $(tail -n 1 "$tmp/out")"
  else
    echo "FAIL $name (exit $got)"; failures=$((failures + 1))
  fi
}

check 0 "same-repo pull request by the owner" "$spec" "$same"
check 1 "fork pull request" "$spec" "$fork"
check 1 "deleted fork" "$spec" "$nohead"
check 1 "API error" "$spec" "ERROR"
check 1 "API returns garbage" "$spec" "not json"
check 1 "no PR number" "$(spec_with '{"pullRequestNumber":null}')" "$same"
check 1 "PR number as string" "$(spec_with '{"pullRequestNumber":"7"}')" "$same"
check 1 "spec for another repo" "$(jq -c '.vcs.repo_full_name="other/repo"' <<<"$spec")" "$same"
check 1 "spec without vcs" "$(jq -c 'del(.vcs)' <<<"$spec")" "$same"
check 1 "spec not JSON" 'nonsense' "$same"
check 1 "event without spec" NOEVENT "$same"
check 1 "requester is not the owner" "$(spec_with '{"requestedBy":"someone"}')" "$same"
check 1 "requester empty" "$(spec_with '{"requestedBy":""}')" "$same"
check 1 "requester missing" "$(jq -c 'del(.job.requestedBy)' <<<"$spec")" "$same"
check 1 "commit is not the PR head" "$(spec_with '{"commit":"ffffffffffffffffffffffffffffffffffffffff"}')" "$same"
check 1 "commit empty" "$(spec_with '{"commit":""}')" "$same"
check 1 "branch is not the PR head" "$(spec_with '{"branch":"main"}')" "$same"
check 1 "branch missing" "$(jq -c 'del(.job.branch)' <<<"$spec")" "$same"
GITHUB_TRIGGERING_ACTOR=owner check 0 "run started by the owner" "$spec" "$same"
GITHUB_TRIGGERING_ACTOR=someone check 1 "run started by someone else" "$spec" "$same"
GITHUB_TRIGGERING_ACTOR='other-app[bot]' check 1 "run started by another App" "$spec" "$same"
DIGGER_APP_BOT='' check 1 "DIGGER_APP_BOT empty" "$spec" "$same"
unset DIGGER_APP_BOT; check 1 "DIGGER_APP_BOT unset" "$spec" "$same"
export DIGGER_APP_BOT='digger-app-1[bot]'
unset GITHUB_TRIGGERING_ACTOR; check 1 "triggering actor unset" "$spec" "$same"
export GITHUB_TRIGGERING_ACTOR='digger-app-1[bot]'

# Run summary for the approver. The single-quoted backticks are literal Markdown.
# shellcheck disable=SC2016
{
export GITHUB_STEP_SUMMARY="$tmp/summary"
summary_has() { # name fixed-string
  grep -qF -- "$2" "$GITHUB_STEP_SUMMARY" || { echo "FAIL summary, $1: missing '$2'"; failures=$((failures + 1)); }
}
: >"$GITHUB_STEP_SUMMARY"
check 0 "summary: plan" "$(spec_with '{"commands":["digger plan"],"projectName":"oci"}')" "$same"
summary_has plan '| Command | `digger plan` |'
summary_has plan 'Plan: reads only'
summary_has plan '| Project | `oci` |'
summary_has plan '| Pull request | #7, branch `feature` |'
: >"$GITHUB_STEP_SUMMARY"
check 0 "summary: apply" "$(spec_with '{"commands":["digger apply"],"projectName":"oci"}')" "$same"
summary_has apply 'Changes real infrastructure'
: >"$GITHUB_STEP_SUMMARY"
check 0 "summary: plan and apply" "$(spec_with '{"commands":["digger plan","digger apply"],"projectName":"oci"}')" "$same"
summary_has "plan and apply" 'Changes real infrastructure'
: >"$GITHUB_STEP_SUMMARY"
check 0 "summary: markup in the project name" "$(spec_with '{"commands":["digger plan"],"projectName":"x` | <img src=a>"}')" "$same"
summary_has markup '| Project | (not shown: unusual characters) |'
if grep -qF '<img' "$GITHUB_STEP_SUMMARY"; then echo "FAIL summary: markup written"; failures=$((failures + 1)); fi
: >"$GITHUB_STEP_SUMMARY"
check 1 "summary: refused job" "$(spec_with '{"commands":["digger plan"]}')" "$fork"
if [[ -s "$GITHUB_STEP_SUMMARY" ]]; then echo "FAIL summary: written for a refused job"; failures=$((failures + 1)); fi
unset GITHUB_STEP_SUMMARY
}

# digger-mask.sh
check 0 "mask: valid spec" "$spec" "" digger-mask.sh
for want in "::add-mask::cli:secret-token" "::add-mask::https://digger.example.org" \
  "::add-mask::digger.example.org" "::add-mask::hidden"; do
  grep -qxF -- "$want" "$tmp/out" || { echo "FAIL mask: missing $want"; failures=$((failures + 1)); }
done
if grep -qxF "::add-mask::plain" "$tmp/out"; then echo "FAIL mask: masked a non-secret variable"; failures=$((failures + 1)); fi
check 1 "mask: event without spec" NOEVENT "" digger-mask.sh
check 1 "mask: spec not JSON" 'nonsense' "" digger-mask.sh
check 1 "mask: no job token" "$(jq -c 'del(.backend.backend_job_token)' <<<"$spec")" "" digger-mask.sh
check 1 "mask: empty hostname" "$(jq -c '.backend.backend_hostname=""' <<<"$spec")" "" digger-mask.sh

exit "$failures"
