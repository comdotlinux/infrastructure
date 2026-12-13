#!/usr/bin/env bash
# Exchanges the GitHub Actions OIDC token of this job for a short-lived OCI user
# principal session token (UPST) and writes an OCI config profile that the oci
# provider uses with `auth = "SecurityToken"`.
#
# Flow (OCI docs: "Token Exchange Grant Type: Exchanging a JSON Web Token for a UPST"):
#   1. GitHub issues an OIDC JWT for this job (needs `permissions: id-token: write`).
#   2. A fresh RSA 4096 key pair is generated for this job only.
#   3. POST <domain>/oauth2/v1/token with grant_type token-exchange, the JWT and the
#      public key, authenticated with the confidential app's client id and secret.
#      The identity propagation trust maps the JWT `sub` to a service user.
#   4. The returned token (1 hour) and the private key go into an OCI config profile.
#
# Inputs (environment):
#   OCI_DOMAIN_URL        identity domain URL, https://idcs-....identity.oraclecloud.com
#   OCI_CLIENT_ID         confidential app client id
#   OCI_CLIENT_SECRET     confidential app client secret
#   OCI_TENANCY_OCID      tenancy OCID
#   OCI_REGION            region identifier, for example us-ashburn-1
#   OCI_PROFILE           optional, profile name, default DEFAULT
#   OCI_CONFIG_DIR        optional, default $HOME/.oci
#   ACTIONS_ID_TOKEN_REQUEST_URL / ACTIONS_ID_TOKEN_REQUEST_TOKEN   set by GitHub Actions
set -euo pipefail

fail() { echo "oci-oidc-login: $*" >&2; exit 1; }

for v in OCI_DOMAIN_URL OCI_CLIENT_ID OCI_CLIENT_SECRET OCI_TENANCY_OCID OCI_REGION \
  ACTIONS_ID_TOKEN_REQUEST_URL ACTIONS_ID_TOKEN_REQUEST_TOKEN; do
  [[ -n "${!v:-}" ]] || fail "$v is not set"
done
profile="${OCI_PROFILE:-DEFAULT}"
dir="${OCI_CONFIG_DIR:-$HOME/.oci}"
umask 077
mkdir -p "$dir"

# 1. GitHub OIDC token for the audience that the OCI trust requires
# (client_claim_values in bootstrap/state/main.tf). The request token goes through a
# curl config on stdin so it never appears on a command line.
audience="oci-token-exchange"
jwt=$(printf 'header = "Authorization: Bearer %s"\n' "$ACTIONS_ID_TOKEN_REQUEST_TOKEN" \
  | curl -fsS --max-time 30 --config - "$ACTIONS_ID_TOKEN_REQUEST_URL&audience=$audience" \
  | jq -er '.value') || fail "could not get a GitHub OIDC token"
echo "::add-mask::$jwt"

# 2. Per-job key pair.
key="$dir/upst_key.pem"
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:4096 -out "$key" 2>/dev/null \
  || fail "key generation failed"
# Public key as base64 DER (SubjectPublicKeyInfo) on one line, no PEM armour.
pub=$(openssl pkey -in "$key" -pubout -outform DER | base64 -w0)
fingerprint=$(openssl pkey -in "$key" -pubout -outform DER | openssl md5 -c | awk '{print $NF}')

# 3. Token exchange. Client credentials and the JWT go through the curl config on stdin.
# No --fail: Oracle's answer to a refused exchange names the reason, and only its
# `error` and `error_description` fields are printed, never the raw answer.
resp=$(printf 'user = "%s:%s"\ndata-urlencode = "subject_token=%s"\n' \
    "$OCI_CLIENT_ID" "$OCI_CLIENT_SECRET" "$jwt" \
  | curl -sS --max-time 30 --config - \
    -H "Content-Type: application/x-www-form-urlencoded" \
    --data-urlencode "grant_type=urn:ietf:params:oauth:grant-type:token-exchange" \
    --data-urlencode "requested_token_type=urn:oci:token-type:oci-upst" \
    --data-urlencode "subject_token_type=jwt" \
    --data-urlencode "public_key=$pub" \
    "${OCI_DOMAIN_URL%/}/oauth2/v1/token") || fail "token exchange request failed"
# The `sub` claim (repository, ids, environment: nothing secret) is what the trust's rule
# in bootstrap/state must equal.
sub=$(cut -d. -f2 <<<"$jwt" | tr '_-' '/+' | base64 -d 2>/dev/null | jq -r '.sub' 2>/dev/null) || true
token=$(jq -er '.token // empty' <<<"$resp" 2>/dev/null) || fail "token exchange refused: $(
  jq -r '"\(.error // "no error field"): \(.error_description // "no description")"' \
    <<<"$resp" 2>/dev/null || echo "answer is not JSON"
) (token sub: ${sub:-unreadable})"
echo "::add-mask::$token"

# 4. Config profile.
printf '%s' "$token" >"$dir/upst_token"
cat >"$dir/config" <<EOF
[$profile]
tenancy=$OCI_TENANCY_OCID
region=$OCI_REGION
fingerprint=$fingerprint
key_file=$key
security_token_file=$dir/upst_token
EOF

echo "oci-oidc-login: session token written for profile $profile (valid about 1 hour)"
