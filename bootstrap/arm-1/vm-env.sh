#!/usr/bin/env bash
# Laptop only: prepare arm-1 for CI access through the tunnel, over the owner's own SSH
# session (ARM1_SSH, the public port 22, ssh-agent). Nothing secret is printed or
# passed as an argument: the tunnel token and the public key go to the VM on stdin.
# The owner's account on the VM needs sudo without a password (sudo -n).
#
#   $INFRA_CONFIG_DIR/arm-1.vars             exports ARM1_SSH (user@host of arm-1) and
#                                            optionally ARM1_CI_USER (default ubuntu)
#   $INFRA_CONFIG_DIR/arm-1-ci-ed25519.pub   CI public key, from github-env.sh rotate-key
#
# Usage: bootstrap/arm-1/vm-env.sh cloudflared     install or update the tunnel service
#        bootstrap/arm-1/vm-env.sh ci-user         add (or replace) the CI key line
#        bootstrap/arm-1/vm-env.sh remove-ci-key   kill switch: remove the CI key line
#        bootstrap/arm-1/vm-env.sh status          service, CI key, sshd user limits
#
# CI user: with ubuntu (the default) ci-user only adds one key line to its
# authorized_keys. Any other name gets its own user with sudo without a password; sshd
# then needs a drop-in that the owner adds by hand (docs/bootstrap.md).
#
# Each subcommand can run again; see docs/bootstrap.md.
set -euo pipefail

die() { echo "vm-env.sh: $*" >&2; exit 1; }

conf="${INFRA_CONFIG_DIR:-$HOME/.config/infrastructure}"
here="$(cd "$(dirname "$0")" && pwd)"
run="${ARM1_RUN_SH:-$here/run.sh}" # the test points this at a stub

# cloudflared release binary, pinned by version and SHA-256 (from the GitHub release
# notes). Same version as the micro-1 image.
cf_version=2026.12.0
cf_sha256=113022beb797eb4bb1fa4a32f451aac7ea013dbfad1a55ee22b59c424bf2d373

[[ -r "$conf/arm-1.vars" ]] || die "missing $conf/arm-1.vars"
# shellcheck source=/dev/null
source "$conf/arm-1.vars"
: "${ARM1_SSH:?missing in arm-1.vars}"
ci_user=${ARM1_CI_USER:-ubuntu}
[[ $ci_user =~ ^[a-z_][a-z0-9_-]*$ ]] || die "ARM1_CI_USER is not a user name"

# The CI key line ends with this comment: remove-ci-key removes exactly that line.
marker=arm-1-ci-tunnel-key

# Runs a script as root on the VM: remote <script> [args...]; stdin is passed through.
# ARM1_TEST_ROOT is only ever set by vm-env.test.sh, which runs the script locally.
remote() {
  local script=$1
  shift
  ssh -o ControlPath=none "$ARM1_SSH" sudo -n bash -c "$(printf '%q' "set -euo pipefail; umask 077; r=\${ARM1_TEST_ROOT:-}
$script")" "$@"
}

case ${1:-} in
  cloudflared)
    # $0 version, $1 sha256, tunnel token on stdin. The binary lives next to any other
    # cloudflared on the VM (/usr/local/bin/cloudflared stays untouched). The token is in
    # a root-only file of its own; systemd hands it to the service as a credential, so it
    # is neither on a command line nor in the process environment.
    # shellcheck disable=SC2016 # expanded by the remote shell
    script='version=$0 sha=$1
IFS= read -r token || true; [[ -n $token ]] || { echo "no tunnel token on stdin" >&2; exit 1; }
dir=/opt/cloudflared/$version
if ! echo "$sha  $r$dir/cloudflared" | sha256sum -c --status >/dev/null 2>&1; then
  install -d -m 755 "$r/opt/cloudflared" "$r$dir"
  tmp=$(mktemp "$r$dir/cloudflared.XXXXXX")
  curl -fsSL -o "$tmp" "https://github.com/cloudflare/cloudflared/releases/download/$version/cloudflared-linux-arm64"
  echo "$sha  $tmp" | sha256sum -c --status || { echo "cloudflared checksum mismatch, left in $tmp" >&2; exit 1; }
  chmod 755 "$tmp"
  mv "$tmp" "$r$dir/cloudflared"
