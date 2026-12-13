#!/usr/bin/env bash
# Laptop only: create the backend's secrets.env on micro-1 without showing any value.
# The random secrets are generated on the VM; the tunnel token goes from the
# bootstrap/micro-1 output to the VM on stdin. Nothing is printed or stored locally.
#
#   $INFRA_CONFIG_DIR/micro-1.vars   also exports MICRO1_SSH (user@host of micro-1)
#
# Usage: bootstrap/micro-1/vm-env.sh init               create secrets.env (never overwrites)
#        bootstrap/micro-1/vm-env.sh copy-ui-password   web UI password to the clipboard
#
# The GitHub App values stay empty until the App exists; see docs/bootstrap.md.
set -euo pipefail

die() { echo "vm-env.sh: $*" >&2; exit 1; }

conf="${INFRA_CONFIG_DIR:-$HOME/.config/infrastructure}"
here="$(cd "$(dirname "$0")" && pwd)"
remote_dir='infrastructure/bootstrap/micro-1' # clone of this repository on the VM

[[ -r "$conf/micro-1.vars" ]] || die "missing $conf/micro-1.vars"
# shellcheck source=/dev/null
source "$conf/micro-1.vars"
: "${MICRO1_SSH:?missing in micro-1.vars}" "${TF_VAR_digger_hostname:?missing in micro-1.vars}"

case ${1:-} in
  init)
    owner=$(gh api user --jq .login) || die "gh is not logged in"
    # Runs on the VM: $1 hostname, $2 GitHub owner, tunnel token on stdin.
    # shellcheck disable=SC2016 # expanded by the remote shell
    remote='set -euo pipefail; umask 077; cd "$HOME/$0"
[[ ! -e secrets.env ]] || { echo "secrets.env exists on the VM, not overwriting" >&2; exit 1; }
IFS= read -r token || true; [[ -n $token ]] || { echo "no tunnel token on stdin" >&2; exit 1; }
{
  printf "DIGGER_HOSTNAME=%s\nGITHUB_ORG=%s\n" "$1" "$2"
  printf "POSTGRES_PASSWORD=%s\n" "$(openssl rand -hex 32)"
  printf "BEARER_AUTH_TOKEN=%s\n" "$(openssl rand -base64 32)"
  printf "HTTP_BASIC_AUTH_USERNAME=admin\n"
  printf "HTTP_BASIC_AUTH_PASSWORD=%s\n" "$(openssl rand -hex 32)"
  printf "TUNNEL_TOKEN=%s\n" "$token"
  printf "GITHUB_APP_ID=\nGITHUB_APP_CLIENT_ID=\nGITHUB_APP_CLIENT_SECRET=\n"
  printf "GITHUB_APP_PRIVATE_KEY_BASE64=\n"
  printf "GITHUB_WEBHOOK_SECRET=%s\n" "$(openssl rand -hex 32)"
} >secrets.env
echo "created secrets.env on $(hostname), mode $(stat -c %a secrets.env)"'
    "$here/run.sh" output -raw tunnel_token |
      ssh -o ControlPath=none "$MICRO1_SSH" bash -c "$(printf '%q' "$remote")" \
        "$remote_dir" "$TF_VAR_digger_hostname" "$owner"
    ;;
  copy-ui-password)
    # shellcheck disable=SC2029 # $remote_dir is meant to expand here
    ssh -o ControlPath=none "$MICRO1_SSH" \
      "sed -n 's/^HTTP_BASIC_AUTH_PASSWORD=//p' \"\$HOME/$remote_dir/secrets.env\"" |
      tr -d '\n' | wl-copy
    echo "web UI password is in the clipboard; user name: admin"
    ;;
  *) die "usage: $0 init | copy-ui-password" ;;
esac
