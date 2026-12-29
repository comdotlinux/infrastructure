#!/usr/bin/env bash
# Laptop only: prepare arm-1 for CI access through the tunnel, over the owner's own SSH
# session (ARM1_SSH: the public port 22, or the arm-1-access alias through Cloudflare
# Access from docs/ssh-access.md; ssh-agent). Nothing secret is printed or
# passed as an argument: tokens, keys and passwords go to the VM and to the OCI CLI on
# stdin.
# The owner's account on the VM needs sudo without a password (sudo -n).
#
#   $INFRA_CONFIG_DIR/arm-1.vars             exports ARM1_SSH (user@host of arm-1),
#                                            TF_VAR_auth_hostname,
#                                            TF_VAR_oidc_demo_hostname,
#                                            TF_VAR_pgadmin_hostname, TF_VAR_owner_email
#                                            and optionally ARM1_CI_USER (default ubuntu)
#   $INFRA_CONFIG_DIR/arm-1-ci-ed25519.pub   CI public key, from github-env.sh rotate-key
#
# Usage: bootstrap/arm-1/vm-env.sh cloudflared     install or update the tunnel service
#        bootstrap/arm-1/vm-env.sh ci-user         add (or replace) the CI key line
#        bootstrap/arm-1/vm-env.sh remove-ci-key   kill switch: remove the CI key line
#        bootstrap/arm-1/vm-env.sh authentik-secrets  Vault copies, then namespace
#                                                  authentik and its Secrets
#        bootstrap/arm-1/vm-env.sh restore-secrets  the same Secrets from the Vault only
#        bootstrap/arm-1/vm-env.sh identity-secrets  asks for the Google client and the
#                                                  authentik API token; Vault copies, then
#                                                  namespace oidc-demo and the step 6 Secrets
#        bootstrap/arm-1/vm-env.sh identity-sources-secrets  asks for the GitHub OAuth app
#                                                  and the Apple Services ID, Team ID, Key ID
#                                                  and .p8 file path; Vault copies, then the
#                                                  Secrets authentik-github and authentik-apple
#        bootstrap/arm-1/vm-env.sh turnstile-secrets  the Turnstile widget's site key and
#                                                  secret from this stack's state; Vault
#                                                  copies, then the Secret authentik-turnstile
#        bootstrap/arm-1/vm-env.sh pgadmin-secrets  asks for the authentik API token of
#                                                  pgAdmin; Vault copies, then namespace
#                                                  pgadmin and its Secrets
#        bootstrap/arm-1/vm-env.sh check           Secrets against their Vault copies,
#                                                  by hash: match or mismatch per name
#        bootstrap/arm-1/vm-env.sh status          service, CI key, sshd user limits,
#                                                  names of the authentik Secrets
#
# authentik-secrets, restore-secrets, identity-secrets, identity-sources-secrets, turnstile-secrets, pgadmin-secrets
# and check use the owner's OCI CLI session
# (~/.local/bin/oci, profile DEFAULT, `oci session authenticate`) for the Oracle Vault
# from bootstrap/state.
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
cf_version=2026.12.2
cf_sha256=4dcab96c353485a9b7f3919c2762f2875560553469460c821a696b6f16e2d947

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

