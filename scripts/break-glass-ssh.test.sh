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
  "network security-list list") printf '%s' "$FAKE_LIST" ;;
  "network security-list get") cat "$FAKE_GET" ;;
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
  printf '{"data": {"id": "ocid1.securitylist.oc1..sl", "egress-security-rules": [], "ingress-security-rules": [%s%s]}, "etag": "etag-1"}' \
    "$managed" "${1:+,$1}" >"$f"
  echo "$f"
}

export PATH="$tmp/bin:$PATH" INFRA_CONFIG_DIR="$tmp/conf" OCI_CLI="$tmp/bin/oci"
export FAKE_LIST='["ocid1.securitylist.oc1..sl"]' FAKE_IP=198.51.100.7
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
FAKE_LIST='["a","b"]' check 1 "refuses two security lists" '' open --yes
not_updated
FAKE_LIST='' check 1 "refuses no security list" '' close --yes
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
