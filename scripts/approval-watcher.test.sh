#!/usr/bin/env bash
# Offline test for approval-watcher.sh. gh and date are replaced with stubs. Each
# pending_deployments call takes the next word of $FAKE_SEQ (the last word repeats):
# a number N returns N pending deployments, ERR fails the call, BAD returns invalid
# JSON. Each call also moves the fake clock 60 seconds on, so a run that stays pending
# reaches the 60-minute limit on call 60. Cancel calls are recorded.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
cat >"$tmp/gh" <<'EOF'
#!/usr/bin/env bash
run=repos/owner/repo/actions/runs/42
case "$*" in
  "api $run/pending_deployments")
    calls=$(($(cat "$CALLS") + 1)); echo "$calls" >"$CALLS"
    echo $((calls * 60)) >"$CLOCK"
    read -ra seq <<<"$FAKE_SEQ"
    word=${seq[calls - 1]:-${seq[-1]}}
    case $word in
      ERR) exit 1 ;;
      BAD) echo '{"message": "EVIL'; exit 0 ;;
    esac
    printf '['
    for ((i = 0; i < word; i++)); do
      ((i)) && printf ','
      printf '{"environment":{"name":"EVIL title"},"wait_timer":0,"current_user_can_approve":false,"reviewers":[]}'
    done
    echo ']' ;;
  "api -X POST $run/cancel")
    [[ -n ${FAKE_CANCEL_FAIL:-} ]] && exit 1
    echo 42 >>"$CANCELLED" ;;
  *) echo "unexpected gh call: $*" >&2; exit 3 ;;
esac
EOF
cat >"$tmp/date" <<'EOF'
#!/usr/bin/env bash
cat "$CLOCK"
EOF
chmod +x "$tmp/gh" "$tmp/date"

export GITHUB_REPOSITORY=owner/repo GITHUB_RUN_ID=42 GH_TOKEN=dummy PATH="$tmp:$PATH"
export WATCH_INTERVAL=0

failures=0
n=0
check() { # expected-exit expected-calls expected-cancelled name sequence
  local want=$1 calls=$2 cancelled=$3 name=$4 got=0
  n=$((n + 1))
  export FAKE_SEQ=$5 CALLS="$tmp/calls.$n" CLOCK="$tmp/clock.$n" CANCELLED="$tmp/cancelled.$n"
  echo 0 >"$CALLS"; echo 0 >"$CLOCK"; : >"$CANCELLED"
  "$here/approval-watcher.sh" >"$tmp/out.$n" 2>&1 || got=$?
  if [[ $got == "$want" ]] && [[ $(cat "$CALLS") == "$calls" ]] && [[ $(cat "$CANCELLED") == "$cancelled" ]] &&
    ! grep -q EVIL "$tmp/out.$n"; then
    echo "ok   $name: $(sort -u "$tmp/out.$n" | tr '\n' ';')"
  else
    echo "FAIL $name (exit $got, calls $(cat "$CALLS"), cancelled '$(cat "$CANCELLED")')"
    cat "$tmp/out.$n"
    failures=$((failures + 1))
  fi
}

check 0 2 "" "nothing pending at the first two ticks (approved or skipped)" "0"
check 0 60 42 "empty first answer, then pending: cancelled at the hour" "0 1"
check 0 2 "" "empty first answer, then empty: done after two calls" "0 0"
check 0 3 "" "approved after 2 minutes" "1 1 0"
check 0 60 42 "still pending at 60 minutes: cancelled" "1"
check 0 60 42 "two pending environments, cancelled" "2"
check 0 3 "" "API errors, then approved: nothing cancelled" "ERR BAD 0"
check 0 60 42 "API errors mid-way, pending at the limit: cancelled" "1 ERR BAD 1"
check 1 60 "" "unknown at the limit: fails, nothing cancelled" "1 1 ERR"
check 1 60 "" "invalid JSON throughout: fails, nothing cancelled" "BAD"
FAKE_CANCEL_FAIL=1 check 1 60 "" "cancel call fails: exit 1" "1"
grep -qxF "cancelled run 42, waiting 60 min" "$tmp/out.5" || { echo "FAIL output line"; failures=$((failures + 1)); }
grep -qxF "state still unknown after 60 min, nothing cancelled" "$tmp/out.9" ||
  { echo "FAIL unknown message"; failures=$((failures + 1)); }

if ((failures)); then echo "$failures failure(s)"; exit 1; fi
echo "all passed"