fi
install -d -m 700 "$r/etc/cloudflared-arm-1"
new=$(mktemp "$r/etc/cloudflared-arm-1/token.XXXXXX")
printf "%s\n" "$token" >"$new"
mv "$new" "$r/etc/cloudflared-arm-1/token"
new=$(mktemp "$r/etc/systemd/system/cloudflared-arm-1.service.XXXXXX")
cat >"$new" <<EOF
# Written by bootstrap/arm-1/vm-env.sh cloudflared
[Unit]
Description=cloudflared tunnel arm-1-ci (CI access, bootstrap/arm-1)
After=network-online.target
Wants=network-online.target

[Service]
LoadCredential=token:/etc/cloudflared-arm-1/token
# --post-quantum: post-quantum key agreement only, no fallback. %d: credentials directory.
ExecStart=$dir/cloudflared tunnel --no-autoupdate run --post-quantum --token-file %d/token
DynamicUser=yes
NoNewPrivileges=yes
CapabilityBoundingSet=
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectKernelLogs=yes
# Netlink: Go reads the network interfaces through it.
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK
SystemCallFilter=@system-service
Restart=on-failure
RestartSec=5s

[Install]
WantedBy=multi-user.target
EOF
chmod 644 "$new"
mv "$new" "$r/etc/systemd/system/cloudflared-arm-1.service"
systemctl daemon-reload
systemctl enable cloudflared-arm-1.service
systemctl restart cloudflared-arm-1.service
echo "cloudflared $version: cloudflared-arm-1.service $(systemctl is-active cloudflared-arm-1.service)"'
    "$run" output -raw tunnel_token | remote "$script" "$cf_version" "$cf_sha256"
    ;;
  ci-user)
    [[ -r "$conf/arm-1-ci-ed25519.pub" ]] ||
      die "missing $conf/arm-1-ci-ed25519.pub: bootstrap/arm-1/github-env.sh rotate-key creates it"
    mode=create
    [[ $ci_user != ubuntu ]] || mode=existing
    # $0 user, $1 marker, $2 create|existing, public key on stdin. The key line only works
    # from loopback, that is through the tunnel (cloudflared connects to localhost:22),
    # and restrict turns off forwarding, agent, X11 and PTY. Other lines of
    # authorized_keys stay as they are, in their order; a copy is kept first.
    # shellcheck disable=SC2016 # expanded by the remote shell
    script='user=$0 marker=$1 mode=$2
IFS= read -r pub || true
[[ $pub =~ ^ssh-ed25519\ [A-Za-z0-9+/=]+ ]] || { echo "no ssh-ed25519 public key on stdin" >&2; exit 1; }
pub=${BASH_REMATCH[0]}
if [[ $mode == create ]]; then
  id "$user" >/dev/null 2>&1 || useradd --create-home --shell /bin/bash "$user"
  # No password, but not locked ("!"): sshd refuses keys of locked accounts without PAM.
  usermod -p "*" "$user"
  # k3s install and upgrades need root.
  new=$(mktemp "$r/etc/sudoers.d/.$user.XXXXXX")
  printf "%s ALL=(ALL) NOPASSWD:ALL\n" "$user" >"$new"
  chmod 440 "$new"
  visudo -cqf "$new" || { echo "sudoers line refused by visudo, left in $new" >&2; exit 1; }
  mv "$new" "$r/etc/sudoers.d/$user"
else
  id "$user" >/dev/null 2>&1 || { echo "no user $user on the VM" >&2; exit 1; }
fi
home=$(getent passwd "$user" | cut -d: -f6)
if [[ ! -d $r$home/.ssh ]]; then
  install -d -m 700 "$r$home/.ssh"
  chown "$user:$user" "$r$home/.ssh"