# --- authentik: Secrets on arm-1 and their Oracle Vault copies ----------------------
# One line per value: <Vault secret name> <namespace> <Secret> <type> <key> <source>.
# source "state": read from OpenTofu state or arm-1.vars on every run and replaced;
# "once": made on the laptop the first time, then read back from the Vault and never
# replaced; "typed": typed at a prompt on every run (Enter keeps the Vault copy) and
# replaced. Every value of these Secrets has a Vault copy, except the fixed database
# user name. The akadmin password itself is only in the Vault ($admin_pw), never on arm-1.
vault_items='authentik-tunnel-token authentik cloudflared-authentik Opaque token state
authentik-base-url authentik authentik-env Opaque AUTHENTIK_WEB__BASE_URL state
authentik-backup-s3-access-key-id authentik backup-s3 Opaque ACCESS_KEY_ID state
authentik-backup-s3-secret-access-key authentik backup-s3 Opaque ACCESS_SECRET_KEY state
authentik-backup-s3-endpoint authentik backup-s3 Opaque ENDPOINT_URL state
authentik-backup-s3-region authentik backup-s3 Opaque REGION state
authentik-secret-key authentik authentik-secret-key Opaque AUTHENTIK_SECRET_KEY once
authentik-db-owner-password authentik authentik-db-owner kubernetes.io/basic-auth password once
authentik-bootstrap-password-hash authentik authentik-bootstrap Opaque AUTHENTIK_BOOTSTRAP_PASSWORD_HASH once'
# Milestone 2 step 6 (identity-secrets), read by stacks/identity and the demo application.
identity_items='authentik-google-client-id authentik authentik-google Opaque client_id typed
authentik-google-client-secret authentik authentik-google Opaque client_secret typed
authentik-ci-api-token authentik authentik-ci-token Opaque token typed
authentik-oidc-demo-client-secret oidc-demo oidc-demo Opaque OIDC_CLIENT_SECRET once
authentik-oidc-demo-root-url oidc-demo oidc-demo Opaque OIDC_ROOT_URL state'
# The GitHub and Apple sources (identity-sources-secrets), read by stacks/identity. The
# Apple private key is the .p8 file's PEM text; its path is typed, not the key.
sources_items='authentik-github-client-id authentik authentik-github Opaque client_id typed
authentik-github-client-secret authentik authentik-github Opaque client_secret typed
authentik-apple-client-id authentik authentik-apple Opaque client_id typed
authentik-apple-team-id authentik authentik-apple Opaque team_id typed
authentik-apple-key-id authentik authentik-apple Opaque key_id typed
authentik-apple-private-key authentik authentik-apple Opaque private_key typed'
# The Cloudflare Turnstile widget of authentik.tf (turnstile-secrets), read by
# stacks/identity for its captcha stage. Each Vault name is its output name with "_".
turnstile_items='authentik-turnstile-site-key authentik authentik-turnstile Opaque site_key state
authentik-turnstile-secret-key authentik authentik-turnstile Opaque secret_key state'
# pgAdmin (pgadmin-secrets), read by stacks/pgadmin. The "authentik-" prefix keeps them
# out of the pipeline's Vault policy (bootstrap/state), like the other names here.
pgadmin_items='authentik-pgadmin-default-email pgadmin pgadmin-bootstrap Opaque PGADMIN_DEFAULT_EMAIL state
authentik-pgadmin-default-password pgadmin pgadmin-bootstrap Opaque PGADMIN_DEFAULT_PASSWORD once
authentik-pgadmin-hostname pgadmin pgadmin-hostname Opaque hostname state
authentik-pgadmin-api-token pgadmin pgadmin-authentik-token Opaque token typed'
declare -A ns_of secret_of type_of key_of source_of made_by
item() { ns_of[$1]=$2 secret_of[$1]=$3 type_of[$1]=$4 key_of[$1]=$5 source_of[$1]=$6; }
names=() identity_names=() sources_names=() turnstile_names=() pgadmin_names=()
while read -r -a f; do names+=("${f[0]}") && item "${f[@]}"; done <<<"$vault_items"
while read -r -a f; do identity_names+=("${f[0]}") && item "${f[@]}" && made_by[${f[0]}]=identity-secrets; done <<<"$identity_items"
while read -r -a f; do sources_names+=("${f[0]}") && item "${f[@]}" && made_by[${f[0]}]=identity-sources-secrets; done <<<"$sources_items"
while read -r -a f; do turnstile_names+=("${f[0]}") && item "${f[@]}" && made_by[${f[0]}]=turnstile-secrets; done <<<"$turnstile_items"
while read -r -a f; do pgadmin_names+=("${f[0]}") && item "${f[@]}" && made_by[${f[0]}]=pgadmin-secrets; done <<<"$pgadmin_items"
admin_pw=authentik-admin-password

# The owner's OCI CLI with the session from `oci session authenticate`.
oci="${OCI_CLI:-$HOME/.local/bin/oci}" # the test points this at a stub
export OCI_CLI_PROFILE="${OCI_CLI_PROFILE:-DEFAULT}" OCI_CLI_AUTH=security_token

