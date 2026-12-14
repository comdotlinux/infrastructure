#!/usr/bin/env bash
# Laptop only: run tofu in bootstrap/micro-1 (Cloudflare tunnel and DNS record) with the
# owner's inputs loaded from files outside the repository.
#
#   $INFRA_CONFIG_DIR/micro-1.vars       exports TF_VAR_cloudflare_account_id,
#                                        TF_VAR_cloudflare_zone_id, TF_VAR_digger_hostname,
#                                        TF_VAR_ssh_hostname, TF_VAR_owner_email,
#                                        TF_VAR_team_name, TF_VAR_owner_idp_ids
#   $INFRA_CONFIG_DIR/cloudflare-token   API token (Account: Cloudflare Tunnel Edit,
#                                        Access: Apps and Policies Edit; Zone: DNS
#                                        Edit), mode 600
#   $INFRA_CONFIG_DIR/state-passphrase   see bootstrap/state/run.sh
#
# Usage: bootstrap/micro-1/run.sh init
#        bootstrap/micro-1/run.sh plan -out=<file>
set -euo pipefail

conf="${INFRA_CONFIG_DIR:-$HOME/.config/infrastructure}"

for f in micro-1.vars cloudflare-token state-passphrase; do
  [[ -r "$conf/$f" ]] || { echo "missing $conf/$f" >&2; exit 1; }
done
for f in cloudflare-token state-passphrase; do
  [[ $(stat -c %a "$conf/$f") == 600 ]] || { echo "$conf/$f must be mode 600" >&2; exit 1; }
done

# shellcheck source=/dev/null
source "$conf/micro-1.vars"
CLOUDFLARE_API_TOKEN="$(<"$conf/cloudflare-token")"
TF_VAR_state_passphrase="$(<"$conf/state-passphrase")"
export CLOUDFLARE_API_TOKEN TF_VAR_state_passphrase

cd "$(dirname "$0")"
export TF_INPUT=0 # never prompt: missing input must fail
exec tofu "$@"
