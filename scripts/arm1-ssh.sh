#!/usr/bin/env bash
# Runs a command on arm-1 through the Cloudflare tunnel and Access. For a workflow step
# (not wired into any workflow yet) and for bootstrap/arm-1/github-env.sh rotate-key.
# Needs cloudflared on PATH.
#
# Environment (the production environment secrets of the same names, the service token
# under the names cloudflared reads):
#   ARM1_SSH_HOSTNAME             tunnel hostname for SSH
#   ARM1_SSH_USER                 login user on arm-1
#   ARM1_SSH_HOST_KEY             "ssh-ed25519 <base64>", the VM's pinned host key
#   ARM1_SSH_PRIVATE_KEY          CI private key (OpenSSH format)
#   TUNNEL_SERVICE_TOKEN_ID       Access service token client id
#   TUNNEL_SERVICE_TOKEN_SECRET   Access service token client secret
#
# Usage: scripts/arm1-ssh.sh <remote command>
#
# The private key goes into a private ssh-agent, never into a file, and leaves the
# environment before any other program starts. The service token is exported only to
# ssh, which hands it to cloudflared (ProxyCommand). The host key must match; key
# exchange is hybrid post-quantum only.
set -euo pipefail

die() { echo "arm1-ssh.sh: $*" >&2; exit 1; }

for v in ARM1_SSH_HOSTNAME ARM1_SSH_USER ARM1_SSH_HOST_KEY ARM1_SSH_PRIVATE_KEY \
  TUNNEL_SERVICE_TOKEN_ID TUNNEL_SERVICE_TOKEN_SECRET; do
  [[ -n ${!v:-} ]] || die "$v is not set"
done
# Shell variables only from here on: no child process inherits them.
key=$ARM1_SSH_PRIVATE_KEY token_id=$TUNNEL_SERVICE_TOKEN_ID token_secret=$TUNNEL_SERVICE_TOKEN_SECRET
unset ARM1_SSH_PRIVATE_KEY TUNNEL_SERVICE_TOKEN_ID TUNNEL_SERVICE_TOKEN_SECRET

[[ $# -gt 0 ]] || die "usage: $0 <remote command>"
[[ $ARM1_SSH_HOST_KEY =~ ^ssh-ed25519\ [A-Za-z0-9+/=]+$ ]] || die "ARM1_SSH_HOST_KEY is not an ssh-ed25519 key"
command -v cloudflared >/dev/null || die "cloudflared is not on PATH"

# ML-KEM first, then Streamlined NTRU Prime under both names (the second one for
# OpenSSH before 9.9, as on ubuntu-24.04 runners). ssh refuses unknown names, so only
# those this client supports are passed.
kex=''
for k in mlkem768x25519-sha256 sntrup761x25519-sha512 sntrup761x25519-sha512@openssh.com; do
  ssh -Q kex | grep -qxF "$k" && kex+="${kex:+,}$k"
done
[[ -n $kex ]] || die "this ssh supports no post-quantum key exchange"

dir=$(mktemp -d)
printf '%s %s\n' "$ARM1_SSH_HOSTNAME" "$ARM1_SSH_HOST_KEY" >"$dir/known_hosts"

eval "$(ssh-agent -s -a "$dir/agent")" >/dev/null
trap 'ssh-agent -k >/dev/null' EXIT
printf '%s\n' "$key" | ssh-add -q -
unset key

# -F none: no user or system ssh_config.
TUNNEL_SERVICE_TOKEN_ID=$token_id TUNNEL_SERVICE_TOKEN_SECRET=$token_secret ssh -F none \
  -o BatchMode=yes \
  -o ControlPath=none \
  -o StrictHostKeyChecking=yes \
  -o UserKnownHostsFile="$dir/known_hosts" \
  -o GlobalKnownHostsFile=/dev/null \
  -o HostKeyAlgorithms=ssh-ed25519 \
  -o KexAlgorithms="$kex" \
  -o IdentityAgent="$SSH_AUTH_SOCK" \
  -o IdentityFile=none \
  -o ProxyCommand='cloudflared access ssh --hostname %h' \
  -l "$ARM1_SSH_USER" \
  "$ARM1_SSH_HOSTNAME" "$*"
