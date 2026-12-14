#!/usr/bin/env bash
# Laptop only: restore test for the authentik database. Restores the latest backup of
# the Cluster authentik-db from the ObjectStore authentik-backups into a separate
# Cluster authentik-db-restore-test in the namespace authentik, checks it with
# read-only SQL, and removes it again. Runs k3s kubectl on arm-1 over the owner's SSH
# session (ARM1_SSH from arm-1.vars, sudo without a password). Details:
# docs/authentik.md, "Restore test".
#
# Usage: scripts/restore-test.sh start          create the test cluster (refuses if it exists)
#        scripts/restore-test.sh check          wait up to 20 minutes for Ready, then
#                                               read-only checks; exit 1 on FAIL
#        scripts/restore-test.sh status         the test cluster and its pods
#        scripts/restore-test.sh clean [--yes]  list what would be deleted; delete only
#                                               with --yes
#
# The test cluster has no .spec.plugins (no WAL archiver) and no ScheduledBackup, so it
# never writes to the bucket. The live cluster is only ever read (`get`).
set -euo pipefail

die() { echo "restore-test.sh: $*" >&2; exit 1; }

conf="${INFRA_CONFIG_DIR:-$HOME/.config/infrastructure}"
[[ -r "$conf/arm-1.vars" ]] || die "missing $conf/arm-1.vars"
# shellcheck source=/dev/null
source "$conf/arm-1.vars"
: "${ARM1_SSH:?missing in arm-1.vars}"

ns=authentik
live=authentik-db
test=authentik-db-restore-test
policy=$test-ingress

# k3s kubectl in the namespace on arm-1; stdin is passed through.
pause=${RESTORE_TEST_PAUSE:-15} # seconds between retries; the test sets 0

k() { ssh -o ControlPath=none "$ARM1_SSH" "sudo -n k3s kubectl -n $(printf '%q' "$ns") $(printf '%q ' "$@")"; }

