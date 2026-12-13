#!/usr/bin/env bash
# Offline test for approval-timeout.sh. gh is replaced with a stub that prints
# $FAKE_RUNS for the list call and records each cancel call.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
cat >"$tmp/gh" <<'EOF'
#!/usr/bin/env bash
if [[ $* == *"/cancel"* ]]; then
  [[ $* == *"/runs/${FAKE_CANCEL_FAIL:-none}/"* ]] && exit 1
  echo "$*" >>"$CANCELLED"
  exit 0
fi
[[ $FAKE_RUNS == "ERROR" ]] && exit 1
printf '%s' "$FAKE_RUNS"
EOF
chmod +x "$tmp/gh"

export GITHUB_REPOSITORY=owner/repo GH_TOKEN=dummy PATH="$tmp:$PATH"
export NOW=1797163200 # 2026-12-13T12:00:00Z
runs='{"workflow_runs":[
  {"id":1,"created_at":"2026-12-13T11:00:00Z"},
  {"id":2,"created_at":"2026-12-13T10:59:59Z"},
  {"id":3,"created_at":"2026-12-13T11:30:00Z"},
  {"id":4,"created_at":"2026-12-13T08:00:00Z"}]}'

failures=0
check() { # expected-exit name runs-json expected-cancelled-ids
  local want=$1 name=$2 got=0 ids
  export CANCELLED="$tmp/cancelled.$name" FAKE_RUNS=$3
  : >"$CANCELLED"
  "$here/approval-timeout.sh" >"$tmp/out" 2>&1 || got=$?
  ids=$(sed -E 's|.*/runs/([0-9]+)/cancel.*|\1|' "$CANCELLED" | tr '\n' ' ')
  if [[ $got == "$want" || ($want != 0 && $got != 0) ]] && [[ $ids == "$4" ]]; then
    echo "ok   $name: $(tr '\n' ';' <"$tmp/out")"
  else
    echo "FAIL $name (exit $got, cancelled '$ids', want '$4')"; failures=$((failures + 1))
  fi
}

check 0 "60:00 kept, 60:01 and older cancelled, 30 min kept" "$runs" "2 4 "
check 0 "nothing waiting" '{"workflow_runs":[]}' ""
check 1 "list call fails" "ERROR" ""
FAKE_CANCEL_FAIL=2 check 1 "cancel call fails" "$runs" ""
grep -qxF "cancelled run 2, waiting 60 min" <(FAKE_RUNS=$runs CANCELLED=/dev/null "$here/approval-timeout.sh") ||
  { echo "FAIL output line"; failures=$((failures + 1)); }

if ((failures)); then echo "$failures failure(s)"; exit 1; fi
echo "all passed"
