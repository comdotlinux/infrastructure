#!/usr/bin/env bash
# Offline test for approval-timeout.sh. gh is replaced with a stub that checks the
# request paths, prints $FAKE_RUNS for the list call, reports each run as `waiting`
# (or `in_progress` for $FAKE_STARTED) and records each cancel call.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
cat >"$tmp/gh" <<'EOF'
#!/usr/bin/env bash
runs=repos/owner/repo/actions/runs
case "$*" in
  "api --paginate repos/owner/repo/actions/workflows/digger_workflow.yml/runs?status=waiting&per_page=100")
    [[ $FAKE_RUNS == "ERROR" ]] && exit 1
    printf '%s' "$FAKE_RUNS" ;;
  "api -X POST $runs/"*/cancel)
    id=${4#"$runs/"}; id=${id%/cancel}
    [[ $id == "${FAKE_CANCEL_FAIL:-none}" ]] && exit 1
    echo "$id" >>"$CANCELLED" ;;
  "api $runs/"*)
    [[ $2 == "$runs/${FAKE_STARTED:-none}" ]] && echo '{"status":"in_progress"}' || echo '{"status":"waiting"}' ;;
  *) echo "unexpected gh call: $*" >&2; exit 3 ;;
esac
EOF
chmod +x "$tmp/gh"

export GITHUB_REPOSITORY=owner/repo GH_TOKEN=dummy PATH="$tmp:$PATH"
export NOW=1797163200 # 2026-12-13T12:00:00Z
run() { printf '{"id":%s,"created_at":"%s","run_started_at":"%s"}' "$1" "$2" "${3:-$2}"; }
# Two pages, as gh api --paginate prints them.
runs="{\"workflow_runs\":[$(run 1 2026-12-13T11:00:00Z),$(run 2 2026-12-13T10:59:59Z)]}
{\"workflow_runs\":[$(run 3 2026-12-13T11:30:00Z),$(run 4 2026-12-13T08:00:00Z),$(run 5 2026-12-13T08:00:00Z 2026-12-13T11:30:00Z)]}"

failures=0
n=0
check() { # expected-exit name runs-json expected-cancelled-ids
  local want=$1 name=$2 got=0 ids
  n=$((n + 1))
  export CANCELLED="$tmp/cancelled.$n" FAKE_RUNS=$3
  : >"$CANCELLED"
  "$here/approval-timeout.sh" >"$tmp/out" 2>&1 || got=$?
  ids=$(tr '\n' ' ' <"$CANCELLED")
  if [[ $got == "$want" ]] && [[ $ids == "$4" ]]; then
    echo "ok   $name: $(tr '\n' ';' <"$tmp/out")"
  else
    echo "FAIL $name (exit $got, cancelled '$ids', want '$4')"; failures=$((failures + 1))
  fi
}

check 0 "60:00 kept, 60:01 and older cancelled, 30 min kept, re-run of old run cancelled, both pages" "$runs" "2 4 5 "
check 0 "nothing waiting" '{"workflow_runs":[]}' ""
check 1 "list call fails" "ERROR" ""
FAKE_STARTED=2 check 0 "run approved between list and cancel is kept" "$runs" "4 5 "
FAKE_CANCEL_FAIL=2 check 1 "failed cancel does not stop the next one" "$runs" "4 5 "
grep -qxF "cancel 2 failed" "$tmp/out" || { echo "FAIL failed cancel message"; failures=$((failures + 1)); }
grep -qxF "cancelled run 2, waiting 60 min" <(FAKE_RUNS=$runs CANCELLED=/dev/null "$here/approval-timeout.sh") ||
  { echo "FAIL output line"; failures=$((failures + 1)); }

if ((failures)); then echo "$failures failure(s)"; exit 1; fi
echo "all passed"
