#!/usr/bin/env bash
# Offline test for bootstrap/arm-1/vm-env.sh. ssh runs the remote script locally (joining
# its arguments into one shell command, as real ssh does) with ARM1_TEST_ROOT pointing at
# a fake root directory; sudo runs its arguments; the system tools the script calls on
# the VM (useradd, systemctl, curl, sshd, ...) are stubs that log their arguments.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
log="$tmp/log"
mkdir -p "$tmp/bin" "$tmp/conf" "$log"

pinned=$(sed -n 's/^cf_sha256=//p' "$here/vm-env.sh")
version=$(sed -n 's/^cf_version=//p' "$here/vm-env.sh")
token=fake-tunnel-token-0123456789

cat >"$tmp/bin/ssh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$LOG/ssh.args"
[[ $1 != -n ]] || shift
while [[ $1 == -o ]]; do shift 2; done
shift # host
ARM1_TEST_ROOT=$FAKE_ROOT exec bash -c "$*"
EOF
cat >"$tmp/bin/sudo" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$LOG/sudo.args"
[[ $1 == -n ]] || { echo "sudo without -n" >&2; exit 1; }
shift
exec "$@"
EOF
cat >"$tmp/run.sh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$LOG/run.args"
[[ "$*" == "output -raw tunnel_token" ]] && printf '%s' "$FAKE_TOKEN"
[[ "$*" == "output -raw authentik_tunnel_token" ]] && printf '%s' "$FAKE_AK_TOKEN"
[[ "$*" == "output -raw authentik_turnstile_site_key" ]] && printf '%s' "${FAKE_TS_SITE_KEY:-}"
[[ "$*" == "output -raw authentik_turnstile_secret_key" ]] && printf '%s' "${FAKE_TS_SECRET:-}"
exit 0
EOF
# bootstrap/state/run.sh: the backup bucket's S3 values and the vault.
cat >"$tmp/state-run.sh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$LOG/state-run.args"
case "$*" in
  "output -raw vault_id") printf '%s' fake-vault ;;
  "output -raw vault_key_id") printf '%s' fake-key ;;
  "output -raw vault_compartment_id") printf '%s' fake-compartment ;;
  "output -raw backup_s3_access_key_id") printf '%s' fake-access-key-id ;;
  "output -raw backup_s3_secret_access_key") printf '%s' "$FAKE_S3_SECRET" ;;
  "output -raw backup_s3_endpoint") printf '%s' https://ns.compat.objectstorage.region-1.example.org ;;
  "output -raw backup_s3_region") printf '%s' region-1 ;;
  *) exit 1 ;;
esac
EOF
# k3s kubectl against a directory: $FAKE_ROOT/k8s/ns/<namespace> holds each namespace's
# labels, $FAKE_ROOT/k8s/<namespace>/<kind>/<name> each object.
cat >"$tmp/bin/k3s" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$LOG/k3s.args"
[[ $1 == kubectl ]] || exit 1
shift
db=$FAKE_ROOT/k8s
ns=
[[ $1 == -n ]] && { ns=$2; shift 2; }
mkdir -p "$db/ns"
manifest() { sed -n "s/^  $2: //p" "$1" | head -n 1; }
# path <namespace> <name>: the Secret's file; an existing namespace is required.
path() { [[ -e $db/ns/$1 ]] || { echo "namespaces \"$1\" not found" >&2; exit 1; }; mkdir -p "$db/$1/secret"; echo "$db/$1/secret/$2"; }
case "$*" in
  "get namespace "*) [[ -e $db/ns/$3 ]] ;;
  "create namespace "*) [[ ! -e $db/ns/$3 ]] && : >"$db/ns/$3" ;;
  "label namespace "*" --overwrite "*) [[ -e $db/ns/$3 ]] && printf '%s\n' "${@:5}" >"$db/ns/$3" ;;
  "get secret "*" -o jsonpath={.data."*"}")
    [[ -e $db/$ns/secret/$3 ]] || exit 1
    key=${5#jsonpath=\{.data.}
    sed -n "s/^  ${key%\}}: //p" "$db/$ns/secret/$3" ;;
  "get secret "*) [[ -e $db/$ns/secret/$3 ]] ;;
  "get deployment cloudflared") [[ -e $db/$ns/deployment/cloudflared ]] ;;
  "rollout restart deployment cloudflared") echo "$ns" >>"$LOG/restarts" ;;
  "get secrets -o name") [[ -e $db/ns/$ns ]] && ls "$db/$ns/secret" | sed 's|^|secret/|' ;;
  "apply --server-side --field-manager=vm-env -f -")
    cat >"$db/in"
    f=$(path "$(manifest "$db/in" namespace)" "$(manifest "$db/in" name)")
    mv "$db/in" "$f" ;;
  "create -f -")
    cat >"$db/in"
    f=$(path "$(manifest "$db/in" namespace)" "$(manifest "$db/in" name)")
    [[ ! -e $f ]] || { echo "AlreadyExists" >&2; exit 1; }
    mv "$db/in" "$f" ;;
  *) echo "k3s stub: unexpected kubectl $*" >&2; exit 1 ;;
esac
EOF
# The owner's OCI CLI against a fake vault: $FAKE_VAULT/<name>/<version> holds the
# base64 content of each version, $FAKE_VAULT/<name>/description the description.
cat >"$tmp/bin/oci" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$LOG/oci.args"
[[ $OCI_CLI_PROFILE == DEFAULT && $OCI_CLI_AUTH == security_token ]] || { echo "oci stub: not the owner's session" >&2; exit 1; }
arg() { # arg <option> args...: the value after <option>
  local want=$1
  shift
  while (($#)); do [[ $1 == "$want" ]] && { printf '%s' "$2"; return; }; shift; done
  return 1
}
latest() { find "$FAKE_VAULT/$1" -name '[0-9]*' -printf '%f\n' | sort -n | tail -n 1; }
content() { # the JSON document on stdin, as the CLI reads it from --from-json file:///dev/stdin
  [[ $(arg --from-json "$@") == file:///dev/stdin ]] || { echo "oci stub: no --from-json file:///dev/stdin" >&2; exit 1; }
  sed -n 's/^{"secretContentContent": "\([A-Za-z0-9+\/=]*\)"}$/\1/p'
}
case "$1 $2 $3" in
  "session validate --local") [[ $FAKE_SESSION == valid ]] || { echo "Session has expired" >&2; exit 1; } ;;
  "vault secret list")
    [[ $(arg --compartment-id "$@") == fake-compartment && $(arg --vault-id "$@") == fake-vault ]] || exit 1
    out=
    for d in "$FAKE_VAULT"/*/; do
      [[ -d $d ]] || continue
      n=$(basename "$d")
      out+="${out:+, }[\"$n\", \"id-$n\"]"
    done
    [[ -z $out ]] || printf '[%s]\n' "$out"
    ;;
  "vault secret create-base64")
    [[ $(arg --compartment-id "$@") == fake-compartment && $(arg --vault-id "$@") == fake-vault &&
      $(arg --key-id "$@") == fake-key && -n $(arg --description "$@") ]] || { echo "oci stub: create without vault, key or description" >&2; exit 1; }
    n=$(arg --secret-name "$@")
    [[ ! -e $FAKE_VAULT/$n ]] || { echo "oci stub: $n exists" >&2; exit 1; }
    c=$(content "$@")
    [[ -n $c ]] || exit 1
    mkdir "$FAKE_VAULT/$n"
    printf '%s' "$c" >"$FAKE_VAULT/$n/1"
    arg --description "$@" >"$FAKE_VAULT/$n/description"
    ;;
  "vault secret update-base64")
    id=$(arg --secret-id "$@")
    n=${id#id-}
    [[ -d $FAKE_VAULT/$n ]] || exit 1
    c=$(content "$@")
    [[ -n $c ]] || exit 1
    printf '%s' "$c" >"$FAKE_VAULT/$n/$(($(latest "$n") + 1))"
    ;;
  "secrets secret-bundle get")
    id=$(arg --secret-id "$@")
    n=${id#id-}
    [[ -d $FAKE_VAULT/$n ]] || exit 1
    cat "$FAKE_VAULT/$n/$(latest "$n")"
    echo
    ;;
  *) echo "oci stub: unexpected oci $*" >&2; exit 1 ;;
esac
EOF
# The download and the checksum: only FAKE_BINARY with the pinned sum passes.
cat >"$tmp/bin/curl" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$LOG/curl.args"
while [[ $1 != -o ]]; do shift; done
printf '%s' "$FAKE_DOWNLOAD" >"$2"
EOF
# Only the checksum check (-c) is faked; hashing itself (vm-env.sh check) is real.
real_sha256sum=$(command -v sha256sum)
cat >"$tmp/bin/sha256sum" <<EOF
#!/usr/bin/env bash
[[ \${1:-} == -c ]] || exec "$real_sha256sum" "\$@"
read -r sum file
[[ \$sum == "\$PINNED" && -f \$file && \$(<"\$file") == fake-cloudflared-binary ]]
EOF
cat >"$tmp/bin/useradd" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$LOG/useradd.args"
user=${*: -1}
echo "$user:x:1001:1001::/home/$user:/bin/bash" >>"$FAKE_ROOT/passwd"
mkdir -p "$FAKE_ROOT/home/$user"
EOF
cat >"$tmp/bin/getent" <<'EOF'
#!/usr/bin/env bash
grep "^$2:" "$FAKE_ROOT/passwd"
EOF
cat >"$tmp/bin/id" <<'EOF'
#!/usr/bin/env bash
grep -q "^$1:" "$FAKE_ROOT/passwd"
EOF
cat >"$tmp/bin/visudo" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$LOG/visudo.args"
EOF
cat >"$tmp/bin/sshd" <<'EOF'
#!/usr/bin/env bash
printf '%s' "$FAKE_SSHD_T"
EOF
cat >"$tmp/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$LOG/systemctl.args"
# The laptop's polls of the restart job: one line of $FAKE_STATES per call, `drop` is an
# SSH connection that fails.
if [[ $* == "show --property=ActiveState"* ]]; then
  echo "$*" >>"$LOG/polls"
  state=$(sed -n "$(grep -c . "$LOG/polls")p" <<<"${FAKE_STATES:-active}")
  [[ $state != drop ]] || exit 255
  echo "${state:-activating}"
fi
exit 0
EOF
cat >"$tmp/bin/systemd-run" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$LOG/systemd-run.args"
EOF
printf '#!/usr/bin/env bash\n' >"$tmp/bin/sleep"
for t in usermod chown pgrep; do
  # shellcheck disable=SC2016 # expanded by the stub
  printf '#!/usr/bin/env bash\necho "$*" >>"$LOG/%s.args"\n' "$t" >"$tmp/bin/$t"
done
# grep on authorized_keys: FAKE_GREP=fail makes grep -v fail with a read error (exit 2),
# FAKE_GREP=drop makes it lose the first line; otherwise the real grep runs.
real_grep=$(command -v grep)
cat >"$tmp/bin/grep" <<EOF
#!/usr/bin/env bash
if [[ \${FAKE_GREP:-} && \$1 == -v && \${*: -1} == */authorized_keys ]]; then
  [[ \$FAKE_GREP == fail ]] && { echo "grep: read error" >&2; exit 2; }
  "$real_grep" "\$@" | tail -n +2
  exit 0
