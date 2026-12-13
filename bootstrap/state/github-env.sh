#!/usr/bin/env bash
# Laptop only: set and rotate the secrets of the GitHub `production` environment that
# .github/workflows/digger_workflow.yml reads. Each value goes to `gh secret set` on
# stdin: never as an argument, never printed, never in a temporary file.
#
#   $INFRA_CONFIG_DIR/bootstrap.vars     see run.sh; also names the repository
#   $INFRA_CONFIG_DIR/stack-oci.vars     see stacks/oci/run.sh
#   $INFRA_CONFIG_DIR/state-passphrase   see run.sh
#
# Usage: bootstrap/state/github-env.sh push
#        bootstrap/state/github-env.sh rotate-s3 [-auto-approve]
#        bootstrap/state/github-env.sh rotate-oidc
#
# docs/secrets-and-rotation.md explains each secret and when to rotate it.
set -euo pipefail

die() { echo "github-env.sh: $*" >&2; exit 1; }

conf="${INFRA_CONFIG_DIR:-$HOME/.config/infrastructure}"
run="${STATE_RUN_SH:-$(cd "$(dirname "$0")" && pwd)/run.sh}" # the test points this at a stub

# <secret name>=<source>. output: a bootstrap/state output; var: a variable from the
# .vars files; file: a file in $conf. github-env.test.sh checks that these names are
# exactly the secrets that digger_workflow.yml reads, apart from the ARM1_* ones that
# bootstrap/arm-1/github-env.sh sets.
table=(
  OCI_DOMAIN_URL=var:TF_VAR_identity_domain_url
  OCI_CLIENT_ID=output:oidc_client_id
  OCI_CLIENT_SECRET=output:oidc_client_secret
  OCI_TENANCY_OCID=var:TF_VAR_tenancy_ocid
  OCI_REGION=var:TF_VAR_region
  STATE_S3_ACCESS_KEY_ID=output:s3_access_key_id
  STATE_S3_SECRET_ACCESS_KEY=output:s3_secret_access_key
  STATE_S3_ENDPOINT=output:s3_endpoint
  STATE_BUCKET=var:TF_VAR_state_bucket_name
  STATE_PASSPHRASE=file:state-passphrase
  ARM_AVAILABILITY_DOMAIN=var:TF_VAR_arm_availability_domain
  MICRO_AVAILABILITY_DOMAIN=var:TF_VAR_micro_availability_domain
  BUDGET_ALERT_EMAIL=var:TF_VAR_budget_alert_email
)

value() { # source
  local ref
  case $1 in
    output:*) "$run" output -raw "${1#output:}" ;;
    var:*) ref=${1#var:}; printf '%s' "${!ref:-}" ;;
    # $(<file) drops the trailing newline.
    file:*) printf '%s' "$(<"$conf/${1#file:}")" ;;
  esac
}

push() {
  local entry name v
  for entry in "${table[@]}"; do
    name=${entry%%=*}
    v=$(value "${entry#*=}") || die "cannot read $name"
    [[ -n $v ]] || die "$name is empty"
    # printf is a builtin: the value is in no process's argument list.
    printf '%s' "$v" | gh secret set "$name" --env production --repo "$repo"
  done
  echo "set ${#table[@]} secrets in the production environment of $repo"
}

cmd=${1:-}
[[ $# == 0 ]] || shift
case $cmd in
  push | rotate-oidc) [[ $# == 0 ]] || die "$cmd takes no arguments" ;;
  rotate-s3) [[ $# == 0 || $* == -auto-approve ]] || die "rotate-s3 takes only -auto-approve" ;;
  *) die "usage: $0 push | rotate-s3 [-auto-approve] | rotate-oidc" ;;
esac

for f in bootstrap.vars stack-oci.vars state-passphrase; do
  [[ -r "$conf/$f" ]] || die "missing $conf/$f"
done
# shellcheck source=/dev/null
source "$conf/bootstrap.vars"
# shellcheck source=/dev/null
source "$conf/stack-oci.vars"
repo=${TF_VAR_github_repository:?missing in bootstrap.vars}

login=$(gh api user --jq .login) || die "gh is not logged in"
[[ $login == "${repo%%/*}" ]] || die "gh is logged in as $login, not as the repository owner ${repo%%/*}"

case $cmd in
  push) push ;;
  rotate-s3)
    # The old key is deleted at once: no pipeline run may be in flight.
    "$run" apply -replace=oci_identity_domains_customer_secret_key.state_s3 "$@"
    push
    ;;
  rotate-oidc)
    # oci provider 9.16.0 cannot regenerate client_secret, and replacing the app would
    # change the client id. The Console regenerates it in place; a refresh then reads
    # the new value, because the API returns client_secret by default.
    cat >&2 <<'EOF'
In the OCI Console, open the identity domain, Integrated applications,
github-oidc-exchange, and regenerate the client secret in its OAuth configuration.
The old secret stops working at once: no pipeline run may be in flight.
EOF
    read -rp "Press Enter when the secret is regenerated, Ctrl-C to stop. " _
    "$run" apply -refresh-only
    push
    ;;
esac
