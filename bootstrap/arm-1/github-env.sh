#!/usr/bin/env bash
# Laptop only: set and rotate the secrets with which a CI job reaches arm-1 through the
# tunnel, in the GitHub `production` environment. Same rules as
# bootstrap/state/github-env.sh: each value goes to `gh secret set` on stdin, never as
# an argument, never printed, never in a temporary file.
#
#   $INFRA_CONFIG_DIR/bootstrap.vars          names the repository
#   $INFRA_CONFIG_DIR/arm-1.vars              see run.sh and vm-env.sh
#   $INFRA_CONFIG_DIR/arm-1-ci-ed25519.pub    CI public key; the private key is never
#                                             kept on the laptop
#
# Usage: bootstrap/arm-1/github-env.sh push           hostnames, user, host key, token
#        bootstrap/arm-1/github-env.sh rotate-key     new key pair: VM, GitHub, check
#        bootstrap/arm-1/github-env.sh rotate-token   new service token, push
#
# docs/secrets-and-rotation.md explains each secret and when to rotate it.
set -euo pipefail

die() { echo "github-env.sh: $*" >&2; exit 1; }

conf="${INFRA_CONFIG_DIR:-$HOME/.config/infrastructure}"
here="$(cd "$(dirname "$0")" && pwd)"
run="${ARM1_RUN_SH:-$here/run.sh}"          # the test points these at stubs
vm_env="${ARM1_VM_ENV_SH:-$here/vm-env.sh}"
pub="$conf/arm-1-ci-ed25519.pub"

# <secret name>=<source>. output: a bootstrap/arm-1 output; var: a variable from
# arm-1.vars; hostkey: the VM's Ed25519 host key. ARM1_SSH_PRIVATE_KEY is set by
# rotate-key only.
table=(
  ARM1_SSH_HOSTNAME=var:TF_VAR_ssh_hostname
  ARM1_KUBE_HOSTNAME=var:TF_VAR_kube_hostname
  ARM1_SSH_USER=var:ARM1_CI_USER
  ARM1_SSH_HOST_KEY=hostkey
  ARM1_ACCESS_CLIENT_ID=output:ci_client_id
  ARM1_ACCESS_CLIENT_SECRET=output:ci_client_secret
)

value() { # source
  local ref
  case $1 in
    output:*) "$run" output -raw "${1#output:}" ;;
    var:*) ref=${1#var:}; printf '%s' "${!ref:-}" ;;
    hostkey) printf '%s' "$host_key" ;;
  esac
}

# Over the owner's own SSH session, not through the tunnel. Type and key only: the
# comment names the host. The owner compares the fingerprint with the VM console.
read_host_key() {
  host_key=$(ssh -n -o ControlPath=none "$ARM1_SSH" cat /etc/ssh/ssh_host_ed25519_key.pub |
    awk '$1 == "ssh-ed25519" { printf "%s %s", $1, $2 }') || die "cannot read the host key"
  [[ -n $host_key ]] || die "arm-1 has no Ed25519 host key"
  echo "host key to pin: $(ssh-keygen -lf - <<<"$host_key")"
  echo "compare it with the VM console: sudo ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub"
  read -rp "Same fingerprint? [y/N] " answer || true # end of input counts as no
  [[ $answer == y ]] || die "host key not confirmed, nothing set"
}

set_secret() { # name value
  # printf is a builtin: the value is in no process's argument list.
  printf '%s' "$2" | gh secret set "$1" --env production --repo "$repo"
}

push() {
  local entry name v
  read_host_key
  for entry in "${table[@]}"; do
    name=${entry%%=*}
    v=$(value "${entry#*=}") || die "cannot read $name"
    [[ -n $v ]] || die "$name is empty"
    set_secret "$name" "$v"
  done
  echo "set ${#table[@]} arm-1 secrets in the production environment of $repo"
}

# A private directory on tmpfs for the private key and the plan file: nothing of it
# reaches the laptop's disk.
tmpfs_dir() {
  local d
  d=$(mktemp -d "${XDG_RUNTIME_DIR:?XDG_RUNTIME_DIR is not set}/arm-1-ci.XXXXXX")
  [[ $(stat -f -c %T "$d") == tmpfs ]] || die "$d is not on tmpfs"
  printf '%s' "$d"
}

cmd=${1:-}
[[ $# == 0 ]] || shift
case $cmd in
  push | rotate-key | rotate-token) [[ $# == 0 ]] || die "$cmd takes no arguments" ;;
  *) die "usage: $0 push | rotate-key | rotate-token" ;;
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
ARM1_CI_USER=${ARM1_CI_USER:-ubuntu}

login=$(gh api user --jq .login) || die "gh is not logged in"
[[ $login == "${repo%%/*}" ]] || die "gh is logged in as $login, not as the repository owner ${repo%%/*}"

case $cmd in
  push) push ;;
  rotate-key)
    # Also the first key. The private key exists only on tmpfs and only while this runs;
    # if it is lost, rotate again. The previous public key is renamed, not deleted.
    dir=$(tmpfs_dir)
    key="$dir/arm-1-ci-ed25519"
    trap '[[ ! -e $key ]] || shred -u "$key"' EXIT
    ssh-keygen -q -t ed25519 -N '' -C arm-1-ci -f "$key"
    [[ ! -e $pub ]] || mv "$pub" "$pub.old-$(date +%Y%m%dT%H%M%S)"
    mv "$key.pub" "$pub"
    "$vm_env" ci-user # replaces the CI key line on the VM: the old key stops working
    set_secret ARM1_SSH_PRIVATE_KEY "$(<"$key")"
    echo "set ARM1_SSH_PRIVATE_KEY in the production environment of $repo"
    if command -v cloudflared >/dev/null; then
      # The path a CI job takes; values through the environment, as in a workflow.
      read_host_key
      ARM1_SSH_HOSTNAME=$(value var:TF_VAR_ssh_hostname) ARM1_SSH_USER=$ARM1_CI_USER \
        ARM1_SSH_HOST_KEY=$host_key ARM1_SSH_PRIVATE_KEY=$(<"$key") \
        TUNNEL_SERVICE_TOKEN_ID=$("$run" output -raw ci_client_id) \
        TUNNEL_SERVICE_TOKEN_SECRET=$("$run" output -raw ci_client_secret) \
        "$here/../../scripts/arm1-ssh.sh" 'sudo -n true && echo "check: login through the tunnel and sudo work"'
    else
      echo "cloudflared is not on PATH: tunnel check skipped"
    fi
    ;;
  rotate-token)
    # Only the token and the policy that names it (-target includes the token); the plan
    # goes to a file, is shown, and only that file is applied. The old token stops
    # working before push ends: no CI job may be in flight.
    dir=$(tmpfs_dir)
    plan="$dir/rotate-token.tfplan"
    trap '[[ ! -e $plan ]] || rm -f "$plan"' EXIT
    "$run" plan -replace=cloudflare_zero_trust_access_service_token.ci \
      -target=cloudflare_zero_trust_access_policy.ci -out="$plan"
    read -rp "Apply this plan? [y/N] " answer
    [[ $answer == y ]] || die "not applied"
    "$run" apply "$plan"
    push
    ;;
esac
