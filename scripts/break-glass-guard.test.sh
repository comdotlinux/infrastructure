#!/usr/bin/env bash
# Offline test for break-glass-guard.sh. curl is a stub that keeps its arguments and
# the config from stdin and answers from FAKE_BODY/FAKE_CODE; openssl is real, with a
# key made for this test, so the request signature is checked too.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
mkdir "$tmp/bin" "$tmp/oci"
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$tmp/oci/upst_key.pem" 2>/dev/null
openssl pkey -in "$tmp/oci/upst_key.pem" -pubout -out "$tmp/pub.pem"
printf 'tok.en-value' >"$tmp/oci/upst_token"

cat >"$tmp/bin/curl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >"$LOG/curl.args"
cat >"$LOG/curl.config"
[[ -n ${FAKE_CURL_FAIL:-} ]] && exit 7
printf '%s\n%s' "$FAKE_BODY" "${FAKE_CODE:-200}"
EOF
chmod +x "$tmp/bin/curl"

marker='break-glass-ssh (scripts/break-glass-ssh.sh)'
managed='{"description": null, "protocol": "6", "source": "0.0.0.0/0"}, {"protocol": "1", "source": "10.0.0.0/16"}'
glass="{\"description\": \"$marker\", \"protocol\": \"6\", \"source\": \"198.51.100.7/32\"}"
lists() { printf '[%s]' "$(printf '{"id": "ocid1.securitylist.oc1..secret", "ingressSecurityRules": [%s]}' "$1")"; }

export PATH="$tmp/bin:$PATH" OCI_CONFIG_DIR="$tmp/oci" OCI_TENANCY_OCID=ocid1.tenancy.oc1..test
export OCI_REGION=test-region-1
failures=0
fail() { echo "FAIL $*"; failures=$((failures + 1)); }
ok() { echo "ok   $*"; }
n=0
check() { # expected-exit name
  local want=$1 name=$2 got=0
  n=$((n + 1))
  export LOG="$tmp/log.$n"
  mkdir "$LOG"
  "$here/break-glass-guard.sh" >"$tmp/out.$n" 2>&1 || got=$?
  if { [[ $want == 0 ]] && [[ $got == 0 ]]; } || { [[ $want != 0 ]] && [[ $got != 0 ]]; }; then
    ok "$name: $(tail -n 1 "$tmp/out.$n")"
  else
    fail "$name (exit $got): $(tail -n 1 "$tmp/out.$n")"
  fi
  # never an address, CIDR or OCID in the output
  ! grep -qE '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+|ocid1\.' "$tmp/out.$n" || fail "case $n prints an address or OCID"
}

FAKE_BODY=$(lists "$managed") check 0 "no break-glass rule"
url=$(tail -n 1 "$LOG/curl.args")
[[ $url == "https://iaas.test-region-1.oraclecloud.com/20160918/securityLists?compartmentId=ocid1.tenancy.oc1..test&displayName=Default%20Security%20List%20for%20primary&lifecycleState=AVAILABLE" ]] ||
  fail "url: $url"
! grep -q 'tok.en-value' "$LOG/curl.args" || fail "token on the command line"
date=$(sed -n 's/^Date: //p' "$LOG/curl.args")
[[ -n $date ]] || fail "no Date header"
auth=$(sed -n 's/^header = "Authorization: \(.*\)"$/\1/p' "$LOG/curl.config" | sed 's/\\"/"/g')
# shellcheck disable=SC2016 # a literal $ in the keyId
[[ $auth == 'Signature version="1",keyId="ST$tok.en-value",algorithm="rsa-sha256",headers="date (request-target) host",signature="'* ]] ||
  fail "Authorization header: $auth"
sig=${auth##*signature=\"}
sig=${sig%\"}
printf '%s' "$sig" | base64 -d >"$tmp/sig"
printf 'date: %s\n(request-target): get %s\nhost: %s' "$date" "${url#https://iaas.test-region-1.oraclecloud.com}" \
  iaas.test-region-1.oraclecloud.com | openssl dgst -sha256 -verify "$tmp/pub.pem" -signature "$tmp/sig" >/dev/null ||
  fail "signature does not verify"

FAKE_BODY=$(lists "$managed, $glass") check 1 "refuses with a break-glass rule"
grep -qF "1 rule(s) with description '$marker'" "$tmp/out.$n" || fail "message does not name the marker"
FAKE_BODY=$(lists "$glass, $glass") check 1 "refuses with two break-glass rules"
FAKE_BODY='[]' check 1 "refuses no security list"
FAKE_BODY="$(lists "$managed" | sed 's/^\[//;s/\]$//'),$(lists "$managed" | sed 's/^\[//;s/\]$//')" check 1 "refuses an answer that is not a list"
two() { printf '[%s,%s]' "$(lists "$1" | sed 's/^\[//;s/\]$//')" "$(lists "$2" | sed 's/^\[//;s/\]$//')"; }
FAKE_BODY=$(two "$managed" "$managed") check 0 "two security lists, none marked"
grep -qF "checked 2 security list(s)" "$tmp/out.$n" || fail "case $n: count of lists not shown"
FAKE_BODY=$(two "$managed" "$managed, $glass") check 1 "refuses a break-glass rule on the second list"
FAKE_BODY=$(two "$glass" "$managed") check 1 "refuses a break-glass rule on the first list"
FAKE_BODY='{"code": "NotAuthorizedOrNotFound", "message": "ocid1.securitylist.oc1..secret"}' FAKE_CODE=404 check 1 "refuses an HTTP error without printing the body"
FAKE_BODY='[{"ingressSecurityRules": "198.51.100.7/32"}]' check 1 "refuses a malformed answer without printing it"
FAKE_BODY='{"ingressSecurityRules": [{"source": "198.51.100.7/32"}]}' check 1 "refuses an object answer without printing it"
FAKE_BODY='[{"ingressSecurityRules": [{"description": {"source": "198.51.100.7/32"}}]}]' check 0 "a rule with a non-string description is not a break-glass rule, nothing printed"
FAKE_BODY='' FAKE_CURL_FAIL=1 check 1 "refuses a failed request"
OCI_CONFIG_DIR="$tmp/none" check 1 "refuses without a session"
OCI_TENANCY_OCID='x;y' check 1 "refuses a malformed tenancy"
OCI_REGION='' check 1 "refuses no region"

[[ $(sed -n "s/^marker='\(.*\)'.*/\1/p" "$here/break-glass-ssh.sh") == "$marker" ]] ||
  fail "break-glass-ssh.sh uses another marker"
[[ $(sed -n "s/^marker='\(.*\)'.*/\1/p" "$here/break-glass-guard.sh") == "$marker" ]] ||
  fail "break-glass-guard.sh uses another marker"

exit "$failures"
