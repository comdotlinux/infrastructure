#!/usr/bin/env bash
# Offline test for break-glass-ssh.sh. oci and curl are stubs: oci answers from files
# and logs an update's arguments; nothing reaches Oracle or the network.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
mkdir "$tmp/bin" "$tmp/conf"
printf 'export TF_VAR_tenancy_ocid=ocid1.tenancy.oc1..test TF_VAR_region=test-region-1\n' >"$tmp/conf/bootstrap.vars"

cat >"$tmp/bin/oci" <<'EOF'
#!/usr/bin/env bash
case "$1 $2 $3" in
  "session validate --local") exit "${FAKE_SESSION:-0}" ;;
  "network subnet list") printf '%s' "$FAKE_SUBNETS" ;;
  "network security-list get")
    # the managed list ends in ..sl; any other id gets the unmanaged same-named list
    id=$(printf '%s\n' "$@" | sed -n '/^--security-list-id$/{n;p}')
    printf '%s\n' "$id" >"$LOG/get.id"
    if [[ $id == ocid1.securitylist.oc1..sl ]]; then cat "$FAKE_GET"; else cat "$FAKE_GET_OTHER"; fi ;;
  "network security-list update") printf '%s\n' "$@" >"$LOG/update" ;;
  *) echo "unexpected oci $*" >&2; exit 9 ;;
esac
EOF
cat >"$tmp/bin/curl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >"$LOG/curl.args"
printf 'fl=1\nip=%s\nts=1\nwarp=%s\n' "$FAKE_IP" "${FAKE_WARP-off}"
EOF
chmod +x "$tmp/bin/"*

marker='break-glass-ssh (scripts/break-glass-ssh.sh)'
managed='{"description": null, "icmp-options": null, "is-stateless": false, "protocol": "6", "source": "0.0.0.0/0", "source-type": "CIDR_BLOCK", "tcp-options": {"destination-port-range": {"max": 22, "min": 22}, "source-port-range": null}, "udp-options": null},
 {"description": null, "icmp-options": {"code": 4, "type": 3}, "is-stateless": false, "protocol": "1", "source": "0.0.0.0/0", "source-type": "CIDR_BLOCK", "tcp-options": null, "udp-options": null},
 {"description": null, "icmp-options": {"code": null, "type": 3}, "is-stateless": false, "protocol": "1", "source": "10.0.0.0/16", "source-type": "CIDR_BLOCK", "tcp-options": null, "udp-options": null}'
glass() { printf '{"description": "%s", "is-stateless": false, "protocol": "6", "source": "%s/32", "source-type": "CIDR_BLOCK", "tcp-options": {"destination-port-range": {"max": 22, "min": 22}}}' "$marker" "$1"; }
list_file() { # extra rules after the managed ones
  local f="$tmp/get.$RANDOM$RANDOM"
  printf '{"data": {"id": "ocid1.securitylist.oc1..sl", "display-name": "%s", "egress-security-rules": [], "ingress-security-rules": [%s%s]}, "etag": "etag-1"}' \
    "${LIST_NAME:-Default Security List for primary}" "$managed" "${1:+,$1}" >"$f"
  echo "$f"
}

export PATH="$tmp/bin:$PATH" INFRA_CONFIG_DIR="$tmp/conf" OCI_CLI="$tmp/bin/oci"
# subnet <name> <state> <list ids...>: one subnet as the OCI CLI prints it
subnet() { local n=$1 st=$2; shift 2; printf '{"display-name": "%s", "lifecycle-state": "%s", "security-list-ids": %s}' "$n" "$st" "$(printf '%s\n' "$@" | python3 -I -c 'import json, sys; print(json.dumps(sys.stdin.read().split()))')"; }
subnets() { local IFS=,; printf '{"data": [%s]}' "$*"; }
export FAKE_SUBNETS FAKE_IP=198.51.100.7 FAKE_GET_OTHER="$tmp/other.json"
FAKE_SUBNETS=$(subnets "$(subnet public AVAILABLE ocid1.securitylist.oc1..sl)")
# the unmanaged VCN's list: same name, would be wrong to change
printf '{"data": {"id": "ocid1.securitylist.oc1..other", "display-name": "Default Security List for primary", "ingress-security-rules": []}, "etag": "etag-other"}' >"$FAKE_GET_OTHER"
failures=0
fail() { echo "FAIL $*"; failures=$((failures + 1)); }
ok() { echo "ok   $*"; }
n=0
check() { # expected-exit name stdin [args...]
  local want=$1 name=$2 input=$3 got=0
  shift 3
  n=$((n + 1))
  export LOG="$tmp/log.$n"
  mkdir "$LOG"
  "$here/break-glass-ssh.sh" "$@" <<<"$input" >"$tmp/out.$n" 2>&1 || got=$?
  if { [[ $want == 0 ]] && [[ $got == 0 ]]; } || { [[ $want != 0 ]] && [[ $got != 0 ]]; }; then
    ok "$name: $(tail -n 1 "$tmp/out.$n")"
  else
    fail "$name (exit $got): $(tail -n 1 "$tmp/out.$n")"
  fi
}
updated() { [[ -f $LOG/update ]] || fail "case $n: no update"; }
not_updated() { [[ ! -f $LOG/update ]] || fail "case $n: updated, should not have"; }
# rules <python expression on the list r>: checks the rules sent with the update
rules() {
  local json
  json=$(sed -n '/^--ingress-security-rules$/{n;p}' "$LOG/update")
  python3 -I -c "import json, sys; r = json.loads(sys.argv[1]); sys.exit(0 if ($1) else 1)" "$json" ||
    fail "case $n: rules do not satisfy: $1"
}