fi
exec "$real_grep" "\$@"
EOF
chmod +x "$tmp/bin/"* "$tmp/run.sh" "$tmp/state-run.sh"
vars='export ARM1_SSH=user@vm.example.org TF_VAR_auth_hostname=auth.example.org'
printf '%s\n' "$vars" >"$tmp/conf/arm-1.vars"
# The CI public key, as github-env.sh rotate-key leaves it in the config directory.
ssh-keygen -q -t ed25519 -N '' -C arm-1-ci -f "$tmp/key"
cp "$tmp/key.pub" "$tmp/conf/arm-1-ci-ed25519.pub"
pub=$(cut -d' ' -f1,2 "$tmp/key.pub")
ci_line="from=\"127.0.0.1,::1\",restrict $pub arm-1-ci-tunnel-key"
# The owner's keys on the existing user: they must survive add and remove, in order.
owner_keys=$'ssh-ed25519 AAAAowner1 owner@laptop\n# comment line\nsk-ssh-ed25519@openssh.com AAAAowner2 owner@card'


export PATH="$tmp/bin:$PATH" INFRA_CONFIG_DIR="$tmp/conf" LOG="$log" ARM1_RUN_SH="$tmp/run.sh"
export PINNED="$pinned" FAKE_TOKEN="$token" FAKE_DOWNLOAD=fake-cloudflared-binary FAKE_SSHD_T=''
export STATE_RUN_SH="$tmp/state-run.sh" FAKE_AK_TOKEN=fake-authentik-tunnel-token-0123456789
export FAKE_S3_SECRET=fake-s3-secret-0123456789 OCI_CLI="$tmp/bin/oci" FAKE_SESSION=valid
failures=0
fail() { echo "FAIL $*"; failures=$((failures + 1)); }
ok() { echo "ok   $*"; }
n=0
reset() { # fresh logs and a fresh fake root, as on a VM before the first run
  n=$((n + 1))
  mkdir "$tmp/old.$n" && mv "$log" "$tmp/old.$n/" && mkdir "$log"
  root="$tmp/root.$n"
  mkdir -p "$root/etc/systemd/system" "$root/etc/sudoers.d" "$root/opt"
  : >"$root/passwd"
  export FAKE_ROOT="$root"
}
check() { # expected-exit name args...
  local want=$1 name=$2 got=0
  shift 2
  "$here/vm-env.sh" "$@" >"$tmp/out" 2>&1 || got=$?
  if { [[ $want == 0 ]] && [[ $got == 0 ]]; } || { [[ $want != 0 ]] && [[ $got != 0 ]]; }; then
    ok "$name: $(tail -n 1 "$tmp/out")"
  else
    fail "$name (exit $got): $(tail -n 1 "$tmp/out")"
  fi
}
no_token() { # name
  grep -qF -- "$token" "$log"/*.args && fail "$1: the token appeared in an argument list"
  grep -qF -- "$token" "$tmp/out" && fail "$1: the token was printed"
  return 0
}

reset
check 0 "cloudflared" cloudflared
bin="$root/opt/cloudflared/$version/cloudflared"
[[ -x $bin && $(<"$bin") == fake-cloudflared-binary ]] || fail "binary not installed at /opt/cloudflared/$version"
[[ $(<"$root/etc/cloudflared-arm-1/token") == "$token" ]] || fail "token file does not hold the token"
[[ $(stat -c %a "$root/etc/cloudflared-arm-1/token") == 600 ]] || fail "token file is not mode 600"
[[ $(stat -c %a "$root/etc/cloudflared-arm-1") == 700 ]] || fail "/etc/cloudflared-arm-1 is not mode 700"
[[ ! -e $root/etc/cloudflared ]] || fail "/etc/cloudflared touched"
unit="$root/etc/systemd/system/cloudflared-arm-1.service"
grep -qx "ExecStart=/opt/cloudflared/$version/cloudflared tunnel --no-autoupdate run --post-quantum --token-file %d/token" "$unit" ||
  fail "unit does not start the pinned binary with --post-quantum and the token credential"
for l in 'LoadCredential=token:/etc/cloudflared-arm-1/token' DynamicUser=yes NoNewPrivileges=yes \
  CapabilityBoundingSet= ProtectKernelTunables=yes ProtectKernelModules=yes ProtectKernelLogs=yes \
  'RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK' SystemCallFilter=@system-service; do
  grep -qxF "$l" "$unit" || fail "unit lacks $l"
done
grep -q 'Environment' "$unit" && fail "unit passes something through the environment"
grep -qF "$token" "$unit" && fail "token in the unit file"
for c in daemon-reload 'enable cloudflared-arm-1.service'; do
  grep -qx "$c" "$log/systemctl.args" || fail "systemctl $c not run"
done
grep -q '^restart' "$log/systemctl.args" && fail "restarted inside the SSH session"
job=$(grep -oE 'arm1-cloudflared-restart-[0-9]+' "$log/polls" | sort -u)
grep -qxF -- "--quiet --no-block --unit=$job --service-type=oneshot --property=RemainAfterExit=yes --property=ExecStartPre=/bin/sleep 3 sh -c systemctl restart cloudflared-arm-1.service && sleep 12 && systemctl is-active --quiet cloudflared-arm-1.service && systemctl show --property=NRestarts cloudflared-arm-1.service | grep -qx NRestarts=0" "$log/systemd-run.args" ||
  fail "restart job: $(<"$log/systemd-run.args")"
no_token "cloudflared"

FAKE_STATES=$'active\nactive' check 0 "cloudflared again" cloudflared
[[ $(grep -c . "$log/curl.args") == 1 ]] || fail "binary downloaded again although present"

reset
FAKE_STATES=$'activating\ndrop\nactive' check 0 "cloudflared, SSH drops during the restart" cloudflared
[[ $(grep -c . "$log/polls") == 3 ]] || fail "did not poll until the job was done"

reset
FAKE_STATES=$'activating\ndrop\nfailed' check 1 "cloudflared, service does not come back" cloudflared

reset
FAKE_DOWNLOAD=tampered check 1 "cloudflared, checksum mismatch" cloudflared
[[ ! -e "$root/opt/cloudflared/$version/cloudflared" ]] || fail "tampered binary installed"
[[ ! -e "$root/etc/systemd/system/cloudflared-arm-1.service" ]] || fail "unit written after a mismatch"

reset
FAKE_TOKEN='' check 1 "cloudflared, no token" cloudflared
[[ ! -e "$root/etc/cloudflared-arm-1/token" ]] || fail "token file written without a token"

# Default CI user ubuntu: an existing user with the owner's keys; nothing is created.
reset
echo "ubuntu:x:1000:1000::/home/ubuntu:/bin/bash" >"$root/passwd"
mkdir -p "$root/home/ubuntu/.ssh"
printf '%s\n' "$owner_keys" >"$root/home/ubuntu/.ssh/authorized_keys"
chmod 600 "$root/home/ubuntu/.ssh/authorized_keys"
ak="$root/home/ubuntu/.ssh/authorized_keys"
FAKE_SSHD_T=$'allowusers ubuntu\n' check 0 "ci-user, ubuntu" ci-user
[[ $(<"$ak") == "$owner_keys"$'\n'"$ci_line" ]] || fail "ubuntu authorized_keys: $(cat "$ak")"
[[ $(stat -c %a "$ak") == 600 ]] || fail "authorized_keys mode changed"
[[ ! -e $log/useradd.args && ! -e $log/usermod.args && ! -e $log/visudo.args ]] || fail "ubuntu path changed the user"
[[ -z $(ls "$root/etc/sudoers.d") ]] || fail "ubuntu path wrote a sudoers file"
grep -q WARNING "$tmp/out" && fail "warning although AllowUsers names ubuntu"
backups=("$ak".bak-*)
if [[ ${#backups[@]} != 1 || $(<"${backups[0]}") != "$owner_keys" ]]; then fail "no backup with the owner's keys"; fi
check 0 "ci-user, ubuntu, again" ci-user
[[ $(grep -c 'arm-1-ci-tunnel-key$' "$ak") == 1 ]] || fail "CI key line added twice"
[[ $(<"$ak") == "$owner_keys"$'\n'"$ci_line" ]] || fail "second run changed the owner's keys"
check 0 "status, ubuntu" status
grep -q "^ubuntu: CI key SHA256:" "$tmp/out" || fail "status: CI key fingerprint missing"
check 0 "remove-ci-key, ubuntu" remove-ci-key
[[ $(<"$ak") == "$owner_keys" ]] || fail "remove-ci-key did not leave exactly the owner's keys: $(cat "$ak")"
check 0 "remove-ci-key, ubuntu, again" remove-ci-key
grep -q 'no CI key installed' "$tmp/out" || fail "second remove-ci-key did not say so"
[[ $(<"$ak") == "$owner_keys" ]] || fail "second remove-ci-key changed the file"

# A failing or short grep -v must leave the owner's authorized_keys as it is.
cp "$ak" "$tmp/ak.before"
FAKE_GREP=fail check 1 "ci-user, grep read error" ci-user
cmp -s "$ak" "$tmp/ak.before" || fail "authorized_keys changed after a grep read error"
FAKE_GREP=drop check 1 "ci-user, a line lost" ci-user
cmp -s "$ak" "$tmp/ak.before" || fail "authorized_keys changed although a line was lost"
check 0 "ci-user, ubuntu, before remove failures" ci-user
cp "$ak" "$tmp/ak.before"
FAKE_GREP=fail check 1 "remove-ci-key, grep read error" remove-ci-key
cmp -s "$ak" "$tmp/ak.before" || fail "authorized_keys changed after a grep read error on remove"
FAKE_GREP=drop check 1 "remove-ci-key, a line lost" remove-ci-key
cmp -s "$ak" "$tmp/ak.before" || fail "authorized_keys changed although a line was lost on remove"

reset
check 1 "ci-user, ubuntu missing" ci-user
[[ ! -e $log/useradd.args ]] || fail "ubuntu created"

# A separate CI user: created, with sudo without a password.
reset
printf '%s ARM1_CI_USER=ci-deploy\n' "$vars" >"$tmp/conf/arm-1.vars"
check 0 "ci-user, ci-deploy" ci-user
ak="$root/home/ci-deploy/.ssh/authorized_keys"
[[ $(<"$ak") == "$ci_line" ]] || fail "ci-deploy authorized_keys: $(cat "$ak")"
[[ $(stat -c %a "$ak") == 600 && $(stat -c %a "$root/home/ci-deploy/.ssh") == 700 ]] || fail "wrong modes on .ssh"
[[ $(<"$root/etc/sudoers.d/ci-deploy") == 'ci-deploy ALL=(ALL) NOPASSWD:ALL' ]] || fail "sudoers line wrong"
[[ $(stat -c %a "$root/etc/sudoers.d/ci-deploy") == 440 ]] || fail "sudoers file is not mode 440"
grep -q '^-cqf ' "$log/visudo.args" || fail "sudoers not checked with visudo"
grep -qx '\-p \* ci-deploy' "$log/usermod.args" || fail "password not set to *"
check 0 "ci-user, ci-deploy, again" ci-user
[[ $(grep -c . "$log/useradd.args") == 1 ]] || fail "user created twice"
FAKE_SSHD_T=$'allowusers ubuntu\n' check 0 "ci-user, ci-deploy, AllowUsers ubuntu" ci-user
grep -q 'WARNING: sshd limits logins' "$tmp/out" || fail "no warning about AllowUsers"
FAKE_SSHD_T=$'allowusers ubuntu ci-deploy@127.0.0.1 ci-deploy@::1\n' check 0 "ci-user, ci-deploy, drop-in added" ci-user
grep -q WARNING "$tmp/out" && fail "warning although AllowUsers names ci-deploy"
check 0 "remove-ci-key, ci-deploy" remove-ci-key
[[ ! -s $ak ]] || fail "CI key still installed"
printf '%s\n' "$vars" >"$tmp/conf/arm-1.vars"

reset
mv "$tmp/conf/arm-1-ci-ed25519.pub" "$tmp/pub.moved"
check 1 "ci-user without a public key" ci-user
mv "$tmp/pub.moved" "$tmp/conf/arm-1-ci-ed25519.pub"
grep -q 'PRIVATE KEY' "$log"/*.args "$tmp/out" 2>/dev/null && fail "a private key appeared"

# authentik-secrets, restore-secrets, check: Vault copies first, then the Secrets of
# namespace authentik, from stdin values only.
password='correct horse battery staple'
printf '%s\n%s\n' "$password" "$password" >"$tmp/pw"
# value <secret> <key>: the decoded value in the fake cluster.
value() { sed -n "s/^  $2: //p" "$root/k8s/${3:-authentik}/secret/$1" | base64 -d; }
# vault <name>: the decoded current version in the fake vault.
vault() { local d=$FAKE_VAULT/$1; base64 -d <"$d/$(find "$d" -name '[0-9]*' -printf '%f\n' | sort -n | tail -n 1)"; }
versions() { find "$FAKE_VAULT/$1" -name '[0-9]*' | wc -l; }
# Every Vault name with its Secret and key, as vm-env.sh lists them.
items=$(sed -n "/^vault_items='/,/'\$/p" "$here/vm-env.sh" | sed "s/^vault_items='//; s/'\$//")
[[ $(grep -c . <<<"$items") == 9 ]] || fail "expected 9 Vault items, got: $items"
no_secret_value() { # name: no secret value, plain or base64, in an argument list or the output
  local v
  for v in "$FAKE_AK_TOKEN" "$FAKE_S3_SECRET" "$password" "$(vault authentik-secret-key 2>/dev/null)" \
    "$(vault authentik-db-owner-password 2>/dev/null)" "$(vault authentik-bootstrap-password-hash 2>/dev/null)"; do
    [[ -n $v ]] || continue
    for w in "$v" "$(printf '%s' "$v" | base64 -w0)"; do
      grep -qF -- "$w" "$log"/*.args && fail "$1: a secret value appeared in an argument list"
      grep -qF -- "$w" "$tmp/out" && fail "$1: a secret value was printed"
    done
  done
  return 0
}
same_as_vault() { # name: every Secret value equals its Vault copy
  local name secret key
  while read -r name _ secret _ key _; do
    [[ $(value "$secret" "$key") == "$(vault "$name")" ]] || fail "$1: $secret/$key differs from Vault $name"
  done <<<"$items"
}
new_vault() { vn=$((${vn:-0} + 1)); export FAKE_VAULT="$tmp/vault.$vn"; mkdir "$FAKE_VAULT"; }

reset
new_vault
check 0 "authentik-secrets" authentik-secrets <"$tmp/pw"
[[ -e $root/k8s/ns/authentik ]] || fail "namespace authentik not created"
grep -qx 'pod-security.kubernetes.io/enforce=baseline' "$root/k8s/ns/authentik" || fail "namespace authentik: baseline not enforced"
grep -qx 'pod-security.kubernetes.io/warn=restricted' "$root/k8s/ns/authentik" || fail "namespace authentik: no restricted warning"
while read -r name _; do
  [[ $(versions "$name") == 1 ]] || fail "Vault $name: not exactly one version"
  [[ $(<"$FAKE_VAULT/$name/description") == *"in namespace authentik on arm-1"* ]] || fail "Vault $name: no description"
done <<<"$items"
same_as_vault "authentik-secrets"
[[ $(value cloudflared-authentik token) == "$FAKE_AK_TOKEN" ]] || fail "tunnel token Secret wrong"
[[ $(value backup-s3 ACCESS_KEY_ID) == fake-access-key-id && $(value backup-s3 ACCESS_SECRET_KEY) == "$FAKE_S3_SECRET" ]] ||
  fail "backup-s3 keys wrong"
[[ $(value backup-s3 ENDPOINT_URL) == https://ns.compat.objectstorage.region-1.example.org && $(value backup-s3 REGION) == region-1 ]] ||
  fail "backup-s3 endpoint or region wrong"
[[ $(value authentik-env AUTHENTIK_WEB__BASE_URL) == https://auth.example.org ]] || fail "base URL wrong"
[[ $(value authentik-secret-key AUTHENTIK_SECRET_KEY | base64 -d | wc -c) == 60 ]] || fail "secret key is not 60 random bytes"
[[ $(value authentik-db-owner password | base64 -d | wc -c) == 32 ]] || fail "database password is not 32 random bytes"
[[ $(value authentik-db-owner username) == authentik ]] || fail "database user name is not authentik"
grep -qx 'type: kubernetes.io/basic-auth' "$root/k8s/authentik/secret/authentik-db-owner" || fail "authentik-db-owner is not basic-auth"
hash=$(value authentik-bootstrap AUTHENTIK_BOOTSTRAP_PASSWORD_HASH)
# The hash Django's PBKDF2PasswordHasher would accept for this password.
printf '%s' "$password" | python3 -c 'import base64, hashlib, re, sys
algo, it, salt, digest = sys.argv[1].split("$")
assert algo == "pbkdf2_sha256" and it == "1000000" and re.fullmatch("[A-Za-z0-9]{22}", salt), sys.argv[1][:30]
pw = sys.stdin.buffer.read()
assert base64.b64decode(digest) == hashlib.pbkdf2_hmac("sha256", pw, salt.encode(), 1000000)' "$hash" ||
  fail "password hash is not pbkdf2_sha256 with 1000000 iterations of this password"
grep -q 'apply --server-side' "$log/k3s.args" || fail "kubectl apply is not server-side (it would copy values into an annotation)"
grep -q -- '--from-literal' "$log/k3s.args" && fail "kubectl got a value on its command line"
[[ $(grep -c -- '--from-json file:///dev/stdin' "$log/oci.args") == 10 ]] || fail "not every Vault write read its value from stdin"
# The akadmin password: in the Vault only, never on arm-1.
[[ $(versions authentik-admin-password) == 1 && $(vault authentik-admin-password) == "$password" ]] ||
  fail "akadmin password not in the Vault"
[[ $(<"$FAKE_VAULT/authentik-admin-password/description") == *"only in the Vault"* ]] || fail "akadmin password: no description"
grep -rqF -- "$password" "$root" && fail "akadmin password reached arm-1"
grep -rqF -- "$(printf '%s' "$password" | base64 -w0)" "$root" && fail "akadmin password reached arm-1 (base64)"
no_secret_value "authentik-secrets"

secret_key=$(value authentik-secret-key AUTHENTIK_SECRET_KEY)
FAKE_AK_TOKEN=fake-authentik-tunnel-token-rotated check 0 "authentik-secrets again, no password asked" authentik-secrets </dev/null
[[ $(value cloudflared-authentik token) == fake-authentik-tunnel-token-rotated ]] || fail "tunnel token not replaced"
[[ $(versions authentik-tunnel-token) == 2 && $(vault authentik-tunnel-token) == fake-authentik-tunnel-token-rotated ]] ||
  fail "rotated tunnel token is not a second Vault version"
for name in authentik-secret-key authentik-db-owner-password authentik-bootstrap-password-hash authentik-admin-password authentik-backup-s3-secret-access-key; do
  [[ $(versions "$name") == 1 ]] || fail "Vault $name: a new version without a change"
done
[[ $(value authentik-secret-key AUTHENTIK_SECRET_KEY) == "$secret_key" ]] || fail "secret key replaced on a second run"
[[ $(value authentik-bootstrap AUTHENTIK_BOOTSTRAP_PASSWORD_HASH) == "$hash" ]] || fail "password hash replaced"
grep -q 'rollout restart' "$log/k3s.args" && fail "restarted a cloudflared deployment that does not exist"
mkdir -p "$root/k8s/authentik/deployment" && : >"$root/k8s/authentik/deployment/cloudflared"
FAKE_AK_TOKEN=fake-authentik-tunnel-token-rotated check 0 "authentik-secrets with cloudflared deployed" authentik-secrets </dev/null
grep -qx 'kubectl -n authentik rollout restart deployment cloudflared' "$log/k3s.args" || fail "cloudflared not restarted"
check 0 "status, authentik Secrets" status
grep -qx 'secret/authentik-env' "$tmp/out" || fail "status: Secret names missing"
no_secret_value "status"

export FAKE_AK_TOKEN=fake-authentik-tunnel-token-rotated
check 0 "check, all match" check
[[ $(grep -c ': match$' "$tmp/out") == 9 ]] || fail "check: not 9 matches: $(cat "$tmp/out")"
grep -qx 'authentik-admin-password: Vault only; matches the bootstrap hash' "$tmp/out" ||
  fail "check: akadmin password not compared with the hash"
[[ $(grep -c ': not yet made (identity-secrets)$' "$tmp/out") == 5 ]] || fail "check: step 6 values not reported as not yet made"
[[ $(grep -c ': not yet made (identity-sources-secrets)$' "$tmp/out") == 6 ]] ||
  fail "check: GitHub and Apple values not reported as not yet made"
[[ $(grep -c ': not yet made (turnstile-secrets)$' "$tmp/out") == 2 ]] ||
  fail "check: Turnstile values not reported as not yet made"
[[ $(grep -c ': not yet made (pgadmin-secrets)$' "$tmp/out") == 4 ]] ||
  fail "check: pgadmin values not reported as not yet made"
grep -qE '[0-9a-f]{64}' "$tmp/out" && fail "check printed a hash"
no_secret_value "check"
# The owner changed the akadmin password in authentik and wrote a new Vault version.
printf '%s' "$(printf 'changed in authentik' | base64 -w0)" >"$FAKE_VAULT/authentik-admin-password/2"
check 0 "check, akadmin password changed" check
grep -qx 'authentik-admin-password: Vault only; differs from the bootstrap hash (normal after a change in authentik)' "$tmp/out" ||
  fail "check: changed akadmin password not reported"
mv "$FAKE_VAULT/authentik-admin-password/2" "$tmp/admin-pw-2.moved"

# A working copy changed behind the script's back: check reports it, a run refuses it.
sed -i "s/^  AUTHENTIK_SECRET_KEY: .*/  AUTHENTIK_SECRET_KEY: $(printf other | base64 -w0)/" "$root/k8s/authentik/secret/authentik-secret-key"
check 1 "check, secret key changed on arm-1" check
grep -qx 'authentik-secret-key: mismatch' "$tmp/out" || fail "check: mismatch not reported"
[[ $(grep -c ': match$' "$tmp/out") == 8 ]] || fail "check: the other 8 do not match"
cp "$root/k8s/authentik/secret/cloudflared-authentik" "$tmp/token.before"
check 1 "authentik-secrets, working copy differs from Vault" authentik-secrets </dev/null
grep -q 'differs from the Vault copy; nothing written' "$tmp/out" || fail "no reason given for the refusal"
cmp -s "$root/k8s/authentik/secret/cloudflared-authentik" "$tmp/token.before" || fail "a Secret written although a once value differs"
# A refused run writes nothing to the Vault either: not a changed state value, and not
# a new once value made because its Vault copy is gone while the Secret still exists.
tokens=$(versions authentik-tunnel-token)
FAKE_AK_TOKEN=fake-authentik-tunnel-token-refused check 1 "authentik-secrets, refused, changed token" authentik-secrets </dev/null
[[ $(versions authentik-tunnel-token) == "$tokens" ]] || fail "a refused run added a Vault version"
mv "$FAKE_VAULT/authentik-secret-key" "$tmp/secret-key.moved"
check 1 "authentik-secrets, refused, Vault copy gone" authentik-secrets </dev/null
[[ ! -e $FAKE_VAULT/authentik-secret-key ]] || fail "a refused run created a Vault copy"
mv "$tmp/secret-key.moved" "$FAKE_VAULT/authentik-secret-key"
mv "$root/k8s/authentik/secret/authentik-bootstrap" "$tmp/bootstrap.moved"
check 1 "check, a Secret missing on arm-1" check
grep -qx 'authentik-bootstrap-password-hash: no working copy' "$tmp/out" || fail "check: missing working copy not reported"

# Rebuild: a fresh arm-1, everything from the Vault, nothing from state, no password.
reset
FAKE_AK_TOKEN='' FAKE_S3_SECRET='' check 0 "restore-secrets" restore-secrets </dev/null
same_as_vault "restore-secrets"
[[ $(value authentik-secret-key AUTHENTIK_SECRET_KEY) == "$secret_key" ]] || fail "restore: not the original secret key"
grep -q 'backup_s3\|tunnel_token' "$log"/run.args "$log"/state-run.args 2>/dev/null && fail "restore read values from OpenTofu state"
no_secret_value "restore-secrets"
check 0 "check after restore" check
[[ $(grep -c ': match$' "$tmp/out") == 9 ]] || fail "check after restore: not 9 matches"

# A Vault from before the password had a copy: the owner types it once, the hash stays.
mv "$FAKE_VAULT/authentik-admin-password" "$tmp/admin-pw.moved"
check 1 "check, no Vault copy of the akadmin password" check
grep -qx 'authentik-admin-password: no Vault copy' "$tmp/out" || fail "check: missing akadmin password not reported"
check 0 "authentik-secrets, akadmin password added to the Vault" authentik-secrets <"$tmp/pw"
[[ $(vault authentik-admin-password) == "$password" && $(versions authentik-bootstrap-password-hash) == 1 ]] ||
  fail "akadmin password not stored, or the hash changed"
no_secret_value "authentik-secrets, akadmin password added"

# The OCI session has expired: nothing is written anywhere.
reset
new_vault
FAKE_SESSION=expired check 1 "authentik-secrets, session expired" authentik-secrets <"$tmp/pw"
grep -q 'oci session authenticate\|session authenticate' "$tmp/out" || fail "no hint to run oci session authenticate"
[[ -z $(ls "$FAKE_VAULT") && ! -e $root/k8s/ns/authentik ]] || fail "something written without a session"
FAKE_SESSION=expired check 1 "check, session expired" check
check 1 "restore-secrets, empty vault" restore-secrets </dev/null
grep -q 'no Vault copy' "$tmp/out" || fail "restore-secrets: missing Vault copy not named"
[[ ! -e $root/k8s/ns/authentik ]] || fail "restore-secrets wrote to arm-1 from an empty vault"

printf 'one\ntwo\n' >"$tmp/pw-differ"
check 1 "authentik-secrets, passwords differ" authentik-secrets <"$tmp/pw-differ"
check 1 "authentik-secrets, empty password" authentik-secrets </dev/null
FAKE_AK_TOKEN='' check 1 "authentik-secrets, no tunnel token" authentik-secrets <"$tmp/pw"
FAKE_S3_SECRET='' check 1 "authentik-secrets, no S3 secret" authentik-secrets <"$tmp/pw"
[[ -z $(ls "$FAKE_VAULT") ]] || fail "a failed run wrote to the Vault"
printf 'export ARM1_SSH=user@vm.example.org TF_VAR_auth_hostname=-bad\n' >"$tmp/conf/arm-1.vars"
check 1 "authentik-secrets, bad hostname" authentik-secrets <"$tmp/pw"
printf '%s\n' "$vars" >"$tmp/conf/arm-1.vars"
[[ -z $(ls "$FAKE_VAULT") ]] || fail "a Vault secret written by a failed run"
[[ ! -e $root/k8s/ns/authentik && -z $(ls "$root/k8s/authentik/secret" 2>/dev/null) ]] || fail "arm-1 written by a failed run"

# identity-secrets: three typed values, the demo client secret made once, the demo root
# URL from arm-1.vars; Vault copies first, then namespace oidc-demo and three Secrets.
id_vars="$vars TF_VAR_oidc_demo_hostname=oidc-demo.example.org"
gid=fake-google-client-id.apps.googleusercontent.com gsecret=fake-google-client-secret-0123456789
api_token=fake-authentik-api-token-0123456789
printf '%s\n%s\n%s\n' "$gid" "$gsecret" "$api_token" >"$tmp/identity-in"
identity_items=$(sed -n "/^identity_items='/,/'\$/p" "$here/vm-env.sh" | sed "s/^identity_items='//; s/'\$//")
[[ $(grep -c . <<<"$identity_items") == 5 ]] || fail "expected 5 identity items, got: $identity_items"
no_identity_value() { # name [value]: no typed or generated value, plain or base64, in an argument list or the output
  local v w
  for v in "$gsecret" "$api_token" "$(vault authentik-oidc-demo-client-secret 2>/dev/null)" "${2:-}"; do
    [[ -n $v ]] || continue
    for w in "$v" "$(printf '%s' "$v" | base64 -w0)"; do
      grep -qF -- "$w" "$log"/*.args && fail "$1: a step 6 value appeared in an argument list"
      grep -qF -- "$w" "$tmp/out" && fail "$1: a step 6 value was printed"
    done
  done
  return 0
}
identity_same_as_vault() { # name
  local name ns secret key
  while read -r name ns secret _ key _; do
    [[ $(value "$secret" "$key" "$ns") == "$(vault "$name")" ]] || fail "$1: $ns/$secret/$key differs from Vault $name"
  done <<<"$identity_items"
}

reset
new_vault
check 1 "identity-secrets, no demo hostname" identity-secrets <"$tmp/identity-in"
[[ -z $(ls "$FAKE_VAULT") && ! -e $root/k8s/ns/oidc-demo ]] || fail "identity-secrets wrote without a demo hostname"
printf '%s\n' "$id_vars" >"$tmp/conf/arm-1.vars"
check 1 "identity-secrets, nothing typed, empty vault" identity-secrets </dev/null
grep -q 'no value for authentik-google-client-id' "$tmp/out" || fail "identity-secrets: missing value not named"
[[ -z $(ls "$FAKE_VAULT") && ! -e $root/k8s/ns/oidc-demo ]] || fail "identity-secrets wrote without values"

check 0 "identity-secrets" identity-secrets <"$tmp/identity-in"
grep -qx 'pod-security.kubernetes.io/enforce=restricted' "$root/k8s/ns/oidc-demo" || fail "namespace oidc-demo: restricted not enforced"
[[ $(value authentik-google client_id) == "$gid" && $(value authentik-google client_secret) == "$gsecret" ]] ||
  fail "authentik-google Secret wrong"
[[ $(value authentik-ci-token token) == "$api_token" ]] || fail "authentik-ci-token Secret wrong"
[[ $(value oidc-demo OIDC_ROOT_URL oidc-demo) == https://oidc-demo.example.org ]] || fail "demo root URL wrong"
[[ $(value oidc-demo OIDC_CLIENT_SECRET oidc-demo | base64 -d | wc -c) == 32 ]] || fail "demo client secret is not 32 random bytes"
identity_same_as_vault "identity-secrets"
while read -r name ns secret _ key _; do
  [[ $(versions "$name") == 1 ]] || fail "Vault $name: not exactly one version"
  [[ $(<"$FAKE_VAULT/$name/description") == "$secret/$key in namespace $ns on arm-1, bootstrap/arm-1/vm-env.sh" ]] ||
    fail "Vault $name: description wrong"
done <<<"$identity_items"
[[ ! -e $log/restarts ]] || fail "identity-secrets restarted cloudflared"
[[ $(ls "$root/k8s/authentik/secret") == $'authentik-ci-token\nauthentik-google' ]] ||
  fail "identity-secrets wrote other Secrets in namespace authentik"
no_identity_value "identity-secrets"

demo_secret=$(value oidc-demo OIDC_CLIENT_SECRET oidc-demo)
check 0 "identity-secrets again, Enter keeps every value" identity-secrets </dev/null
identity_same_as_vault "identity-secrets again"
while read -r name _; do
  [[ $(versions "$name") == 1 ]] || fail "Vault $name: a new version without a change"
done <<<"$identity_items"
[[ $(value oidc-demo OIDC_CLIENT_SECRET oidc-demo) == "$demo_secret" ]] || fail "demo client secret replaced on a second run"
no_identity_value "identity-secrets again"

printf '\n\n%s\n' "$api_token-rotated" >"$tmp/identity-token"
check 0 "identity-secrets, new API token only" identity-secrets <"$tmp/identity-token"
[[ $(versions authentik-ci-api-token) == 2 && $(value authentik-ci-token token) == "$api_token-rotated" ]] ||
  fail "new API token is not a second Vault version and the Secret"
[[ $(versions authentik-google-client-id) == 1 && $(versions authentik-google-client-secret) == 1 ]] ||
  fail "Google values changed although only Enter was typed"
no_identity_value "identity-secrets, new token" "$api_token-rotated"

# This vault holds no authentik-secrets values, so check exits 1 for those lines.
check 1 "check, step 6 values match" check
grep -qx 'authentik-ci-api-token: match' "$tmp/out" || fail "check: API token not compared"
[[ $(grep -c ': match$' "$tmp/out") == 5 ]] || fail "check: not 5 step 6 matches: $(cat "$tmp/out")"

sed -i "s/^  OIDC_CLIENT_SECRET: .*/  OIDC_CLIENT_SECRET: $(printf other | base64 -w0)/" "$root/k8s/oidc-demo/secret/oidc-demo"
check 1 "check, demo client secret changed on arm-1" check
grep -qx 'authentik-oidc-demo-client-secret: mismatch' "$tmp/out" || fail "check: demo secret mismatch not reported"
tokens=$(versions authentik-ci-api-token)
printf '\n\nyet-another-token\n' >"$tmp/identity-token2"
check 1 "identity-secrets, demo secret differs on arm-1" identity-secrets <"$tmp/identity-token2"
grep -q 'differs from the Vault copy; nothing written' "$tmp/out" || fail "identity-secrets: no reason given for the refusal"
[[ $(versions authentik-ci-api-token) == "$tokens" ]] || fail "a refused identity-secrets run added a Vault version"
printf '%s\n' "$vars" >"$tmp/conf/arm-1.vars"

# Typed values are trimmed; a client id of the wrong form is refused with nothing written.
printf '%s\n' "$id_vars" >"$tmp/conf/arm-1.vars"
reset
new_vault
printf '  %s \t\n\t%s  \n %s\t\n' "$gid" "$gsecret" "$api_token" >"$tmp/identity-padded"
check 0 "identity-secrets, padded values" identity-secrets <"$tmp/identity-padded"
[[ $(vault authentik-google-client-id) == "$gid" && $(vault authentik-google-client-secret) == "$gsecret" &&
  $(vault authentik-ci-api-token) == "$api_token" ]] || fail "padded values not stored trimmed in the Vault"
identity_same_as_vault "identity-secrets, padded values"
reset
new_vault
printf '%s\n%s\n%s\n' bad-client-id.example.org "$gsecret" "$api_token" >"$tmp/identity-bad"
check 1 "identity-secrets, bad Google client id" identity-secrets <"$tmp/identity-bad"
grep -q 'authentik-google-client-id does not end in .apps.googleusercontent.com' "$tmp/out" || fail "bad client id: no reason given"
no_identity_value "identity-secrets, bad client id" bad-client-id.example.org
[[ -z $(ls "$FAKE_VAULT") && ! -e $root/k8s/ns/oidc-demo ]] || fail "a bad client id left something written"

# Vault copies present, arm-1 Secrets gone (a rebuilt VM): Enter three times rebuilds them.
new_vault
check 0 "identity-secrets, first run for the rebuild" identity-secrets <"$tmp/identity-in"
reset
check 0 "identity-secrets, Enter x3 on a rebuilt arm-1" identity-secrets </dev/null
identity_same_as_vault "identity-secrets, rebuilt arm-1"
grep -qx 'pod-security.kubernetes.io/enforce=restricted' "$root/k8s/ns/oidc-demo" || fail "rebuild: namespace oidc-demo not restricted"
[[ $(versions authentik-ci-api-token) == 1 && $(versions authentik-oidc-demo-client-secret) == 1 ]] || fail "rebuild: a new Vault version"
no_identity_value "identity-secrets, rebuilt arm-1"

# authentik-secrets after identity-secrets on the same cluster: both sets stay intact.
reset
new_vault
check 0 "identity-secrets, before authentik-secrets" identity-secrets <"$tmp/identity-in"
check 0 "authentik-secrets after identity-secrets" authentik-secrets <"$tmp/pw"
same_as_vault "authentik-secrets after identity-secrets"
identity_same_as_vault "authentik-secrets after identity-secrets"
export FAKE_AK_TOKEN
check 0 "check, both sets match" check
[[ $(grep -c ': match$' "$tmp/out") == 14 ]] || fail "check: not 14 matches: $(cat "$tmp/out")"
printf '%s\n' "$vars" >"$tmp/conf/arm-1.vars"

# identity-sources-secrets: five typed values and the path of the .p8 file; Vault copies
# first, then the Secrets authentik-github and authentik-apple.
ghid=Ov23lifakeclientid0001 ghsecret=fake-github-client-secret-0123456789
apple_id=org.example.auth team_id=ABCDE12345 key_id=FGHIJ67890
p8_body=MIGTAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBHkwdwIBAQQgfakefakefakefake
# Separate lines, so the secret scan sees no key block in this file.
pem_begin='-----BEGIN PRIVATE KEY-----'
pem_end='-----END PRIVATE KEY-----'
printf -- '%s\n%s\n%s\n' "$pem_begin" "$p8_body" "$pem_end" >"$tmp/AuthKey.p8"
p8=$(<"$tmp/AuthKey.p8")
printf -- 'not a key\n' >"$tmp/not-a-key.p8"
sources_in() { # file ghid ghsecret apple_id team_id key_id p8-path: the six answers
  local f=$1
  shift
  printf '%s\n' "$@" >"$f"
}
sources_in "$tmp/sources-in" "$ghid" "$ghsecret" "$apple_id" "$team_id" "$key_id" "$tmp/AuthKey.p8"
sources_items=$(sed -n "/^sources_items='/,/'\$/p" "$here/vm-env.sh" | sed "s/^sources_items='//; s/'\$//")
[[ $(grep -c . <<<"$sources_items") == 6 ]] || fail "expected 6 sources items, got: $sources_items"
no_sources_value() { # name [value]: no GitHub or Apple secret, plain or base64, in an argument list or the output
  local v w
  for v in "$ghsecret" "$p8" "$p8_body" "${2:-}"; do
    [[ -n $v ]] || continue
    for w in "$v" "$(printf '%s' "$v" | base64 -w0)"; do
      grep -qF -- "$w" "$log"/*.args && fail "$1: a source value appeared in an argument list"
      grep -qF -- "$w" "$tmp/out" && fail "$1: a source value was printed"
    done
  done
  return 0
}
sources_same_as_vault() { # name
  local name ns secret key
  while read -r name ns secret _ key _; do
    [[ $(value "$secret" "$key" "$ns") == "$(vault "$name")" ]] || fail "$1: $ns/$secret/$key differs from Vault $name"
  done <<<"$sources_items"
}
nothing_written() { # name
  [[ -z $(ls "$FAKE_VAULT") && -z $(ls "$root/k8s/authentik/secret" 2>/dev/null) ]] || fail "$1: something was written"
}

reset
new_vault
check 1 "identity-sources-secrets, nothing typed, empty vault" identity-sources-secrets </dev/null
grep -q 'no value for authentik-github-client-id' "$tmp/out" || fail "identity-sources-secrets: missing value not named"
nothing_written "identity-sources-secrets without values"

check 0 "identity-sources-secrets" identity-sources-secrets <"$tmp/sources-in"
[[ $(value authentik-github client_id) == "$ghid" && $(value authentik-github client_secret) == "$ghsecret" ]] ||
  fail "authentik-github Secret wrong"
[[ $(value authentik-apple client_id) == "$apple_id" && $(value authentik-apple team_id) == "$team_id" &&
  $(value authentik-apple key_id) == "$key_id" ]] || fail "authentik-apple Secret wrong"
[[ $(value authentik-apple private_key) == "$p8" ]] || fail "Apple private key is not the .p8 file's text"
sources_same_as_vault "identity-sources-secrets"
while read -r name ns secret _ key _; do
  [[ $(versions "$name") == 1 ]] || fail "Vault $name: not exactly one version"
  [[ $(<"$FAKE_VAULT/$name/description") == "$secret/$key in namespace $ns on arm-1, bootstrap/arm-1/vm-env.sh" ]] ||
    fail "Vault $name: description wrong"
done <<<"$sources_items"
[[ $(ls "$root/k8s/authentik/secret") == $'authentik-apple\nauthentik-github' ]] ||
  fail "identity-sources-secrets wrote other Secrets in namespace authentik"
[[ ! -e $log/restarts ]] || fail "identity-sources-secrets restarted cloudflared"
no_sources_value "identity-sources-secrets"

check 0 "identity-sources-secrets again, Enter keeps every value" identity-sources-secrets </dev/null
sources_same_as_vault "identity-sources-secrets again"
while read -r name _; do
  [[ $(versions "$name") == 1 ]] || fail "Vault $name: a new version without a change"
done <<<"$sources_items"
no_sources_value "identity-sources-secrets again"

printf '\n%s\n' "$ghsecret-rotated" >"$tmp/sources-secret"
check 0 "identity-sources-secrets, new GitHub secret only" identity-sources-secrets <"$tmp/sources-secret"
[[ $(versions authentik-github-client-secret) == 2 && $(value authentik-github client_secret) == "$ghsecret-rotated" ]] ||
  fail "new GitHub secret is not a second Vault version and the Secret"
[[ $(versions authentik-apple-private-key) == 1 && $(versions authentik-github-client-id) == 1 ]] ||
  fail "other source values changed although only Enter was typed"
no_sources_value "identity-sources-secrets, new secret" "$ghsecret-rotated"

# This vault holds only the source values: check exits 1 for the authentik-secrets lines.
check 1 "check, source values match" check
grep -qx 'authentik-apple-private-key: match' "$tmp/out" || fail "check: Apple private key not compared"
[[ $(grep -c ': match$' "$tmp/out") == 6 ]] || fail "check: not 6 source matches: $(cat "$tmp/out")"
grep -qE '[0-9a-f]{64}' "$tmp/out" && fail "check printed a hash"
no_sources_value "check, sources" "$ghsecret-rotated"

# Vault copies present, arm-1 Secrets gone (a rebuilt VM): Enter six times rebuilds them.
reset
check 0 "identity-sources-secrets, Enter x6 on a rebuilt arm-1" identity-sources-secrets </dev/null
sources_same_as_vault "identity-sources-secrets, rebuilt arm-1"
[[ $(versions authentik-apple-private-key) == 1 && $(versions authentik-github-client-secret) == 2 ]] ||
  fail "rebuild: a new Vault version"

# Values of the wrong form are refused, with nothing written and no value shown.
bad_source() { # name expected-message answers...
  local name=$1 msg=$2
  shift 2
  reset
  new_vault
  sources_in "$tmp/sources-bad" "$@"
  check 1 "identity-sources-secrets, $name" identity-sources-secrets <"$tmp/sources-bad"
  grep -qF -- "$msg" "$tmp/out" || fail "$name: no reason given: $(tail -n 1 "$tmp/out")"
  nothing_written "$name"
  no_sources_value "$name"
}
bad_source "bad team id" "authentik-apple-team-id is not 10 upper-case letters or digits (value not shown)" \
  "$ghid" "$ghsecret" "$apple_id" abcde12345 "$key_id" "$tmp/AuthKey.p8"
grep -qF abcde12345 "$tmp/out" && fail "bad team id: the value was printed"
bad_source "bad key id" "authentik-apple-key-id is not 10 upper-case letters or digits" \
  "$ghid" "$ghsecret" "$apple_id" "$team_id" FGHIJ6789 "$tmp/AuthKey.p8"
bad_source "Services ID with a semicolon" "authentik-apple-client-id is not a Services ID" \
  "$ghid" "$ghsecret" "org.example.auth;X" "$team_id" "$key_id" "$tmp/AuthKey.p8"
bad_source "not a .p8 file" "authentik-apple-private-key is not the PEM text of a .p8 file" \
  "$ghid" "$ghsecret" "$apple_id" "$team_id" "$key_id" "$tmp/not-a-key.p8"
bad_source "missing .p8 file" "authentik-apple-private-key: cannot read the file" \
  "$ghid" "$ghsecret" "$apple_id" "$team_id" "$key_id" "$tmp/no-such.p8"

# The .p8 path prompt: pasted key text is refused (and drained), CRLF is stripped, "~", quotes
# and spaces are accepted, a file over 4096 bytes is refused.
bad_source "pasted PEM text at the path prompt" "type the path of the .p8 file, not the key" \
  "$ghid" "$ghsecret" "$apple_id" "$team_id" "$key_id" "$pem_begin" "$p8_body" "$pem_end"
grep -qF "$p8_body" "$tmp/out" && fail "pasted PEM text: key material in the output"
head -c 4097 /dev/zero | tr '\0' 'A' >"$tmp/big.p8"
bad_source "a .p8 file over 4096 bytes" "is larger than 4096 bytes" \
  "$ghid" "$ghsecret" "$apple_id" "$team_id" "$key_id" "$tmp/big.p8"
printf -- '%s\r\n%s\r\n%s\r\n' "$pem_begin" "$p8_body" "$pem_end" >"$tmp/crlf.p8"
p8_accepted() { # name path: the .p8 path as typed is accepted and the stored value is $p8
  reset
  new_vault
  sources_in "$tmp/sources-p8" "$ghid" "$ghsecret" "$apple_id" "$team_id" "$key_id" "$2"
  HOME=$tmp check 0 "identity-sources-secrets, $1" identity-sources-secrets <"$tmp/sources-p8"
  [[ $(value authentik-apple private_key) == "$p8" ]] || fail "$1: Apple private key differs from the .p8 file's text"
  [[ $(vault authentik-apple-private-key) == "$p8" ]] || fail "$1: Vault copy differs from the .p8 file's text"
  no_sources_value "$1"
}
p8_accepted "CRLF .p8 file" "$tmp/crlf.p8"
[[ $(value authentik-apple private_key) != *$'\r'* ]] || fail "CRLF .p8 file: a CR was stored"
# shellcheck disable=SC2088 # the script under test must get a literal ~
p8_accepted "path with ~" "~/AuthKey.p8"
p8_accepted "path in double quotes" "\"$tmp/AuthKey.p8\""
p8_accepted "path in single quotes with spaces" "  '$tmp/AuthKey.p8'  "

# turnstile-secrets: the widget's site key and secret from bootstrap/arm-1 state; Vault
# copies first, then the Secret authentik-turnstile. Nothing typed.
ts_site=0x4AAAAAAAfakesitekey01 ts_secret=0x4AAAAAAAfake-turnstile-secret-0123456789
turnstile_items=$(sed -n "/^turnstile_items='/,/'\$/p" "$here/vm-env.sh" | sed "s/^turnstile_items='//; s/'\$//")
[[ $(grep -c . <<<"$turnstile_items") == 2 ]] || fail "expected 2 turnstile items, got: $turnstile_items"
no_turnstile_secret() { # name [value]: no Turnstile secret, plain or base64, in an argument list or the output
  local v w
  for v in "$ts_secret" "${2:-}"; do
    [[ -n $v ]] || continue
    for w in "$v" "$(printf '%s' "$v" | base64 -w0)"; do
      grep -qF -- "$w" "$log"/*.args && fail "$1: the Turnstile secret appeared in an argument list"
      grep -qF -- "$w" "$tmp/out" && fail "$1: the Turnstile secret was printed"
    done
  done
  return 0
}

reset
new_vault
check 1 "turnstile-secrets, widget not applied" turnstile-secrets </dev/null
grep -q 'no value for authentik-turnstile-site-key' "$tmp/out" || fail "turnstile-secrets: missing value not named"
nothing_written "turnstile-secrets without the widget"

FAKE_TS_SITE_KEY=$ts_site FAKE_TS_SECRET='not a key' check 1 "turnstile-secrets, bad secret" turnstile-secrets </dev/null
grep -qF 'authentik-turnstile-secret-key is not a Turnstile key' "$tmp/out" || fail "bad Turnstile secret: no reason given"
grep -qF 'not a key' "$tmp/out" && fail "bad Turnstile secret: the value was printed"
nothing_written "turnstile-secrets, bad secret"

export FAKE_TS_SITE_KEY=$ts_site FAKE_TS_SECRET=$ts_secret
check 0 "turnstile-secrets" turnstile-secrets </dev/null
[[ $(value authentik-turnstile site_key) == "$ts_site" && $(value authentik-turnstile secret_key) == "$ts_secret" ]] ||
  fail "authentik-turnstile Secret wrong"
while read -r name ns secret _ key _; do
  [[ $(versions "$name") == 1 ]] || fail "Vault $name: not exactly one version"
  [[ $(vault "$name") == "$(value "$secret" "$key" "$ns")" ]] || fail "turnstile-secrets: $secret/$key differs from Vault $name"
  [[ $(<"$FAKE_VAULT/$name/description") == "$secret/$key in namespace $ns on arm-1, bootstrap/arm-1/vm-env.sh" ]] ||
    fail "Vault $name: description wrong"
done <<<"$turnstile_items"
[[ $(ls "$root/k8s/authentik/secret") == authentik-turnstile ]] || fail "turnstile-secrets wrote other Secrets"
grep -q 'rollout restart' "$log/k3s.args" && fail "turnstile-secrets restarted cloudflared"
no_turnstile_secret "turnstile-secrets"

check 0 "turnstile-secrets again, unchanged" turnstile-secrets </dev/null
[[ $(versions authentik-turnstile-secret-key) == 1 ]] || fail "turnstile-secrets: a new Vault version without a change"

FAKE_TS_SECRET=$ts_secret-rotated check 0 "turnstile-secrets, rotated secret" turnstile-secrets </dev/null
[[ $(versions authentik-turnstile-secret-key) == 2 && $(value authentik-turnstile secret_key) == "$ts_secret-rotated" ]] ||
  fail "rotated Turnstile secret is not a second Vault version and the Secret"
[[ $(versions authentik-turnstile-site-key) == 1 ]] || fail "site key: a new Vault version without a change"
no_turnstile_secret "turnstile-secrets, rotated" "$ts_secret-rotated"

# This vault holds only the Turnstile values: check exits 1 for the authentik-secrets lines.
FAKE_TS_SECRET=$ts_secret-rotated check 1 "check, Turnstile values match" check
[[ $(grep -c '^authentik-turnstile-.*: match$' "$tmp/out") == 2 ]] || fail "check: not 2 Turnstile matches: $(cat "$tmp/out")"
grep -qE '[0-9a-f]{64}' "$tmp/out" && fail "check printed a hash"
no_turnstile_secret "check, Turnstile" "$ts_secret-rotated"
unset FAKE_TS_SITE_KEY FAKE_TS_SECRET

# pgadmin-secrets: the login email and the hostname from arm-1.vars, the first-login
# password made once, the API token typed; Vault copies first, then namespace pgadmin and
# three Secrets. pgadmin-bootstrap mixes a "state" and a "once" value.
pga_vars="$vars TF_VAR_pgadmin_hostname=pgadmin.example.org TF_VAR_owner_email=owner@example.org"
pga_token=fake-pgadmin-api-token-0123456789
printf '%s\n' "$pga_token" >"$tmp/pgadmin-in"
pgadmin_items=$(sed -n "/^pgadmin_items='/,/'\$/p" "$here/vm-env.sh" | sed "s/^pgadmin_items='//; s/'\$//")
[[ $(grep -c . <<<"$pgadmin_items") == 4 ]] || fail "expected 4 pgadmin items, got: $pgadmin_items"
grep -v '^authentik-pgadmin-' <<<"$pgadmin_items" | grep -q . && fail "a pgadmin Vault name lacks the authentik-pgadmin- prefix"
no_pgadmin_value() { # name [value]: no token or password, plain or base64, in an argument list or the output
  local v w
  for v in "$pga_token" "$(vault authentik-pgadmin-default-password 2>/dev/null)" "${2:-}"; do
    [[ -n $v ]] || continue
    for w in "$v" "$(printf '%s' "$v" | base64 -w0)"; do
      grep -qF -- "$w" "$log"/*.args && fail "$1: a pgadmin value appeared in an argument list"
      grep -qF -- "$w" "$tmp/out" && fail "$1: a pgadmin value was printed"
    done
  done
  return 0
}
pgadmin_same_as_vault() { # name
  local name ns secret key
  while read -r name ns secret _ key _; do
    [[ $(value "$secret" "$key" "$ns") == "$(vault "$name")" ]] || fail "$1: $ns/$secret/$key differs from Vault $name"
  done <<<"$pgadmin_items"
}
pgadmin_nothing_written() { # name
  [[ -z $(ls "$FAKE_VAULT") && ! -e $root/k8s/ns/pgadmin ]] || fail "$1: something was written"
}

reset
new_vault
check 1 "pgadmin-secrets, no hostname or email" pgadmin-secrets <"$tmp/pgadmin-in"
pgadmin_nothing_written "pgadmin-secrets without arm-1.vars values"
printf '%s TF_VAR_pgadmin_hostname=-bad\n' "$pga_vars" >"$tmp/conf/arm-1.vars"
check 1 "pgadmin-secrets, bad hostname" pgadmin-secrets <"$tmp/pgadmin-in"
grep -qF 'authentik-pgadmin-hostname is not a hostname' "$tmp/out" || fail "bad pgadmin hostname: no reason given"
pgadmin_nothing_written "pgadmin-secrets, bad hostname"
printf '%s TF_VAR_owner_email=not-an-email\n' "$pga_vars" >"$tmp/conf/arm-1.vars"
check 1 "pgadmin-secrets, bad email" pgadmin-secrets <"$tmp/pgadmin-in"
grep -qF 'authentik-pgadmin-default-email is not an email address (value not shown)' "$tmp/out" || fail "bad email: no reason given"
grep -qF 'not-an-email' "$tmp/out" && fail "bad email: the value was printed"
pgadmin_nothing_written "pgadmin-secrets, bad email"
printf '%s\n' "$pga_vars" >"$tmp/conf/arm-1.vars"
check 1 "pgadmin-secrets, nothing typed, empty vault" pgadmin-secrets </dev/null
grep -q 'no value for authentik-pgadmin-api-token' "$tmp/out" || fail "pgadmin-secrets: missing token not named"
pgadmin_nothing_written "pgadmin-secrets without a token"

check 0 "pgadmin-secrets" pgadmin-secrets <"$tmp/pgadmin-in"
grep -qx 'pod-security.kubernetes.io/enforce=restricted' "$root/k8s/ns/pgadmin" || fail "namespace pgadmin: restricted not enforced"
[[ $(value pgadmin-bootstrap PGADMIN_DEFAULT_EMAIL pgadmin) == owner@example.org ]] || fail "pgAdmin email wrong"
[[ $(value pgadmin-bootstrap PGADMIN_DEFAULT_PASSWORD pgadmin | base64 -d | wc -c) == 32 ]] || fail "pgAdmin password is not 32 random bytes"
[[ $(value pgadmin-hostname hostname pgadmin) == pgadmin.example.org ]] || fail "pgAdmin hostname wrong (no scheme expected)"
[[ $(value pgadmin-authentik-token token pgadmin) == "$pga_token" ]] || fail "pgadmin-authentik-token Secret wrong"
pgadmin_same_as_vault "pgadmin-secrets"
while read -r name ns secret _ key _; do
  [[ $(versions "$name") == 1 ]] || fail "Vault $name: not exactly one version"
  [[ $(<"$FAKE_VAULT/$name/description") == "$secret/$key in namespace $ns on arm-1, bootstrap/arm-1/vm-env.sh" ]] ||
    fail "Vault $name: description wrong"
done <<<"$pgadmin_items"
[[ $(ls "$root/k8s/pgadmin/secret") == $'pgadmin-authentik-token\npgadmin-bootstrap\npgadmin-hostname' ]] ||
  fail "pgadmin-secrets wrote other Secrets in namespace pgadmin"
[[ ! -e $root/k8s/ns/authentik ]] || fail "pgadmin-secrets touched namespace authentik"
[[ ! -e $log/restarts ]] || fail "pgadmin-secrets restarted cloudflared"
no_pgadmin_value "pgadmin-secrets"

pga_password=$(value pgadmin-bootstrap PGADMIN_DEFAULT_PASSWORD pgadmin)
check 0 "pgadmin-secrets again, Enter keeps the token" pgadmin-secrets </dev/null
pgadmin_same_as_vault "pgadmin-secrets again"
while read -r name _; do
  [[ $(versions "$name") == 1 ]] || fail "Vault $name: a new version without a change"
done <<<"$pgadmin_items"
[[ $(value pgadmin-bootstrap PGADMIN_DEFAULT_PASSWORD pgadmin) == "$pga_password" ]] || fail "pgAdmin password replaced on a second run"
no_pgadmin_value "pgadmin-secrets again"

# A new email in arm-1.vars: a new Vault version and the Secret replaced, the password kept.
printf '%s TF_VAR_owner_email=new-owner@example.org\n' "$pga_vars" >"$tmp/conf/arm-1.vars"
check 0 "pgadmin-secrets, new email" pgadmin-secrets </dev/null
[[ $(versions authentik-pgadmin-default-email) == 2 && $(value pgadmin-bootstrap PGADMIN_DEFAULT_EMAIL pgadmin) == new-owner@example.org ]] ||
  fail "new email is not a second Vault version and the Secret"
[[ $(versions authentik-pgadmin-default-password) == 1 && $(value pgadmin-bootstrap PGADMIN_DEFAULT_PASSWORD pgadmin) == "$pga_password" ]] ||
  fail "pgAdmin password changed with the email"
pgadmin_same_as_vault "pgadmin-secrets, new email"
printf '%s\n' "$pga_vars" >"$tmp/conf/arm-1.vars"
check 0 "pgadmin-secrets, email back" pgadmin-secrets </dev/null

# This vault holds only the pgadmin values: check exits 1 for the authentik-secrets lines.
check 1 "check, pgadmin values match" check
[[ $(grep -c '^authentik-pgadmin-.*: match$' "$tmp/out") == 4 ]] || fail "check: not 4 pgadmin matches: $(cat "$tmp/out")"
grep -qE '[0-9a-f]{64}' "$tmp/out" && fail "check printed a hash"
no_pgadmin_value "check, pgadmin"
sed -i "s/^  PGADMIN_DEFAULT_PASSWORD: .*/  PGADMIN_DEFAULT_PASSWORD: $(printf other | base64 -w0)/" "$root/k8s/pgadmin/secret/pgadmin-bootstrap"
check 1 "check, pgAdmin password changed on arm-1" check
grep -qx 'authentik-pgadmin-default-password: mismatch' "$tmp/out" || fail "check: pgAdmin password mismatch not reported"
tokens=$(versions authentik-pgadmin-api-token)
printf '%s-rotated\n' "$pga_token" >"$tmp/pgadmin-token2"
check 1 "pgadmin-secrets, password differs on arm-1" pgadmin-secrets <"$tmp/pgadmin-token2"
grep -q 'differs from the Vault copy; nothing written' "$tmp/out" || fail "pgadmin-secrets: no reason given for the refusal"
[[ $(versions authentik-pgadmin-api-token) == "$tokens" ]] || fail "a refused pgadmin-secrets run added a Vault version"

# Vault copies present, arm-1 Secrets gone (a rebuilt VM): Enter rebuilds them.
reset
check 0 "pgadmin-secrets, Enter on a rebuilt arm-1" pgadmin-secrets </dev/null
pgadmin_same_as_vault "pgadmin-secrets, rebuilt arm-1"
grep -qx 'pod-security.kubernetes.io/enforce=restricted' "$root/k8s/ns/pgadmin" || fail "rebuild: namespace pgadmin not restricted"
[[ $(value pgadmin-bootstrap PGADMIN_DEFAULT_PASSWORD pgadmin) == "$pga_password" ]] || fail "rebuild: not the original pgAdmin password"
[[ $(versions authentik-pgadmin-default-password) == 1 && $(versions authentik-pgadmin-api-token) == 1 ]] || fail "rebuild: a new Vault version"
no_pgadmin_value "pgadmin-secrets, rebuilt arm-1"
# The password's Vault copy is gone while the Secret still exists: a new password would
# be made, so the run is refused and nothing is written.
mv "$FAKE_VAULT/authentik-pgadmin-default-password" "$tmp/pgadmin-password.moved"
cp "$root/k8s/pgadmin/secret/pgadmin-bootstrap" "$tmp/pgadmin-bootstrap.before"
check 1 "pgadmin-secrets, refused, password Vault copy gone" pgadmin-secrets </dev/null
grep -q 'differs from the Vault copy; nothing written' "$tmp/out" || fail "pgadmin-secrets: no reason given for the refusal"
[[ ! -e $FAKE_VAULT/authentik-pgadmin-default-password ]] || fail "a refused pgadmin-secrets run created a Vault copy"
cmp -s "$root/k8s/pgadmin/secret/pgadmin-bootstrap" "$tmp/pgadmin-bootstrap.before" || fail "pgadmin-bootstrap changed by a refused run"
mv "$tmp/pgadmin-password.moved" "$FAKE_VAULT/authentik-pgadmin-default-password"
printf '%s\n' "$vars" >"$tmp/conf/arm-1.vars"

check 1 "unknown subcommand" install

exit "$failures"