# vault_open: checks the session, reads the vault from bootstrap/state and lists its
# active secrets as "<name> <id>" lines in $vault_ids.
vault_open() {
  [[ -x $oci ]] || die "no OCI CLI at $oci (set OCI_CLI)"
  "$oci" session validate --local </dev/null >/dev/null 2>&1 ||
    die "no valid OCI CLI session for profile $OCI_CLI_PROFILE (it lasts about an hour): run '$oci session authenticate', then this again"
  vault=$("$state_run" output -raw vault_id) || die "no vault_id in bootstrap/state"
  vault_key=$("$state_run" output -raw vault_key_id) || die "no vault_key_id in bootstrap/state"
  vault_compartment=$("$state_run" output -raw vault_compartment_id) || die "no vault_compartment_id in bootstrap/state"
  vault_ids=$("$oci" vault secret list --compartment-id "$vault_compartment" --vault-id "$vault" \
    --lifecycle-state ACTIVE --all --query 'data[].["secret-name", id]' --raw-output </dev/null) ||
    die "cannot list the secrets of the vault"
  # An empty vault prints nothing.
  vault_ids=$(printf '%s' "$vault_ids" | python3 -I -c 'import json, sys
t = sys.stdin.read()
for name, sid in json.loads(t) if t.strip() else []:
    print(name, sid)')
}
vault_id() { awk -v n="$1" '$1 == n { print $2 }' <<<"$vault_ids"; }
# vault_get <name>: the current version, decoded, on stdout.
vault_get() {
  local id
  id=$(vault_id "$1")
  [[ -n $id ]] || return 1
  "$oci" secrets secret-bundle get --secret-id "$id" --query 'data."secret-bundle-content".content' \
    --raw-output </dev/null | base64 -d
}
# vault_put <name> <value> [description]: creates the secret, or adds a version if the
# value changed. The value reaches the CLI as JSON on stdin (--from-json), never as an
# argument.
vault_put() {
  local name=$1 id old desc=${3:-"${secret_of[$1]:-}/${key_of[$1]:-} in namespace ${ns_of[$1]:-} on arm-1, bootstrap/arm-1/vm-env.sh"}
  id=$(vault_id "$name")
  if [[ -n $id ]]; then
    old=$(vault_get "$name") || die "cannot read the Vault copy $name"
    [[ $old != "$2" ]] || { echo "Vault $name: unchanged"; return; }
    printf '{"secretContentContent": "%s"}' "$(printf '%s' "$2" | base64 -w0)" |
      "$oci" vault secret update-base64 --secret-id "$id" --force --wait-for-state ACTIVE \
        --from-json file:///dev/stdin >/dev/null || die "cannot add a version to $name"
    echo "Vault $name: new version"
  else
    printf '{"secretContentContent": "%s"}' "$(printf '%s' "$2" | base64 -w0)" |
      "$oci" vault secret create-base64 --compartment-id "$vault_compartment" --vault-id "$vault" \
        --key-id "$vault_key" --secret-name "$name" --wait-for-state ACTIVE --from-json file:///dev/stdin \
        --description "$desc" \
        >/dev/null || die "cannot create $name"
    echo "Vault $name: created"
  fi
}
# valid <name> <value>: refuses empty values and values of the wrong form before anything
# is written. Messages never show the value.
valid() {
  [[ -n $2 ]] || die "no value for $1"
  case $1 in
    authentik-base-url | authentik-backup-s3-endpoint | authentik-oidc-demo-root-url)
      [[ $2 =~ ^https://[a-z0-9.-]+$ ]] || die "$1 is not https://<hostname>"
      ;;
    authentik-google-client-id)
      [[ $2 == *.apps.googleusercontent.com ]] || die "$1 does not end in .apps.googleusercontent.com (value not shown)"
      ;;
    authentik-apple-client-id)
      # A Services ID is a reverse-domain identifier; stacks/identity joins it with ";".
      [[ $2 =~ ^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$ ]] || die "$1 is not a Services ID like org.example.auth (value not shown)"
      ;;
    authentik-apple-team-id | authentik-apple-key-id)
      [[ $2 =~ ^[A-Z0-9]{10}$ ]] || die "$1 is not 10 upper-case letters or digits (value not shown)"
      ;;
    authentik-apple-private-key)
      [[ $2 == "-----BEGIN PRIVATE KEY-----"$'\n'*$'\n'"-----END PRIVATE KEY-----" ]] ||
        die "$1 is not the PEM text of a .p8 file (value not shown)"
      ;;
    authentik-pgadmin-hostname)
      [[ $2 =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] || die "$1 is not a hostname"
      ;;
    authentik-pgadmin-default-email)
      [[ $2 =~ ^[^[:space:]@]+@[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?\.[A-Za-z]+$ ]] || die "$1 is not an email address (value not shown)"
      ;;
    authentik-turnstile-site-key | authentik-turnstile-secret-key)
      [[ $2 =~ ^[0-9]x[A-Za-z0-9_-]+$ ]] || die "$1 is not a Turnstile key like 0x4AAA... (value not shown)"
      ;;
  esac
}
# read_typed <Vault name>...: each "typed" value into $val, from a prompt that does not
# echo; Enter keeps the Vault copy. For authentik-apple-private-key the prompt asks for
# the path of the .p8 file, and the file's text is the value.
read_typed() {
  local name v
  for name in "$@"; do
    [[ ${source_of[$name]} == typed ]] || continue
    v=''
    if [[ $name == authentik-apple-private-key ]]; then
      IFS= read -r -p "$name: path of the .p8 file (Enter keeps the Vault copy): " v || true
      if [[ $v == -----BEGIN* ]]; then
        # Pasted key text: take the remaining lines off the tty so they never reach the shell or its history.
        while IFS= read -rs -t 1 _; do :; done
        die "$name: type the path of the .p8 file, not the key"
      fi
      v=${v#"${v%%[![:space:]]*}"} v=${v%"${v##*[![:space:]]}"}
      v=${v#[\"\']} v=${v%[\"\']} v=${v/#\~/$HOME} # drag-and-drop adds quotes
      if [[ -n $v ]]; then
        [[ -f $v && -r $v ]] || die "$name: cannot read the file $v"
        (($(stat -c %s -- "$v") <= 4096)) || die "$name: $v is larger than 4096 bytes, not a .p8 file"
        v=$(<"$v") v=${v//$'\r'/}
      fi
    else
      IFS= read -rs -p "$name (not shown; Enter keeps the Vault copy): " v || true
      echo >&2
    fi
    v=${v#"${v%%[![:space:]]*}"} v=${v%"${v##*[![:space:]]}"} # a pasted value often carries spaces or a newline
    if [[ -z $v && -n $(vault_id "$name") ]]; then
      v=$(vault_get "$name") || die "cannot read the Vault copy $name"
    fi
    val[$name]=$v
  done
}
# vm_write <Vault name>...: their values in $val as "<namespace> <Secret> <type>
# <source> <key> <base64>" lines, for $write_script on arm-1.
vm_write() {
  local name
  for name in "$@"; do
    printf '%s %s %s %s %s %s\n' "${ns_of[$name]}" "${secret_of[$name]}" "${type_of[$name]}" "${source_of[$name]}" \
      "${key_of[$name]}" "$(printf '%s' "${val[$name]}" | base64 -w0)"
  done
  [[ " $* " != *" authentik-db-owner-password "* ]] ||
    printf 'authentik authentik-db-owner kubernetes.io/basic-auth once username %s\n' "$(printf authentik | base64 -w0)"
}
# On arm-1: the namespaces and their Secrets, from base64 values on stdin to kubectl
# as a manifest on stdin, never in an argument list, a file or the output. A "once"
# value must stay as it is in an existing Secret. A Secret of "once" values only is
# created if missing; any other is replaced (server-side apply: no last-applied
# annotation with the values).
# shellcheck disable=SC2016 # expanded by the remote shell
write_script='k="k3s kubectl"
declare -A type mode keys val once
order=() spaces=()
while read -r ns name t m key v; do
  [[ -n $v ]] || { echo "no value for $ns/$name/$key on stdin" >&2; exit 1; }
  [[ " ${spaces[*]} " == *" $ns "* ]] || spaces+=("$ns")
  [[ -v "type[$ns/$name]" ]] || { order+=("$ns/$name"); mode[$ns/$name]=once; }
  # A Secret is "once" while all its values are.
  [[ $m == once ]] || mode[$ns/$name]=state
  type[$ns/$name]=$t val[$ns/$name/$key]=$v
  [[ $m != once ]] || once[$ns/$name/$key]=1
  keys[$ns/$name]+=" $key"
done
((${#order[@]})) || { echo "no values on stdin" >&2; exit 1; }
for s in "${order[@]}"; do
  $k -n "${s%/*}" get secret "${s#*/}" >/dev/null 2>&1 || continue
  for key in ${keys[$s]}; do
    [[ -v "once[$s/$key]" ]] || continue
    [[ $($k -n "${s%/*}" get secret "${s#*/}" -o "jsonpath={.data.$key}") == "${val[$s/$key]}" ]] ||
      { echo "Secret $s: $key differs from the Vault copy; nothing written" >&2; exit 1; }
  done
done
# check-only: the comparison above, before anything is written to the Vault.
[[ $0 != check-only ]] || exit 0
for ns in "${spaces[@]}"; do
  $k get namespace "$ns" >/dev/null 2>&1 || $k create namespace "$ns" >/dev/null
  # Pod Security Admission: authentik enforces baseline (its database needs it) and only
  # warns and audits restricted; the other namespaces enforce restricted.
  level=restricted
  [[ $ns != authentik ]] || level=baseline
  $k label namespace "$ns" --overwrite pod-security.kubernetes.io/enforce=$level \
    pod-security.kubernetes.io/warn=restricted pod-security.kubernetes.io/audit=restricted >/dev/null
  echo "namespace $ns: present, Pod Security $level enforced"
done
for s in "${order[@]}"; do
  if [[ ${mode[$s]} == once ]] && $k -n "${s%/*}" get secret "${s#*/}" >/dev/null 2>&1; then
    echo "Secret $s: kept, same as the Vault copy"
    continue
  fi
  {
    printf "apiVersion: v1\nkind: Secret\nmetadata:\n  name: %s\n  namespace: %s\ntype: %s\ndata:\n" "${s#*/}" "${s%/*}" "${type[$s]}"
    for key in ${keys[$s]}; do printf "  %s: %s\n" "$key" "${val[$s/$key]}"; done
  } | if [[ ${mode[$s]} == once ]]; then
    $k create -f - >/dev/null
    echo "Secret $s: created"
  else
    $k apply --server-side --field-manager=vm-env -f - >/dev/null
    echo "Secret $s: applied"
  fi
done
# A new tunnel token takes effect after a restart; the step 6 Secrets need none.
if [[ -v "type[authentik/cloudflared-authentik]" ]] && $k -n authentik get deployment cloudflared >/dev/null 2>&1; then
  $k -n authentik rollout restart deployment cloudflared >/dev/null
  echo "deployment cloudflared: restarted"
fi'

case ${1:-} in
  cloudflared)
    # $0 version, $1 sha256, $2 restart job, tunnel token on stdin. The binary lives next to any other
    # cloudflared on the VM (/usr/local/bin/cloudflared stays untouched). The token is in
    # a root-only file of its own; systemd hands it to the service as a credential, so it
    # is neither on a command line nor in the process environment.
    # shellcheck disable=SC2016 # expanded by the remote shell
    script='version=$0 sha=$1 job=$2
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
# As a systemd job after 3 s, so that this SSH session, which can run through this tunnel,
# ends first. The job succeeds only if the service still runs after 12 s without a crash.
s=cloudflared-arm-1.service
systemd-run --quiet --no-block --unit="$job" --service-type=oneshot --property=RemainAfterExit=yes --property="ExecStartPre=/bin/sleep 3" \
  sh -c "systemctl restart $s && sleep 12 && systemctl is-active --quiet $s && systemctl show --property=NRestarts $s | grep -qx NRestarts=0"'
    job="arm1-cloudflared-restart-$(date +%s)"
    "$run" output -raw tunnel_token | remote "$script" "$cf_version" "$cf_sha256" "$job"
    echo "restarting cloudflared-arm-1.service as $job; SSH can be away for a moment"
    state=''
    for _ in {1..24}; do
      sleep 5
      state=$(ssh -n -o ControlPath=none -o ConnectTimeout=10 -o ServerAliveInterval=5 -o ServerAliveCountMax=3 \
        "$ARM1_SSH" systemctl show --property=ActiveState --value "$job") || state=unreachable
      [[ $state == activating || $state == unreachable ]] || break
    done
    [[ $state == active ]] ||
      die "$job on arm-1 is '$state', see: sudo journalctl -u cloudflared-arm-1 (no SSH: docs/ssh-access.md, break-glass)"
    echo "cloudflared $cf_version: cloudflared-arm-1.service active"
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
    # Every value of the authentik Secrets gets its Oracle Vault copy first, then goes to
    # arm-1. Values from OpenTofu state are read again on every run (a changed one becomes
    # a new Vault version); the secret key, the database password, the akadmin password
    # and its hash are made here the first time and read back from the Vault afterwards.
    # The password goes only to the Vault; arm-1 gets the hash.
    vault_open
    declare -A val
    for name in authentik-secret-key authentik-db-owner-password authentik-bootstrap-password-hash; do
      [[ -n $(vault_id "$name") ]] || continue
      val[$name]=$(vault_get "$name") || die "cannot read the Vault copy $name"
    done
    password='' new_password=''
    if [[ -n $(vault_id "$admin_pw") ]]; then
      password=$(vault_get "$admin_pw") || die "cannot read the Vault copy $admin_pw"
    else
      # First run, or a hash from before the password had a Vault copy: then type the
      # current akadmin password (authentik's, which may differ from the first one).
      IFS= read -rs -p "Password for akadmin (not shown): " password
      echo >&2
      IFS= read -rs -p "Again: " again
      echo >&2
      [[ -n $password ]] || die "empty password"
      [[ $password == "$again" ]] || die "the passwords differ"
      unset again
      new_password=$password
    fi
    if [[ -z ${val[authentik-bootstrap-password-hash]:-} ]]; then
      # Django 5.2 (authentik 2026.11) default: pbkdf2_sha256, 1000000 iterations, a salt
      # of 22 characters from [A-Za-z0-9]. The password reaches python3 on stdin.
      # shellcheck disable=SC2016 # Python source, nothing for the shell to expand
      val[authentik-bootstrap-password-hash]=$(printf '%s' "$password" | python3 -I -c 'import base64, hashlib, secrets, string, sys
pw = sys.stdin.buffer.read()
salt = "".join(secrets.choice(string.ascii_letters + string.digits) for _ in range(22))
digest = base64.b64encode(hashlib.pbkdf2_hmac("sha256", pw, salt.encode(), 1000000)).decode()
print("pbkdf2_sha256$1000000$" + salt + "$" + digest)')
    fi
    unset password
    [[ -n ${val[authentik-secret-key]:-} ]] || val[authentik-secret-key]=$(openssl rand 60 | base64 -w0)
    [[ -n ${val[authentik-db-owner-password]:-} ]] || val[authentik-db-owner-password]=$(openssl rand -base64 32)
    [[ ${TF_VAR_auth_hostname:-} =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] ||
      die "TF_VAR_auth_hostname in arm-1.vars is not a hostname"
    val[authentik-base-url]="https://$TF_VAR_auth_hostname"
    val[authentik-tunnel-token]=$("$run" output -raw authentik_tunnel_token) || die "no authentik_tunnel_token in bootstrap/arm-1"
    for o in access_key_id secret_access_key endpoint region; do
      val[authentik-backup-s3-${o//_/-}]=$("$state_run" output -raw "backup_s3_$o") || die "no backup_s3_$o in bootstrap/state"
    done
    for name in "${names[@]}"; do valid "$name" "${val[$name]:-}"; done
    # A kept Secret on arm-1 that differs from these values stops the run here, before
    # the Vault gets a value that arm-1 would then refuse.
    vm_write "${names[@]}" | remote "$write_script" check-only
    [[ -z $new_password ]] ||
      vault_put "$admin_pw" "$new_password" "akadmin password of authentik on arm-1; only in the Vault, bootstrap/arm-1/vm-env.sh"
    unset new_password
    for name in "${names[@]}"; do vault_put "$name" "${val[$name]}"; done
    vm_write "${names[@]}" | remote "$write_script"
    ;;
  identity-secrets)
    # Step 6: the Google OAuth client and the authentik API token of ci-identity, typed
    # at prompts that do not echo (Enter keeps the Vault copy, so a re-run can change one
    # value alone); the demo application's client secret, made here once; its root URL
    # from arm-1.vars. Vault copies first, then namespace oidc-demo and the Secrets
    # authentik/authentik-google, authentik/authentik-ci-token and oidc-demo/oidc-demo.
    vault_open
    declare -A val
    read_typed "${identity_names[@]}"
    name=authentik-oidc-demo-client-secret
    if [[ -n $(vault_id "$name") ]]; then
      val[$name]=$(vault_get "$name") || die "cannot read the Vault copy $name"
    else
      val[$name]=$(openssl rand -base64 32)
    fi
    [[ ${TF_VAR_oidc_demo_hostname:-} =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] ||
      die "TF_VAR_oidc_demo_hostname in arm-1.vars is not a hostname"
    val[authentik-oidc-demo-root-url]="https://$TF_VAR_oidc_demo_hostname"
    for name in "${identity_names[@]}"; do valid "$name" "${val[$name]:-}"; done
    vm_write "${identity_names[@]}" | remote "$write_script" check-only
    for name in "${identity_names[@]}"; do vault_put "$name" "${val[$name]}"; done
    vm_write "${identity_names[@]}" | remote "$write_script"
    ;;
  identity-sources-secrets)
    # The GitHub OAuth app and the Apple Services ID with its key, for the sources of
    # stacks/identity: typed at prompts (Enter keeps the Vault copy); the Apple private
    # key from the .p8 file whose path is typed. Vault copies first, then the Secrets
    # authentik/authentik-github and authentik/authentik-apple.
    vault_open
    declare -A val
    read_typed "${sources_names[@]}"
    for name in "${sources_names[@]}"; do valid "$name" "${val[$name]:-}"; done
    vm_write "${sources_names[@]}" | remote "$write_script" check-only
    for name in "${sources_names[@]}"; do vault_put "$name" "${val[$name]}"; done
    vm_write "${sources_names[@]}" | remote "$write_script"
    ;;
  turnstile-secrets)
    # The Turnstile widget's site key and secret, read from this stack's state on every
    # run (a new secret becomes a new Vault version). Vault copies first, then the Secret
    # authentik/authentik-turnstile. Nothing typed, nothing restarted.
    vault_open
    declare -A val
    for name in "${turnstile_names[@]}"; do
      val[$name]=$("$run" output -raw "${name//-/_}") || die "no ${name//-/_} in bootstrap/arm-1: apply it first"
      valid "$name" "${val[$name]}"
    done
    vm_write "${turnstile_names[@]}" | remote "$write_script" check-only
    for name in "${turnstile_names[@]}"; do vault_put "$name" "${val[$name]}"; done
    vm_write "${turnstile_names[@]}" | remote "$write_script"
    ;;
  pgadmin-secrets)
    # pgAdmin: its login email from arm-1.vars, its first-login password made here once,
    # its hostname from arm-1.vars and the authentik API token of ci-pgadmin typed at a
    # prompt (Enter keeps the Vault copy). Vault copies first, then namespace pgadmin and
    # the Secrets pgadmin-bootstrap, pgadmin-hostname and pgadmin-authentik-token.
    vault_open
    declare -A val
    read_typed "${pgadmin_names[@]}"
    name=authentik-pgadmin-default-password
    if [[ -n $(vault_id "$name") ]]; then
      val[$name]=$(vault_get "$name") || die "cannot read the Vault copy $name"
    else
      val[$name]=$(openssl rand -base64 32)
    fi
    val[authentik-pgadmin-default-email]=${TF_VAR_owner_email:-}
    val[authentik-pgadmin-hostname]=${TF_VAR_pgadmin_hostname:-}
    for name in "${pgadmin_names[@]}"; do valid "$name" "${val[$name]:-}"; done
    vm_write "${pgadmin_names[@]}" | remote "$write_script" check-only
    for name in "${pgadmin_names[@]}"; do vault_put "$name" "${val[$name]}"; done
    vm_write "${pgadmin_names[@]}" | remote "$write_script"
    ;;
  restore-secrets)
    # Rebuild: every value from its Vault copy, nothing from OpenTofu state, no password.
    vault_open
    declare -A val
    for name in "${names[@]}"; do
      [[ -n $(vault_id "$name") ]] || die "no Vault copy $name: run authentik-secrets instead"
      val[$name]=$(vault_get "$name") || die "cannot read the Vault copy $name"
      valid "$name" "${val[$name]}"
    done
    vm_write "${names[@]}" | remote "$write_script"
    ;;
  check)
    # Compares each working copy on arm-1 with its Vault copy by SHA-256 and prints only
    # match or mismatch per name. The hashes stay inside this script.
    vault_open
    # shellcheck disable=SC2016 # expanded by the remote shell
    script='while read -r ns name key; do
  v=$(k3s kubectl -n "$ns" get secret "$name" -o "jsonpath={.data.$key}" 2>/dev/null || true)
  if [[ -n $v ]]; then
    echo "$ns/$name $key $(printf "%s" "$v" | base64 -d | sha256sum | cut -d" " -f1)"
  else
    echo "$ns/$name $key missing"
  fi
done'
    hashes=$(for name in "${names[@]}" "${identity_names[@]}" "${sources_names[@]}" "${turnstile_names[@]}" "${pgadmin_names[@]}"; do
      echo "${ns_of[$name]} ${secret_of[$name]} ${key_of[$name]}"
    done | remote "$script")
    bad=0
    for name in "${names[@]}" "${identity_names[@]}" "${sources_names[@]}" "${turnstile_names[@]}" "${pgadmin_names[@]}"; do
      vm=$(awk -v s="${ns_of[$name]}/${secret_of[$name]}" -v k="${key_of[$name]}" '$1 == s && $2 == k { print $3 }' <<<"$hashes")
      if [[ -n ${made_by[$name]:-} && -z $(vault_id "$name") && $vm == missing ]]; then
        # Before the first run of the subcommand that makes it: not an error.
        echo "$name: not yet made (${made_by[$name]})"
        continue
      elif [[ -z $(vault_id "$name") ]]; then
        result="no Vault copy"
      elif [[ -z $vm || $vm == missing ]]; then
        result="no working copy"
      else
        vh=$(vault_get "$name" | sha256sum | cut -d' ' -f1) || die "cannot read the Vault copy $name"
        result=mismatch
        [[ $vh != "$vm" ]] || result=match
      fi
      [[ $result == match ]] || bad=1
      echo "$name: $result"
    done
    # The akadmin password has no working copy: compare it with the bootstrap hash in the
    # Vault (PBKDF2 on the laptop). A difference is normal after a change in authentik.
    if [[ -z $(vault_id "$admin_pw") ]]; then
      result="no Vault copy"
      bad=1
    elif [[ -z $(vault_id authentik-bootstrap-password-hash) ]]; then
      result="Vault only; no bootstrap hash to compare"
    else
      # shellcheck disable=SC2016 # Python source, nothing for the shell to expand
      result=$({
        vault_get authentik-bootstrap-password-hash
        echo
        vault_get "$admin_pw"
      } | python3 -I -c 'import base64, hashlib, hmac, sys
encoded, pw = sys.stdin.buffer.read().split(b"\n", 1)
algo, n, salt, digest = encoded.decode().split("$")
ok = algo == "pbkdf2_sha256" and hmac.compare_digest(
    base64.b64encode(hashlib.pbkdf2_hmac("sha256", pw, salt.encode(), int(n))).decode(), digest)
print("Vault only; matches the bootstrap hash" if ok else
      "Vault only; differs from the bootstrap hash (normal after a change in authentik)")') ||
        die "cannot compare $admin_pw with the bootstrap hash"
    fi
    echo "$admin_pw: $result"
    exit "$bad"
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
  *) die "usage: $0 cloudflared | ci-user | remove-ci-key | authentik-secrets | identity-secrets | identity-sources-secrets | turnstile-secrets | pgadmin-secrets | restore-secrets | check | status" ;;
esac
