#!/usr/bin/env bash
# Laptop only, once per VM: daily unattended installation of every package update, with
# a reboot at night when one is needed (docs/vm-updates.md). Safe to run again. Ubuntu's
# default installs security updates only and never reboots.
#
# Usage: scripts/vm-auto-updates.sh arm-1 | micro-1
#
#   $INFRA_CONFIG_DIR/arm-1.vars, micro-1.vars   export ARM1_SSH, MICRO1_SSH
set -euo pipefail

die() { echo "vm-auto-updates: $*" >&2; exit 1; }
conf="${INFRA_CONFIG_DIR:-$HOME/.config/infrastructure}"

# Reboot after the 03:00 UTC database backup, and never both VMs at once.
case ${1:-} in
  micro-1) var=MICRO1_SSH reboot=04:00 ;;
  arm-1) var=ARM1_SSH reboot=04:30 ;;
  *) die "usage: $0 arm-1 | micro-1" ;;
esac
[[ -r "$conf/$1.vars" ]] || die "missing $conf/$1.vars"
# shellcheck source=/dev/null
source "$conf/$1.vars"
host=${!var:-}
[[ -n $host ]] || die "$var missing in $1.vars"

# origin=*: every apt repository configured on the VM, Docker's and Cloudflare's too.
# confold: a changed config file such as sshd_config keeps the VM's version; without it
# such a package is skipped.
settings='// Written by scripts/vm-auto-updates.sh (docs/vm-updates.md)
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
Unattended-Upgrade::Origins-Pattern { "origin=*"; };
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-WithUsers "true";
Unattended-Upgrade::Automatic-Reboot-Time "'$reboot'";
Dpkg::Options { "--force-confdef"; "--force-confold"; };'

# On the VM, settings on stdin, $0 the reboot time. The first run starts at once as a
# systemd job, so it survives a lost SSH connection.
# shellcheck disable=SC2016 # expanded by the remote shell
remote='set -euo pipefail
[[ $(timedatectl show --property=Timezone --value) == *UTC ]] || { echo "the VM is not on UTC: check the reboot time" >&2; exit 1; }
command -v unattended-upgrade >/dev/null || sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq unattended-upgrades
sudo tee /etc/apt/apt.conf.d/52infrastructure-auto-updates >/dev/null
apt-config dump | grep -F "Unattended-Upgrade::Automatic-Reboot-Time \"$0\";" >/dev/null || { echo "apt does not use the new settings" >&2; exit 1; }
sudo systemctl enable --now apt-daily.timer apt-daily-upgrade.timer
sudo systemd-run --quiet --no-block --unit="auto-updates-first-run-$(date +%s)" sh -c "apt-get update && unattended-upgrade"'
ssh -o ControlPath=none "$host" bash -c "$(printf '%q' "$remote")" "$reboot" <<<"$settings"
echo "$1: daily updates are on, a first run is under way (log: /var/log/unattended-upgrades/). Reboot, if needed, at $reboot UTC."
