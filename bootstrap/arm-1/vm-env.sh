#!/usr/bin/env bash
# Laptop only: prepare arm-1 for CI access through the tunnel, over the owner's own SSH
# session (ARM1_SSH, the public port 22, ssh-agent). Nothing secret is printed or
# passed as an argument: the tunnel token and the public key go to the VM on stdin.
#
#   $INFRA_CONFIG_DIR/arm-1.vars             also exports ARM1_SSH (user@host of arm-1)
#   $INFRA_CONFIG_DIR/arm-1-ci-ed25519[.pub] CI key pair, created by ci-user if missing
#
# Usage: bootstrap/arm-1/vm-env.sh cloudflared     install or update the tunnel service
#        bootstrap/arm-1/vm-env.sh ci-user         create ci-deploy, install the CI key
#        bootstrap/arm-1/vm-env.sh remove-ci-key   kill switch: CI key out of use
#        bootstrap/arm-1/vm-env.sh status          service, user, key, sshd user limits
#
# Each subcommand can run again; see docs/bootstrap.md.
set -euo pipefail

die() { echo "vm-env.sh: $*" >&2; exit 1; }

conf="${INFRA_CONFIG_DIR:-$HOME/.config/infrastructure}"
here="$(cd "$(dirname "$0")" && pwd)"
run="${ARM1_RUN_SH:-$here/run.sh}" # the test points this at a stub
key="$conf/arm-1-ci-ed25519"
ci_user=ci-deploy

# cloudflared release binary, pinned by version and SHA-256 (from the GitHub release
# notes). Same version as the micro-1 image.
cf_version=2026.12.0
cf_sha256=113022beb797eb4bb1fa4a32f451aac7ea013dbfad1a55ee22b59c424bf2d373

[[ -r "$conf/arm-1.vars" ]] || die "missing $conf/arm-1.vars"
# shellcheck source=/dev/null
source "$conf/arm-1.vars"
: "${ARM1_SSH:?missing in arm-1.vars}"

# Runs a script as root on the VM: remote <script> [args...]; stdin is passed through.
# ARM1_TEST_ROOT is only ever set by vm-env.test.sh, which runs the script locally.
remote() {
  local script=$1
  shift
  ssh -o ControlPath=none "$ARM1_SSH" sudo bash -c "$(printf '%q' "set -euo pipefail; umask 077; r=\${ARM1_TEST_ROOT:-}
$script")" "$@"
}

case ${1:-} in
  cloudflared)
    # $1 version, $2 sha256, tunnel token on stdin. The binary lives next to any other
    # cloudflared on the VM (/usr/local/bin/cloudflared stays untouched); the token is
    # in a root-only environment file, never on a command line.
    # shellcheck disable=SC2016 # expanded by the remote shell
    script='version=$0 sha=$1
IFS= read -r token || true; [[ -n $token ]] || { echo "no tunnel token on stdin" >&2; exit 1; }
dir=/opt/cloudflared/$version
if ! echo "$sha  $r$dir/cloudflared" | sha256sum -c --status 2>/dev/null; then
  install -d -m 755 "$r/opt/cloudflared" "$r$dir"
  tmp=$(mktemp "$r$dir/cloudflared.XXXXXX")
  curl -fsSL -o "$tmp" "https://github.com/cloudflare/cloudflared/releases/download/$version/cloudflared-linux-arm64"
  echo "$sha  $tmp" | sha256sum -c --status || { echo "cloudflared checksum mismatch, left in $tmp" >&2; exit 1; }
  chmod 755 "$tmp"
  mv "$tmp" "$r$dir/cloudflared"
fi
install -d -m 700 "$r/etc/cloudflared"
new=$(mktemp "$r/etc/cloudflared/arm-1.env.XXXXXX")
printf "TUNNEL_TOKEN=%s\n" "$token" >"$new"
mv "$new" "$r/etc/cloudflared/arm-1.env"
new=$(mktemp "$r/etc/systemd/system/cloudflared-arm-1.service.XXXXXX")
cat >"$new" <<EOF
# Written by bootstrap/arm-1/vm-env.sh cloudflared
[Unit]
Description=cloudflared tunnel arm-1-ci (CI access, bootstrap/arm-1)
After=network-online.target
Wants=network-online.target

