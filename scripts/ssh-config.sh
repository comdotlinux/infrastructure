#!/usr/bin/env bash
# Laptop only: prints the ssh_config Host blocks for the owner's SSH to arm-1 and
# micro-1 through Cloudflare tunnels and Access (docs/ssh-access.md). Writes nothing:
# copy the output into ~/.ssh/config by hand.
#
#   $INFRA_CONFIG_DIR/arm-1.vars     exports TF_VAR_owner_ssh_hostname, ARM1_SSH
#   $INFRA_CONFIG_DIR/micro-1.vars   exports TF_VAR_ssh_hostname, MICRO1_SSH
#
# The user of each block is the user part of ARM1_SSH / MICRO1_SSH (user@host).
# Usage: scripts/ssh-config.sh
set -euo pipefail

die() { echo "ssh-config.sh: $*" >&2; exit 1; }

conf="${INFRA_CONFIG_DIR:-$HOME/.config/infrastructure}"

# block <alias> <hostname> <user@host>
block() {
  local user=${3%@*}
  [[ $2 =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || die "$1: hostname is not a DNS name"
  [[ $3 == *@* && $user =~ ^[a-z_][a-z0-9_-]*$ ]] || die "$1: no user@ in the SSH variable"
  printf 'Host %s\n  HostName %s\n  User %s\n  ProxyCommand cloudflared access ssh --hostname %%h\n\n' "$1" "$2" "$user"
}

for f in arm-1.vars micro-1.vars; do
  [[ -r "$conf/$f" ]] || die "missing $conf/$f"
done
# shellcheck source=/dev/null
source "$conf/arm-1.vars"
# shellcheck source=/dev/null
source "$conf/micro-1.vars"

echo "# arm-1 and micro-1 through Cloudflare tunnels and Access (docs/ssh-access.md)"
block arm-1-access "${TF_VAR_owner_ssh_hostname:?missing in arm-1.vars}" "${ARM1_SSH:?missing in arm-1.vars}"
block micro-1-access "${TF_VAR_ssh_hostname:?missing in micro-1.vars}" "${MICRO1_SSH:?missing in micro-1.vars}"
