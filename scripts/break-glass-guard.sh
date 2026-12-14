#!/usr/bin/env bash
# Digger job, oci project only: refuses while a break-glass rule (scripts/break-glass-ssh.sh)
# is on the security list of stacks/oci. Its plan would show the rule's address in the
# public plan comment, and an apply would remove it. Prints neither address, CIDR nor
# OCID: only the rule's description and a count.
#
# The runner has no OCI CLI, so this is one signed GET to the Core Services API with
# curl and openssl ("Request Signatures" in the OCI docs; session token as keyId
# "ST$<token>"), using the session that scripts/oci-oidc-login.sh wrote. The CI user's
# "read virtual-network-family in tenancy" covers it.
#
# Environment:
#   OCI_TENANCY_OCID   compartment of the security list (root, as in stacks/oci)
#   OCI_REGION         region identifier
#   OCI_CONFIG_DIR     optional, default $HOME/.oci: upst_token and upst_key.pem
#   OCI_API_HOST       optional, default iaas.<region>.oraclecloud.com (the test sets it)
set -euo pipefail

die() { echo "break-glass-guard: $*" >&2; exit 1; }

list_name='Default Security List for primary' # display_name in stacks/oci/main.tf
marker='break-glass-ssh (scripts/break-glass-ssh.sh)' # the same in break-glass-ssh.sh

for v in OCI_TENANCY_OCID OCI_REGION; do
  [[ -n ${!v:-} ]] || die "$v is not set"
done
[[ $OCI_TENANCY_OCID =~ ^ocid1\.[a-z0-9.]+$ ]] || die "OCI_TENANCY_OCID is not an OCID"
[[ $OCI_REGION =~ ^[a-z0-9-]+$ ]] || die "OCI_REGION is not a region identifier"
dir="${OCI_CONFIG_DIR:-$HOME/.oci}"
[[ -r $dir/upst_token && -r $dir/upst_key.pem ]] || die "no OCI session in $dir (run oci-oidc-login.sh first)"

host="${OCI_API_HOST:-iaas.$OCI_REGION.oraclecloud.com}"
target="/20160918/securityLists?compartmentId=$OCI_TENANCY_OCID&displayName=${list_name// /%20}&lifecycleState=AVAILABLE"
date=$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S GMT')
signature=$(printf 'date: %s\n(request-target): get %s\nhost: %s' "$date" "$target" "$host" |
  openssl dgst -sha256 -sign "$dir/upst_key.pem" | base64 -w0) || die "signing failed"
auth="Signature version=\"1\",keyId=\"ST\$$(<"$dir/upst_token")\",algorithm=\"rsa-sha256\",headers=\"date (request-target) host\",signature=\"$signature\""

# The Authorization header goes through a curl config on stdin, never on a command line.
resp=$(printf 'header = "Authorization: %s"\n' "${auth//\"/\\\"}" |
  curl -sS --max-time 30 --config - -H "Date: $date" -w '\n%{http_code}' "https://$host$target") ||
  die "request to the OCI API failed"
code=${resp##*$'\n'}
body=${resp%$'\n'*}
[[ $code == 200 ]] || die "OCI API answered HTTP $code"

count=$(jq -r --arg m "$marker" 'if length == 1 then [.[0].ingressSecurityRules[] | select(.description == $m)] | length else "lists:\(length)" end' <<<"$body" 2>/dev/null) ||
  die "the OCI API answer is not a list of security lists" # jq's message could quote a value
[[ $count =~ ^([0-9]+|lists:[0-9]+)$ ]] || die "the OCI API answer is not a list of security lists"
case $count in
  0) echo "break-glass-guard: no break-glass rule on the security list" ;;
  lists:*) die "need exactly one security list named as in stacks/oci, found ${count#lists:}" ;;
  *) die "$count rule(s) with description '$marker' on the security list: run 'just break-glass-close' on the laptop, then run this job again" ;;
esac