export FAKE_GET
FAKE_GET=$(list_file)
check 0 "open --yes adds the rule" '' open --yes
updated
rules "len(r) == 4 and r[3] == {'description': '$marker', 'isStateless': False, 'protocol': '6', 'source': '198.51.100.7/32', 'sourceType': 'CIDR_BLOCK', 'tcpOptions': {'destinationPortRange': {'max': 22, 'min': 22}}}"
rules "r[0] == {'isStateless': False, 'protocol': '6', 'source': '0.0.0.0/0', 'sourceType': 'CIDR_BLOCK', 'tcpOptions': {'destinationPortRange': {'max': 22, 'min': 22}}}"
rules "r[1]['icmpOptions'] == {'code': 4, 'type': 3} and r[2]['icmpOptions'] == {'type': 3}"
{ grep -qxF -- --if-match "$LOG/update" && grep -qxF etag-1 "$LOG/update"; } || fail "no --if-match etag-1"
grep -qxF -- --force "$LOG/update" || fail "no --force"
grep -qxF ocid1.securitylist.oc1..sl "$LOG/update" || fail "update not for the subnet's list"
grep -q '^add: ' "$tmp/out.$n" || fail "change not shown"
{ grep -qxF -- --noproxy "$LOG/curl.args" && grep -qxF -- '*' "$LOG/curl.args"; } || fail "curl without --noproxy '*'"
grep -qxF -- -4 "$LOG/curl.args" || fail "curl without -4"

check 1 "open, answer no" 'n' open
not_updated
check 0 "open, answer yes" 'y' open
updated

FAKE_GET=$(list_file "$(glass 198.51.100.7)")
check 0 "open again: nothing to change" '' open --yes
not_updated

FAKE_GET=$(list_file "$(glass 198.51.100.7),$(glass 192.0.2.1)")
check 0 "close --yes removes only break-glass rules" '' close --yes
updated
rules "len(r) == 3 and all('description' not in x for x in r)"
[[ $(grep -c '^remove: ' "$tmp/out.$n") == 2 ]] || fail "case $n: two removals not shown"

FAKE_GET=$(list_file)
check 0 "close again: nothing to change" '' close --yes
not_updated

FAKE_IP=2001:db8::1 check 1 "open refuses a non-IPv4 address" '' open --yes
not_updated
FAKE_IP='' check 1 "open refuses an empty address" '' open --yes
not_updated
FAKE_WARP=on check 1 "open refuses while WARP is on" '' open --yes
not_updated
FAKE_WARP=plus check 1 "open refuses while WARP+ is on" '' open --yes
not_updated
FAKE_WARP='' check 1 "open refuses when WARP is not reported" '' open --yes
not_updated
FAKE_SUBNETS=$(subnets "$(subnet primary AVAILABLE ocid1.securitylist.oc1..other)" "$(subnet public AVAILABLE ocid1.securitylist.oc1..sl)") \
  check 0 "two same-named lists: uses the list of subnet public" '' open --yes
updated
[[ $(cat "$LOG/get.id") == ocid1.securitylist.oc1..sl ]] || fail "case $n: read another list"
grep -qxF ocid1.securitylist.oc1..sl "$LOG/update" || fail "case $n: updated another list"
FAKE_SUBNETS=$(subnets "$(subnet public TERMINATED ocid1.securitylist.oc1..other)" "$(subnet public AVAILABLE ocid1.securitylist.oc1..sl)") \
  check 0 "ignores a subnet public that is not AVAILABLE" '' open --yes
updated
FAKE_SUBNETS=$(subnets "$(subnet primary AVAILABLE ocid1.securitylist.oc1..other)") check 1 "refuses no subnet public" '' open --yes
not_updated
FAKE_SUBNETS='' check 1 "refuses an empty subnet list" '' close --yes
not_updated
FAKE_SUBNETS=$(subnets "$(subnet public AVAILABLE ocid1.securitylist.oc1..sl)" "$(subnet public AVAILABLE ocid1.securitylist.oc1..other)") \
  check 1 "refuses two subnets public" '' open --yes
not_updated
FAKE_SUBNETS=$(subnets "$(subnet public AVAILABLE ocid1.securitylist.oc1..sl ocid1.securitylist.oc1..other)") \
  check 1 "refuses a subnet with two security lists" '' open --yes
not_updated
FAKE_SUBNETS=$(subnets "$(subnet public AVAILABLE)") check 1 "refuses a subnet without a security list" '' open --yes
not_updated
FAKE_GET=$(LIST_NAME='Another list' list_file) check 1 "refuses when the subnet's list has another name" '' open --yes
not_updated
FAKE_SESSION=1 check 1 "refuses without a session" '' open --yes
not_updated
check 1 "refuses an unknown argument" '' open --force
not_updated
check 1 "refuses no subcommand" ''
not_updated
FAKE_GET=$(mktemp)
printf '{"data": {"ingress-security-rules": []}}' >"$FAKE_GET"
check 1 "refuses without an etag" '' open --yes
not_updated

exit "$failures"
