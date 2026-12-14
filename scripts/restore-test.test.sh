#!/usr/bin/env bash
# Offline test for restore-test.sh. ssh is a stub: it parses the remote command as the
# remote shell would, logs it, saves what is piped to `kubectl apply -f -`, and answers
# get, wait, exec and delete from FAKE_* variables.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
log="$tmp/log"
mkdir -p "$tmp/bin" "$tmp/conf" "$log"
echo 'export ARM1_SSH=owner@arm-1.example.org' >"$tmp/conf/arm-1.vars"

cat >"$tmp/bin/ssh" <<'EOF'
#!/usr/bin/env bash
cmd=${!#}
eval "a=($cmd)"
printf '%s\n' "${a[*]}" >>"$LOG/remote"
[[ ${a[*]:0:6} == "sudo -n k3s kubectl -n authentik" ]] || { echo "ssh stub: unexpected $cmd" >&2; exit 1; }
set -- "${a[@]:6}"
case "$*" in
  "get cluster authentik-db-restore-test --ignore-not-found -o name") [[ -z ${FAKE_TEST_CLUSTER:-} ]] || echo "$FAKE_TEST_CLUSTER" ;;
  "get cluster authentik-db -o jsonpath={.spec.imageName}") printf '%s' "$FAKE_IMAGE" ;;
  "apply -f -") cat >"$LOG/manifest" ;;
  "wait cluster/authentik-db-restore-test --for=condition=Ready --timeout=1200s") [[ -z ${FAKE_WAIT_FAIL:-} ]] ;;
  "get cluster authentik-db-restore-test -o jsonpath={.status.phase}") printf '%s' "${FAKE_PHASE-Cluster in healthy state}" ;;
  "exec authentik-db-restore-test-1 -c postgres -- psql -d authentik -At -v ON_ERROR_STOP=1 -c "*)
    # FAKE_PSQL_FAIL: how many calls fail first (the pod restarting).
    echo x >>"$LOG/psql.calls"
    (($(wc -l <"$LOG/psql.calls") > ${FAKE_PSQL_FAIL:-0})) && printf '%s\n' "$FAKE_PSQL" ;;
  "get pvc -l cnpg.io/cluster=authentik-db-restore-test -o name") [[ -z ${FAKE_SSH_FAIL_PVC:-} ]] || exit 255
    [[ -z ${FAKE_PVC:-} ]] || echo "$FAKE_PVC" ;;
  "get networkpolicy authentik-db-restore-test-ingress --ignore-not-found -o name") [[ -z ${FAKE_POLICY:-} ]] || echo "$FAKE_POLICY" ;;
  "get cluster authentik-db-restore-test --ignore-not-found") echo "NAME AGE" ;;
  "get pods -l cnpg.io/cluster=authentik-db-restore-test") echo "NAME READY" ;;
  "delete --ignore-not-found "*) echo "$*" >>"$LOG/deleted" ;;
  *) echo "ssh stub: unexpected kubectl $*" >&2; exit 1 ;;
esac
EOF
chmod +x "$tmp/bin/ssh"

export PATH="$tmp/bin:$PATH" LOG="$log" INFRA_CONFIG_DIR="$tmp/conf"
export RESTORE_TEST_PAUSE=0
export FAKE_IMAGE='ghcr.io/cloudnative-pg/postgresql:18.7-standard-trixie@sha256:0123abcd'
failures=0
fail() { echo "FAIL $*"; failures=$((failures + 1)); }
ok() { echo "ok   $*"; }
n=0
run() { # expected-exit name args...: runs the script with a fresh log, output in $out
  local want=$1 name=$2 got=0
  shift 2
  n=$((n + 1))
  mkdir "$tmp/old.$n" && mv "$log" "$tmp/old.$n/" && mkdir "$log"
  out=$("$here/restore-test.sh" "$@" 2>&1) || got=$?
  if [[ $got == "$want" ]]; then ok "$name (exit $got)"; else fail "$name: exit $got, want $want"; echo "$out"; fi
}
has() { grep -q -- "$2" "$1" 2>/dev/null || fail "$3"; }
hasnt() { ! grep -q -- "$2" "$1" 2>/dev/null || fail "$3"; }