[Service]
EnvironmentFile=/etc/cloudflared/arm-1.env
# --post-quantum: post-quantum key agreement only, no fallback.
ExecStart=$dir/cloudflared tunnel --no-autoupdate run --post-quantum
DynamicUser=yes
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
    if [[ ! -e $key ]]; then
      ssh-keygen -q -t ed25519 -N '' -C "$ci_user@arm-1" -f "$key"
      echo "created the CI key pair $key"
    fi
    # $0 user name, public key on stdin. The key only works from loopback, that is
    # through the tunnel (cloudflared connects to localhost:22), and restrict turns off
    # forwarding, agent, X11 and PTY.
    # shellcheck disable=SC2016 # expanded by the remote shell
    script='user=$0
IFS= read -r pub || true
[[ $pub =~ ^ssh-ed25519\ [A-Za-z0-9+/=]+ ]] || { echo "no ssh-ed25519 public key on stdin" >&2; exit 1; }
pub=${BASH_REMATCH[0]}
id "$user" >/dev/null 2>&1 || useradd --create-home --shell /bin/bash "$user"
# No password, but not locked ("!"): sshd refuses keys of locked accounts without PAM.
usermod -p "*" "$user"
# k3s install and upgrades need root.
new=$(mktemp "$r/etc/sudoers.d/.$user.XXXXXX")
printf "%s ALL=(ALL) NOPASSWD:ALL\n" "$user" >"$new"
chmod 440 "$new"
visudo -cqf "$new" || { echo "sudoers line refused by visudo, left in $new" >&2; exit 1; }
mv "$new" "$r/etc/sudoers.d/$user"
home=$(getent passwd "$user" | cut -d: -f6)
install -d -m 700 "$r$home/.ssh"
chown "$user:$user" "$r$home/.ssh"
ak=$r$home/.ssh/authorized_keys
new=$(mktemp "$ak.new.XXXXXX")
printf "from=\"127.0.0.1,::1\",restrict %s %s@arm-1\n" "$pub" "$user" >"$new"
chown "$user:$user" "$new"
[[ ! -e $ak ]] || ln "$ak" "$ak.bak-$(date +%Y%m%dT%H%M%S.%N)"
mv "$new" "$ak"
echo "$user: key installed, sudo without password"
limits=$(sshd -T 2>/dev/null | grep -iE "^(allowusers|allowgroups|denyusers|denygroups) " || true)
if [[ -n $limits ]]; then
  echo "WARNING: sshd limits logins; $user may be refused until a drop-in allows it (docs/bootstrap.md):" >&2
  printf "%s\n" "$limits" >&2
fi'
    remote "$script" "$ci_user" <"$key.pub"
    ;;
  remove-ci-key)
    # Kill switch: the key file is renamed, not deleted, so the history stays on the VM.
    # shellcheck disable=SC2016 # expanded by the remote shell
    script='user=$0
home=$(getent passwd "$user" | cut -d: -f6) || { echo "no user $user" >&2; exit 1; }
ak=$r$home/.ssh/authorized_keys
if [[ -e $ak ]]; then
  mv "$ak" "$ak.revoked-$(date +%Y%m%dT%H%M%S.%N)"
  echo "$user: CI key removed; existing sessions keep running until they end"
else
  echo "$user: no CI key installed"
fi'
    remote "$script" "$ci_user"
    ;;
  status)
    # Unit names and counts only: another cloudflared may carry a token on its command line.
    # shellcheck disable=SC2016 # expanded by the remote shell
    script='user=$0
echo "cloudflared-arm-1.service: $(systemctl is-active cloudflared-arm-1.service || true)"
ls -d "$r"/opt/cloudflared/*/ 2>/dev/null | sed "s|^$r|installed: |" || true
echo "cloudflared units:"; systemctl list-units --all --no-legend --plain "cloudflared*" | cut -d" " -f1,3,4 || true
echo "cloudflared processes: $(pgrep -c -x cloudflared || true)"
if home=$(getent passwd "$user" | cut -d: -f6); then
  echo "$user: present"
  if [[ -e $r$home/.ssh/authorized_keys ]]; then ssh-keygen -lf "$r$home/.ssh/authorized_keys"; else echo "$user: no CI key"; fi
  [[ -e $r/etc/sudoers.d/$user ]] && echo "$user: sudo without password"
else
  echo "$user: absent"
fi
echo "sshd user limits:"; sshd -T 2>/dev/null | grep -iE "^(allowusers|allowgroups|denyusers|denygroups) " || echo "  none"'
    remote "$script" "$ci_user"
    ;;
  *) die "usage: $0 cloudflared | ci-user | remove-ci-key | status" ;;
esac
