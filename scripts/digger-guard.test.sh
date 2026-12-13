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
