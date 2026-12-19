#!/usr/bin/env bash
# Laptop only: run tofu in bootstrap/arm-1 (tunnel, DNS records, Access application and
# service token for CI) with the owner's inputs loaded from files outside the repository.
#
#   $INFRA_CONFIG_DIR/arm-1.vars         exports TF_VAR_cloudflare_account_id,
#                                        TF_VAR_cloudflare_zone_id, TF_VAR_team_name,
#                                        TF_VAR_ssh_hostname, TF_VAR_kube_hostname,
#                                        TF_VAR_auth_hostname, TF_VAR_owner_ssh_hostname,
#                                        TF_VAR_owner_email, TF_VAR_owner_idp_ids,
#                                        TF_VAR_oidc_demo_hostname,
#                                        TF_VAR_pgadmin_hostname,
#                                        ARM1_SSH, optionally ARM1_CI_USER
#   $INFRA_CONFIG_DIR/cloudflare-token   API token, mode 600; see docs/bootstrap.md for
#                                        the permissions this directory needs
#   $INFRA_CONFIG_DIR/state-passphrase   see bootstrap/state/run.sh
#
# Usage: bootstrap/arm-1/run.sh init
#        bootstrap/arm-1/run.sh plan -out=<file>
set -euo pipefail

conf="${INFRA_CONFIG_DIR:-$HOME/.config/infrastructure}"

for f in arm-1.vars cloudflare-token state-passphrase; do
  [[ -r "$conf/$f" ]] || { echo "missing $conf/$f" >&2; exit 1; }
done
for f in cloudflare-token state-passphrase; do
  [[ $(stat -c %a "$conf/$f") == 600 ]] || { echo "$conf/$f must be mode 600" >&2; exit 1; }
done

# shellcheck source=/dev/null
source "$conf/arm-1.vars"
CLOUDFLARE_API_TOKEN="$(<"$conf/cloudflare-token")"
TF_VAR_state_passphrase="$(<"$conf/state-passphrase")"
export CLOUDFLARE_API_TOKEN TF_VAR_state_passphrase

cd "$(dirname "$0")"
export TF_INPUT=0 # never prompt: missing input must fail
exec tofu "$@"
