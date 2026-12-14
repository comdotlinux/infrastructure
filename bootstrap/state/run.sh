#!/usr/bin/env bash
# Laptop only: run tofu in bootstrap/state with the owner's inputs loaded from files
# outside the repository, so that no identifier or secret is typed, printed or committed.
#
#   $INFRA_CONFIG_DIR/bootstrap.vars     exports TF_VAR_tenancy_ocid, TF_VAR_region,
#                                        TF_VAR_identity_domain_url, TF_VAR_github_repository,
#                                        TF_VAR_github_oidc_subject_prefix,
#                                        TF_VAR_state_bucket_name, TF_VAR_alarm_email
#   $INFRA_CONFIG_DIR/state-passphrase   openssl rand -base64 32, mode 600, backed up
#
# Usage: bootstrap/state/run.sh plan
#        bootstrap/state/run.sh apply -auto-approve
set -euo pipefail

conf="${INFRA_CONFIG_DIR:-$HOME/.config/infrastructure}"
pass_file="$conf/state-passphrase"

[[ -r "$conf/bootstrap.vars" ]] || { echo "missing $conf/bootstrap.vars" >&2; exit 1; }
[[ -r "$pass_file" ]] || { echo "missing $pass_file" >&2; exit 1; }
[[ $(stat -c %a "$pass_file") == 600 ]] || { echo "$pass_file must be mode 600" >&2; exit 1; }

# shellcheck source=/dev/null
source "$conf/bootstrap.vars"
TF_VAR_state_passphrase="$(<"$pass_file")"
export TF_VAR_state_passphrase

cd "$(dirname "$0")"
export TF_INPUT=0 # never prompt: missing input must fail
exec tofu "$@"
