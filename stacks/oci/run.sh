#!/usr/bin/env bash
# Laptop only: run tofu in stacks/oci against the remote state, with the owner's inputs
# loaded from files outside the repository. The pipeline sets the same variables from
# the GitHub `production` environment instead.
#
#   $INFRA_CONFIG_DIR/bootstrap.vars     see bootstrap/state/run.sh
#   $INFRA_CONFIG_DIR/state-passphrase   see bootstrap/state/run.sh
#   $INFRA_CONFIG_DIR/stack-oci.vars     exports TF_VAR_arm_availability_domain,
#                                        TF_VAR_micro_availability_domain,
#                                        TF_VAR_budget_alert_email
#
# The S3 endpoint and key come from the bootstrap/state outputs and are never printed.
#
# Usage: stacks/oci/run.sh init
#        stacks/oci/run.sh plan
set -euo pipefail

conf="${INFRA_CONFIG_DIR:-$HOME/.config/infrastructure}"
here="$(cd "$(dirname "$0")" && pwd)"
bootstrap="$here/../../bootstrap/state/run.sh"

[[ -r "$conf/stack-oci.vars" ]] || { echo "missing $conf/stack-oci.vars" >&2; exit 1; }

# bootstrap/state/run.sh checks bootstrap.vars and the passphrase file itself.
AWS_ENDPOINT_URL_S3="$("$bootstrap" output -raw s3_endpoint)"
AWS_ACCESS_KEY_ID="$("$bootstrap" output -raw s3_access_key_id)"
AWS_SECRET_ACCESS_KEY="$("$bootstrap" output -raw s3_secret_access_key)"
export AWS_ENDPOINT_URL_S3 AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY

# shellcheck source=/dev/null
source "$conf/bootstrap.vars"
# shellcheck source=/dev/null
source "$conf/stack-oci.vars"
TF_VAR_state_passphrase="$(<"$conf/state-passphrase")"
export TF_VAR_state_passphrase

export AWS_REGION="${TF_VAR_region:?missing in bootstrap.vars}"
export TF_CLI_ARGS_init="-backend-config=bucket=${TF_VAR_state_bucket_name:?missing in bootstrap.vars}"

cd "$here"
export TF_INPUT=0 # never prompt: missing input must fail
exec tofu "$@"
