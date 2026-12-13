#!/usr/bin/env bash
# Laptop only: set and rotate the secrets with which a CI job reaches arm-1 through the
# tunnel, in the GitHub `production` environment. Same rules as
# bootstrap/state/github-env.sh: each value goes to `gh secret set` on stdin, never as
# an argument, never printed, never in a temporary file.
#
#   $INFRA_CONFIG_DIR/bootstrap.vars          names the repository
#   $INFRA_CONFIG_DIR/arm-1.vars              see run.sh; also exports ARM1_SSH
#   $INFRA_CONFIG_DIR/arm-1-ci-ed25519        CI private key, from vm-env.sh ci-user
#
# Usage: bootstrap/arm-1/github-env.sh push
#        bootstrap/arm-1/github-env.sh rotate-key                 new key pair, VM, push
#        bootstrap/arm-1/github-env.sh rotate-token [-auto-approve] new service token, push
#        bootstrap/arm-1/github-env.sh check                      SSH through the tunnel
#
# docs/secrets-and-rotation.md explains each secret and when to rotate it.
set -euo pipefail

die() { echo "github-env.sh: $*" >&2; exit 1; }

conf="${INFRA_CONFIG_DIR:-$HOME/.config/infrastructure}"
here="$(cd "$(dirname "$0")" && pwd)"
run="${ARM1_RUN_SH:-$here/run.sh}"          # the test points these at stubs
vm_env="${ARM1_VM_ENV_SH:-$here/vm-env.sh}"
key="$conf/arm-1-ci-ed25519"

# <secret name>=<source>. output: a bootstrap/arm-1 output; var: a variable from
# arm-1.vars; file: a file in $conf; hostkey: the VM's Ed25519 host key.
table=(
  ARM1_SSH_HOSTNAME=var:TF_VAR_ssh_hostname
  ARM1_KUBE_HOSTNAME=var:TF_VAR_kube_hostname
  ARM1_SSH_HOST_KEY=hostkey
  ARM1_SSH_PRIVATE_KEY=file:arm-1-ci-ed25519
  ARM1_ACCESS_CLIENT_ID=output:ci_client_id
  ARM1_ACCESS_CLIENT_SECRET=output:ci_client_secret
)

value() { # source
  local ref
  case $1 in
    output:*) "$run" output -raw "${1#output:}" ;;
    var:*) ref=${1#var:}; printf '%s' "${!ref:-}" ;;
    # $(<file) drops the trailing newline; scripts/arm1-ssh.sh adds it back.
    file:*) printf '%s' "$(<"$conf/${1#file:}")" ;;
    # Over the owner's own SSH session, not through the tunnel. Type and key only: the
    # comment names the host.
    hostkey)
      ssh -o ControlPath=none "$ARM1_SSH" cat /etc/ssh/ssh_host_ed25519_key.pub |
        awk '$1 == "ssh-ed25519" { printf "%s %s", $1, $2 }'
      ;;
  esac
}

push() {
  local entry name v
  [[ -r $key ]] || die "missing $key: run bootstrap/arm-1/vm-env.sh ci-user first"
  for entry in "${table[@]}"; do
    name=${entry%%=*}
    v=$(value "${entry#*=}") || die "cannot read $name"
    [[ -n $v ]] || die "$name is empty"
    # printf is a builtin: the value is in no process's argument list.
    printf '%s' "$v" | gh secret set "$name" --env production --repo "$repo"
  done
  echo "set ${#table[@]} arm-1 secrets in the production environment of $repo"
}

cmd=${1:-}
[[ $# == 0 ]] || shift
case $cmd in
  push | rotate-key | check) [[ $# == 0 ]] || die "$cmd takes no arguments" ;;
  rotate-token) [[ $# == 0 || $* == -auto-approve ]] || die "rotate-token takes only -auto-approve" ;;
  *) die "usage: $0 push | rotate-key | rotate-token [-auto-approve] | check" ;;
esac

for f in bootstrap.vars arm-1.vars; do
  [[ -r "$conf/$f" ]] || die "missing $conf/$f"
done
# shellcheck source=/dev/null
source "$conf/bootstrap.vars"
# shellcheck source=/dev/null
source "$conf/arm-1.vars"
repo=${TF_VAR_github_repository:?missing in bootstrap.vars}
: "${ARM1_SSH:?missing in arm-1.vars}"

if [[ $cmd != check ]]; then
  login=$(gh api user --jq .login) || die "gh is not logged in"
  [[ $login == "${repo%%/*}" ]] || die "gh is logged in as $login, not as the repository owner ${repo%%/*}"
fi

case $cmd in
  push) push ;;
  rotate-key)
    # The old pair is renamed, not deleted. vm-env.sh ci-user creates the new pair and
    # replaces the key on the VM: the old key stops working at once.
    [[ -e $key ]] || die "no key pair to rotate; run bootstrap/arm-1/vm-env.sh ci-user"
    stamp=$(date +%Y%m%dT%H%M%S)
    mv "$key" "$key.old-$stamp"
    mv "$key.pub" "$key.pub.old-$stamp"
    "$vm_env" ci-user
    push
    ;;
  rotate-token)
    # create_before_destroy: the new token exists before the old one is revoked, but the
    # old one stops working before push finishes. No CI job may be in flight.
    "$run" apply -replace=cloudflare_zero_trust_access_service_token.ci "$@"
    push
    ;;
  check)
    # The path a CI job takes, from the laptop: needs cloudflared on PATH. Values go
    # through the environment, as in a workflow.
    ARM1_SSH_HOSTNAME=$(value var:TF_VAR_ssh_hostname)
    ARM1_SSH_HOST_KEY=$(value hostkey)
    ARM1_SSH_PRIVATE_KEY=$(value file:arm-1-ci-ed25519)
    TUNNEL_SERVICE_TOKEN_ID=$(value output:ci_client_id)
    TUNNEL_SERVICE_TOKEN_SECRET=$(value output:ci_client_secret)
    export ARM1_SSH_HOSTNAME ARM1_SSH_HOST_KEY ARM1_SSH_PRIVATE_KEY \
      TUNNEL_SERVICE_TOKEN_ID TUNNEL_SERVICE_TOKEN_SECRET
    "$here/../../scripts/arm1-ssh.sh" 'sudo -n true && echo "ci-deploy: login through the tunnel and sudo work"'
    ;;
esac
