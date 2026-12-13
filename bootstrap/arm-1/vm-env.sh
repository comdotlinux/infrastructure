#!/usr/bin/env bash
# Laptop only: prepare arm-1 for CI access through the tunnel, over the owner's own SSH
# session (ARM1_SSH, the public port 22, ssh-agent). Nothing secret is printed or
# passed as an argument: the tunnel token and the public key go to the VM on stdin.
# The owner's account on the VM needs sudo without a password (sudo -n).
#
#   $INFRA_CONFIG_DIR/arm-1.vars             exports ARM1_SSH (user@host of arm-1),
#                                            TF_VAR_auth_hostname and optionally
#                                            ARM1_CI_USER (default ubuntu)
#   $INFRA_CONFIG_DIR/arm-1-ci-ed25519.pub   CI public key, from github-env.sh rotate-key
#
# Usage: bootstrap/arm-1/vm-env.sh cloudflared     install or update the tunnel service
#        bootstrap/arm-1/vm-env.sh ci-user         add (or replace) the CI key line
#        bootstrap/arm-1/vm-env.sh remove-ci-key   kill switch: remove the CI key line
#        bootstrap/arm-1/vm-env.sh authentik-secrets  namespace authentik and its Secrets
#        bootstrap/arm-1/vm-env.sh status          service, CI key, sshd user limits,
#                                                  names of the authentik Secrets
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
state_run="${STATE_RUN_SH:-$here/../state/run.sh}"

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
  authentik-secrets)
    # Namespace authentik and the Secrets that stacks/authentik references by name. The
    # values go to the VM on stdin, one per line, and from there to kubectl as base64 in
    # a manifest on stdin: never in an argument list, a file or the output.
    #   cloudflared-authentik  token: tunnel token (bootstrap/arm-1), replaced each run
    #   backup-s3              ACCESS_KEY_ID, ACCESS_SECRET_KEY, ENDPOINT_URL, REGION
    #                          (bootstrap/state), replaced each run
    #   authentik-env          AUTHENTIK_WEB__BASE_URL, replaced each run
    #   authentik-secret-key   AUTHENTIK_SECRET_KEY, made once on the VM (openssl rand 60)
    #                          and then kept: a new one logs everybody out and breaks
    #                          existing signed data
    #   authentik-bootstrap    AUTHENTIK_BOOTSTRAP_PASSWORD_HASH, made once from a password
    #                          typed here; authentik reads it on its first start only
    # shellcheck disable=SC2016 # expanded by the remote shell
    probe='k3s kubectl -n authentik get secret authentik-bootstrap >/dev/null 2>&1 && echo present || echo absent'
    password=
    if [[ $(remote "$probe" </dev/null) == absent ]]; then
      IFS= read -rs -p "Password for akadmin (not shown): " password
      echo >&2
      IFS= read -rs -p "Again: " again
      echo >&2
      [[ -n $password ]] || die "empty password"
      [[ $password == "$again" ]] || die "the passwords differ"
      unset again
    fi
    [[ ${TF_VAR_auth_hostname:-} =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] ||
      die "TF_VAR_auth_hostname in arm-1.vars is not a hostname"
    # shellcheck disable=SC2016 # expanded by the remote shell
    script='k="k3s kubectl"
for v in token base_url key_id access_secret endpoint region; do
  IFS= read -r "$v" || true
  [[ -n ${!v} ]] || { echo "no $v on stdin" >&2; exit 1; }
done
IFS= read -r password || true
[[ $base_url =~ ^https://[a-z0-9.-]+$ ]] || { echo "base URL is not https://<hostname>" >&2; exit 1; }
[[ $endpoint =~ ^https://[a-z0-9.-]+$ ]] || { echo "endpoint is not https://<hostname>" >&2; exit 1; }
b64() { printf "%s" "$1" | base64 -w0; }
# secret <name> <apply|create> [<key> <value>]...: a manifest on stdin, values as base64.
secret() {
  local name=$1 verb=$2
  shift 2
  {
    printf "apiVersion: v1\nkind: Secret\nmetadata:\n  name: %s\n  namespace: authentik\ntype: Opaque\ndata:\n" "$name"
    while (($#)); do printf "  %s: %s\n" "$1" "$(b64 "$2")"; shift 2; done
  } | if [[ $verb == apply ]]; then
    $k apply --server-side --field-manager=vm-env -f - >/dev/null
  else
    $k create -f - >/dev/null
  fi
  echo "Secret $name: $verb"
}
$k get namespace authentik >/dev/null 2>&1 || $k create namespace authentik >/dev/null
echo "namespace authentik: present"
secret cloudflared-authentik apply token "$token"
secret backup-s3 apply ACCESS_KEY_ID "$key_id" ACCESS_SECRET_KEY "$access_secret" ENDPOINT_URL "$endpoint" REGION "$region"
secret authentik-env apply AUTHENTIK_WEB__BASE_URL "$base_url"
if $k -n authentik get secret authentik-secret-key >/dev/null 2>&1; then
  echo "Secret authentik-secret-key: kept"
else
  secret authentik-secret-key create AUTHENTIK_SECRET_KEY "$(openssl rand 60 | base64 -w0)"
fi
if $k -n authentik get secret authentik-bootstrap >/dev/null 2>&1; then
  echo "Secret authentik-bootstrap: kept"
elif [[ -n $password ]]; then
  # Django 5.2 (authentik 2026.11) default: pbkdf2_sha256, 1000000 iterations, a salt of
  # 22 characters from [A-Za-z0-9]. The password reaches python3 on stdin.
  hash=$(printf "%s" "$password" | python3 -c "import base64, hashlib, secrets, string, sys
pw = sys.stdin.buffer.read()
salt = \"\".join(secrets.choice(string.ascii_letters + string.digits) for _ in range(22))
digest = base64.b64encode(hashlib.pbkdf2_hmac(\"sha256\", pw, salt.encode(), 1000000)).decode()
print(\"pbkdf2_sha256\$1000000\$\" + salt + \"\$\" + digest)")
  secret authentik-bootstrap create AUTHENTIK_BOOTSTRAP_PASSWORD_HASH "$hash"
else
  echo "no password on stdin for authentik-bootstrap" >&2
  exit 1
fi
if $k -n authentik get deployment cloudflared >/dev/null 2>&1; then
  $k -n authentik rollout restart deployment cloudflared >/dev/null
  echo "deployment cloudflared: restarted"
fi'
    {
      "$run" output -raw authentik_tunnel_token
      printf '\nhttps://%s\n' "$TF_VAR_auth_hostname"
      for o in backup_s3_access_key_id backup_s3_secret_access_key backup_s3_endpoint backup_s3_region; do
        "$state_run" output -raw "$o"
        echo
      done
      printf '%s\n' "$password"
    } | remote "$script"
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
echo "sshd user limits:"; sshd -T 2>/dev/null | grep -iE "^(allowusers|allowgroups|denyusers|denygroups) " || echo "  none"
echo "Secrets in namespace authentik (names only):"; k3s kubectl -n authentik get secrets -o name 2>/dev/null || echo "  none"'
    remote "$script" "$ci_user" "$marker"
    ;;
  *) die "usage: $0 cloudflared | ci-user | remove-ci-key | authentik-secrets | status" ;;
esac