fi
ak=$r$home/.ssh/authorized_keys
new=$(mktemp "$ak.new.XXXXXX")
if [[ -e $ak ]]; then
  cp -p "$ak" "$ak.bak-$(date +%Y%m%dT%H%M%S.%N)"
  # Exit 1 is "no line left"; anything else (a read error) stops before the move.
  grep -v " $marker\$" "$ak" >"$new" || [[ $? == 1 ]]
  # Every line of the old file except the marked one, or stop before the move.
  [[ $(grep -c "" "$new") == $(($(grep -c "" "$ak") - $(grep -c " $marker\$" "$ak" || true))) ]] ||
    { echo "line count mismatch in $new, $ak left unchanged" >&2; exit 1; }
  chown --reference="$ak" "$new"
  chmod --reference="$ak" "$new"
else
  chown "$user:$user" "$new"
fi
printf "from=\"127.0.0.1,::1\",restrict %s %s\n" "$pub" "$marker" >>"$new"
mv "$new" "$ak"
echo "$user: CI key line installed ($(grep -vc " $marker\$" "$ak" || true) other lines kept)"
limits=$(sshd -T 2>/dev/null | grep -iE "^(allowusers|allowgroups|denyusers|denygroups) " || true)
if [[ -n $limits ]] && ! grep -qiE "^allowusers( .*)? $user(@| |\$)" <<<"$limits"; then
  echo "WARNING: sshd limits logins and may refuse $user until the owner adds a drop-in (docs/bootstrap.md):" >&2
  printf "%s\n" "$limits" >&2
fi'
    remote "$script" "$ci_user" "$marker" "$mode" <"$conf/arm-1-ci-ed25519.pub"
    ;;
  remove-ci-key)
    # Kill switch: removes only the marked line; a copy of the file is kept first.
    # shellcheck disable=SC2016 # expanded by the remote shell
    script='user=$0 marker=$1
home=$(getent passwd "$user" | cut -d: -f6) || { echo "no user $user" >&2; exit 1; }
ak=$r$home/.ssh/authorized_keys
if [[ -e $ak ]] && grep -q " $marker\$" "$ak"; then
  cp -p "$ak" "$ak.bak-$(date +%Y%m%dT%H%M%S.%N)"
  new=$(mktemp "$ak.new.XXXXXX")
  grep -v " $marker\$" "$ak" >"$new" || [[ $? == 1 ]]
  # Every line of the old file except the marked one, or stop before the move.
  [[ $(grep -c "" "$new") == $(($(grep -c "" "$ak") - $(grep -c " $marker\$" "$ak" || true))) ]] ||
    { echo "line count mismatch in $new, $ak left unchanged" >&2; exit 1; }
  chown --reference="$ak" "$new"
  chmod --reference="$ak" "$new"
  mv "$new" "$ak"
  echo "$user: CI key removed; existing sessions keep running until they end"
else
  echo "$user: no CI key installed"
fi'
    remote "$script" "$ci_user" "$marker"
    ;;
  status)
    # Unit names and counts only: another cloudflared may carry a token on its command line.
    # shellcheck disable=SC2016 # expanded by the remote shell
    script='user=$0 marker=$1
echo "cloudflared-arm-1.service: $(systemctl is-active cloudflared-arm-1.service || true)"
ls -d "$r"/opt/cloudflared/*/ 2>/dev/null | sed "s|^$r|installed: |" || true
[[ -e $r/etc/cloudflared-arm-1/token ]] && echo "tunnel token: present"
echo "cloudflared units:"; systemctl list-units --all --no-legend --plain "cloudflared*" | cut -d" " -f1,3,4 || true
echo "cloudflared processes: $(pgrep -c -x cloudflared || true)"
if home=$(getent passwd "$user" | cut -d: -f6); then
  ak=$r$home/.ssh/authorized_keys
  if [[ -e $ak ]] && grep -q " $marker\$" "$ak"; then
    echo "$user: CI key $(grep " $marker\$" "$ak" | ssh-keygen -lf - | cut -d" " -f2)"
  else
    echo "$user: no CI key"
  fi
  [[ -e $r/etc/sudoers.d/$user ]] && echo "$user: sudo without password (sudoers.d/$user)"
else
  echo "$user: absent"
fi
echo "sshd user limits:"; sshd -T 2>/dev/null | grep -iE "^(allowusers|allowgroups|denyusers|denygroups) " || echo "  none"'
    remote "$script" "$ci_user" "$marker"
    ;;
  *) die "usage: $0 cloudflared | ci-user | remove-ci-key | status" ;;
esac