case ${1:-} in
  start)
    [[ $# == 1 ]] || die "usage: $0 start"
    found=$(k get cluster "$test" --ignore-not-found -o name) || die "could not read the clusters"
    [[ -z $found ]] || die "$test exists already: run clean first"
    image=$(k get cluster "$live" -o 'jsonpath={.spec.imageName}') || die "could not read $live"
    [[ $image =~ ^[a-z0-9][a-z0-9./:@_-]+$ ]] || die "unexpected imageName on $live"
    # Ingress like authentik-db-ingress, operator only: no authentik pod reaches it.
    k apply -f - <<EOF
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: $policy
  namespace: $ns
spec:
  podSelector:
    matchLabels:
      cnpg.io/cluster: $test
  policyTypes: [Ingress]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: cnpg-system
          podSelector:
            matchLabels:
              app.kubernetes.io/name: cloudnative-pg
      ports:
        - { port: 8000, protocol: TCP }
        - { port: 5432, protocol: TCP }
---
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata:
  name: $test
  namespace: $ns
spec:
  instances: 1
  imageName: $image
  enableSuperuserAccess: false
  storage:
    size: 5Gi
    storageClass: local-path
  resources:
    requests: { cpu: 100m, memory: 256Mi }
    limits: { memory: 1Gi }
  bootstrap:
    recovery:
      source: $live-backup
      database: authentik
      owner: authentik
  externalClusters:
    - name: $live-backup
      plugin:
        name: barman-cloud.cloudnative-pg.io
        parameters:
          barmanObjectName: authentik-backups
          serverName: $live
EOF
    ;;
  check)
    [[ $# == 1 ]] || die "usage: $0 check"
    found=$(k get cluster "$test" --ignore-not-found -o name) || die "could not read the clusters"
    [[ -n $found ]] || { echo "FAIL: test cluster not found, run restore-test-start first"; exit 1; }
    if ! k wait "cluster/$test" --for=condition=Ready --timeout=1200s >/dev/null; then
      echo "FAIL: $test not Ready after 20 minutes (see: restore-test.sh status)"
      exit 1
    fi
    # The plugin restarts the instance once after Ready to drop its recovery sidecar:
    # wait for the healthy phase (up to 10 more minutes), then retry the query.
    phase=
    for _ in $(seq 40); do
      phase=$(k get cluster "$test" -o 'jsonpath={.status.phase}') || die "could not read $test"
      [[ $phase == "Cluster in healthy state" ]] && break
      sleep "$pause"
    done
    if [[ $phase != "Cluster in healthy state" ]]; then
      echo "FAIL: $test phase is '$phase', not healthy (see: restore-test.sh status)"
      exit 1
    fi
    # Counts, booleans and one timestamp only: no user, hash, secret, token or email
    # leaves the database. The latest login shows how fresh the restored data is.
    sql="select
  (select count(*) from authentik_core_user where username = 'akadmin'),
  (select count(*) from authentik_core_user),
  (select count(*) from authentik_stages_authenticator_totp_totpdevice),
  pg_is_in_recovery(),
  (select timeline_id from pg_control_checkpoint()),
  coalesce((select max(last_login) from authentik_core_user)::text, 'none')"
    out='' ok=''
    for _ in 1 2 3 4 5; do
      if out=$(k exec "$test-1" -c postgres -- psql -d authentik -At -v ON_ERROR_STOP=1 -c "$sql"); then
        ok=1
        break
      fi
      sleep "$pause"
    done
    [[ -n $ok ]] || { echo "FAIL: the read-only query failed 5 times"; exit 1; }
    IFS='|' read -r akadmin users totp recovering timeline last_login <<<"$out"
    echo "akadmin users: $akadmin"
    echo "users: $users"
    echo "TOTP devices: $totp"
    echo "in recovery: $recovering"
    echo "timeline: $timeline"
    echo "latest login in the copy: $last_login"
    if [[ $akadmin == 1 && $users =~ ^[1-9][0-9]*$ && $totp =~ ^[1-9][0-9]*$ && $recovering == f ]]; then
      echo "PASS: restored database has akadmin, users and a TOTP device, and is promoted"
    else
      echo "FAIL: expected 1 akadmin, at least 1 user and 1 TOTP device, not in recovery"
      exit 1
    fi
    ;;
  status)
    [[ $# == 1 ]] || die "usage: $0 status"
    k get cluster "$test" --ignore-not-found
    k get pods -l "cnpg.io/cluster=$test"
    ;;
  clean)
    [[ $# == 1 || ($# == 2 && $2 == --yes) ]] || die "usage: $0 clean [--yes]"
    # One call each: an SSH or API failure stops here instead of listing too little.
    c=$(k get cluster "$test" --ignore-not-found -o name) || die "could not list the test cluster"
    v=$(k get pvc -l "cnpg.io/cluster=$test" -o name) || die "could not list the test PVCs"
    p=$(k get networkpolicy "$policy" --ignore-not-found -o name) || die "could not list the test policy"
    targets=$(printf '%s\n' "$c" "$v" "$p")
    # Exactly the test names; anything else (authentik-db, authentik-backups) is refused.
    while IFS= read -r t; do
      [[ -z $t ]] && continue
      [[ $t == "cluster.postgresql.cnpg.io/$test" ||
        $t =~ ^persistentvolumeclaim/$test-[0-9]+$ ||
        $t == "networkpolicy.networking.k8s.io/$policy" ]] || die "refusing to delete $t"
    done <<<"$targets"
    if [[ -z ${targets//$'\n'/} ]]; then
      echo "nothing to delete"
      exit 0
    fi
    echo "would delete in namespace $ns:"
    grep -v '^$' <<<"$targets" | sed 's/^/  /'
    if [[ ${2:-} != --yes ]]; then
      echo "nothing deleted; run again with --yes"
      exit 0
    fi
    # shellcheck disable=SC2086 # one name per word, checked above
    k delete --ignore-not-found $targets
    ;;
  *) die "usage: $0 start | check | status | clean [--yes]" ;;
esac
