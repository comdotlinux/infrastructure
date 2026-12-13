#!/usr/bin/env bash
# Offline test for digger-guard.sh: replaces curl with a stub that prints $FAKE_PR.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
stub=$(mktemp -d)
cat >"$stub/curl" <<'EOF'
#!/usr/bin/env bash
[[ "${FAKE_PR:-}" == "ERROR" ]] && exit 22
printf '%s' "$FAKE_PR"
EOF
chmod +x "$stub/curl"

export GITHUB_REPOSITORY=owner/repo GH_TOKEN=dummy PATH="$stub:$PATH"
same='{"head":{"repo":{"full_name":"owner/repo"}},"base":{"repo":{"full_name":"owner/repo"}}}'
fork='{"head":{"repo":{"full_name":"attacker/repo"}},"base":{"repo":{"full_name":"owner/repo"}}}'
nohead='{"head":{"repo":null},"base":{"repo":{"full_name":"owner/repo"}}}'
spec='{"vcs":{"repo_full_name":"owner/repo"},"job":{"pullRequestNumber":7}}'

failures=0
check() { # expected-exit name spec pr-json
  local want=$1 name=$2 got=0
  DIGGER_SPEC=$3 FAKE_PR=$4 "$here/digger-guard.sh" >/dev/null 2>&1 || got=$?
  if { [[ $want == 0 ]] && [[ $got == 0 ]]; } || { [[ $want != 0 ]] && [[ $got != 0 ]]; }; then
    echo "ok   $name"
  else
    echo "FAIL $name (exit $got)"; failures=$((failures + 1))
  fi
}

check 0 "same-repo pull request" "$spec" "$same"
check 1 "fork pull request" "$spec" "$fork"
check 1 "deleted fork" "$spec" "$nohead"
check 1 "API error" "$spec" "ERROR"
check 1 "API returns garbage" "$spec" "not json"
check 1 "no PR number" '{"vcs":{"repo_full_name":"owner/repo"},"job":{"pullRequestNumber":null}}' "$same"
check 1 "PR number as string" '{"vcs":{"repo_full_name":"owner/repo"},"job":{"pullRequestNumber":"7"}}' "$same"
check 1 "spec for another repo" '{"vcs":{"repo_full_name":"other/repo"},"job":{"pullRequestNumber":7}}' "$same"
check 1 "spec without vcs" '{"job":{"pullRequestNumber":7}}' "$same"
check 1 "spec not JSON" 'nonsense' "$same"

exit "$failures"