# --- start ---
run 0 "start applies the manifest" start
m=$log/manifest
has "$m" "^  name: authentik-db-restore-test$" "start: test cluster name"
has "$m" "^  imageName: $FAKE_IMAGE$" "start: imageName read from the live cluster"
has "$m" "barmanObjectName: authentik-backups" "start: barmanObjectName"
has "$m" "serverName: authentik-db$" "start: serverName authentik-db"
has "$m" "storageClass: local-path" "start: local-path storage"
has "$m" "cnpg.io/cluster: authentik-db-restore-test" "start: network policy selects the test cluster"
hasnt "$m" "isWALArchiver" "start: manifest must have no WAL archiver"
hasnt "$m" "^  plugins:" "start: manifest must have no .spec.plugins"
hasnt "$m" "ScheduledBackup" "start: manifest must have no ScheduledBackup"
hasnt "$m" "^  name: authentik-db$" "start: manifest must not name the live cluster"
hasnt "$m" "app.kubernetes.io/name: authentik$" "start: authentik pods must not get access"
hasnt "$log/remote" "authentik-db \(apply\|delete\|patch\|edit\)" "start: live cluster only read"

FAKE_TEST_CLUSTER=cluster.postgresql.cnpg.io/authentik-db-restore-test run 1 "start refuses an existing test cluster" start
[[ ! -e $log/manifest ]] || fail "start applied although the test cluster exists"
FAKE_IMAGE='bad image; rm' run 1 "start refuses an odd imageName" start
[[ ! -e $log/manifest ]] || fail "start applied with an odd imageName"

# --- check ---
export FAKE_TEST_CLUSTER=cluster.postgresql.cnpg.io/authentik-db-restore-test
FAKE_PSQL='1|3|1|f|2|2026-12-14 03:00:00+00' run 0 "check passes" check
grep -q '^PASS' <<<"$out" || fail "check: no PASS line"
FAKE_PSQL='0|3|1|f|2|none' run 1 "check fails without akadmin" check
FAKE_PSQL='1|3|0|f|2|none' run 1 "check fails without a TOTP device" check
FAKE_PSQL='1|3|1|t|1|none' run 1 "check fails while in recovery" check
FAKE_PSQL='' run 1 "check fails on empty output" check
FAKE_PSQL='1|3|1|f|2|none' FAKE_PSQL_FAIL=2 run 0 "check retries while the pod restarts" check
[[ $(wc -l <"$log/psql.calls") == 3 ]] || fail "check: expected 3 psql calls"
FAKE_PSQL='1|3|1|f|2|none' FAKE_PSQL_FAIL=5 run 1 "check fails when psql fails 5 times" check
[[ $(wc -l <"$log/psql.calls") == 5 ]] || fail "check: expected 5 psql calls"
FAKE_PHASE='Setting up primary' run 1 "check fails when never healthy" check
FAKE_TEST_CLUSTER='' run 1 "check without the test cluster" check
grep -q 'test cluster not found, run restore-test-start first' <<<"$out" || fail "check: no not-found message"
grep -q ' wait ' "$log/remote" 2>/dev/null && fail "check waited without a test cluster"
FAKE_WAIT_FAIL=1 run 1 "check fails when not Ready" check
grep -q '^FAIL' <<<"$out" || fail "check: no FAIL line when not Ready"

# --- status ---
run 0 "status" status

# --- clean ---
export FAKE_TEST_CLUSTER=cluster.postgresql.cnpg.io/authentik-db-restore-test
export FAKE_PVC=persistentvolumeclaim/authentik-db-restore-test-1
export FAKE_POLICY=networkpolicy.networking.k8s.io/authentik-db-restore-test-ingress
run 0 "clean without --yes" clean
[[ ! -e $log/deleted ]] || fail "clean without --yes deleted something"
grep -q "persistentvolumeclaim/authentik-db-restore-test-1" <<<"$out" || fail "clean: PVC not listed"
run 1 "clean refuses other arguments" clean --force
run 0 "clean --yes" clean --yes
[[ $(<"$log/deleted") == "delete --ignore-not-found $FAKE_TEST_CLUSTER $FAKE_PVC $FAKE_POLICY" ]] ||
  fail "clean --yes: deleted $(<"$log/deleted")"
FAKE_PVC=persistentvolumeclaim/authentik-db-1 run 1 "clean refuses the live PVC" clean --yes
[[ ! -e $log/deleted ]] || fail "clean deleted after refusing"
FAKE_TEST_CLUSTER=cluster.postgresql.cnpg.io/authentik-db run 1 "clean refuses the live cluster" clean --yes
[[ ! -e $log/deleted ]] || fail "clean deleted the live cluster"
FAKE_SSH_FAIL_PVC=1 run 1 "clean stops when a listing fails" clean --yes
[[ ! -e $log/deleted ]] || fail "clean deleted after a failed listing"
FAKE_TEST_CLUSTER='' FAKE_PVC='' FAKE_POLICY='' run 0 "clean with nothing left" clean --yes
[[ ! -e $log/deleted ]] || fail "clean deleted with nothing left"

run 1 "unknown subcommand" restore

echo "$failures failure(s)"
exit "$failures"
