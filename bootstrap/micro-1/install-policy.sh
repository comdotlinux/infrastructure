#!/usr/bin/env bash
# Installs access-policy.rego as the organisation-wide Digger access policy.
# Usage: BEARER_AUTH_TOKEN=... ./install-policy.sh digger.example.org
# The Digger backend's default organisation is named "digger".
set -euo pipefail

host="${1:?usage: $0 <digger hostname>}"
: "${BEARER_AUTH_TOKEN:?BEARER_AUTH_TOKEN is not set}"
policy="$(dirname "$0")/access-policy.rego"

# Token via curl config on stdin, so it is not visible in the process list.
printf 'header = "Authorization: Bearer %s"\n' "$BEARER_AUTH_TOKEN" \
  | curl -fsS --max-time 30 --config - -X PUT \
    -H "Content-Type: text/plain" \
    --data-binary "@$policy" \
    "https://$host/orgs/digger/access-policy"
echo
