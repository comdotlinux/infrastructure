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
[[ "$*" == "output -raw tunnel_token" ]] && printf '%s' "$FAKE_TOKEN"
[[ "$*" == "output -raw authentik_tunnel_token" ]] && printf '%s' "$FAKE_AK_TOKEN"
exit 0
EOF
# bootstrap/state/run.sh: the backup bucket's S3 values.
cat >"$tmp/state-run.sh" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  "output -raw backup_s3_access_key_id") printf '%s' fake-access-key-id ;;
  "output -raw backup_s3_secret_access_key") printf '%s' "$FAKE_S3_SECRET" ;;
  "output -raw backup_s3_endpoint") printf '%s' https://ns.compat.objectstorage.region-1.example.org ;;
  "output -raw backup_s3_region") printf '%s' region-1 ;;
  *) exit 1 ;;
esac
EOF
# k3s kubectl against a directory: $FAKE_ROOT/k8s/<kind>/<name> holds each object.
cat >"$tmp/bin/k3s" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$LOG/k3s.args"
[[ $1 == kubectl ]] || exit 1
shift
db=$FAKE_ROOT/k8s
mkdir -p "$db/secret" "$db/deployment"
[[ $1 == -n ]] && { [[ $2 == authentik ]] || exit 1; shift 2; }
manifest_name() { sed -n 's/^  name: //p' "$1" | head -n 1; }
case "$*" in
  "get namespace authentik") [[ -e $db/namespace ]] ;;
  "create namespace authentik") [[ ! -e $db/namespace ]] && : >"$db/namespace" ;;
  "get secret "*) [[ -e $db/secret/$3 ]] ;;
  "get deployment cloudflared") [[ -e $db/deployment/cloudflared ]] ;;
  "rollout restart deployment cloudflared") : ;;
  "get secrets -o name") [[ -e $db/namespace ]] && ls "$db/secret" | sed 's|^|secret/|' ;;
  "apply --server-side --field-manager=vm-env -f -")
    cat >"$db/in" && mv "$db/in" "$db/secret/$(manifest_name "$db/in")" ;;
  "create -f -")
    cat >"$db/in"
    [[ ! -e $db/secret/$(manifest_name "$db/in") ]] || { echo "AlreadyExists" >&2; exit 1; }
    mv "$db/in" "$db/secret/$(manifest_name "$db/in")" ;;
  *) echo "k3s stub: unexpected kubectl $*" >&2; exit 1 ;;
esac
EOF
# The download and the checksum: only FAKE_BINARY with the pinned sum passes.
cat >"$tmp/bin/curl" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$LOG/curl.args"
while [[ $1 != -o ]]; do shift; done
printf '%s' "$FAKE_DOWNLOAD" >"$2"
EOF
cat >"$tmp/bin/sha256sum" <<'EOF'
#!/usr/bin/env bash
read -r sum file
[[ $sum == "$PINNED" && -f $file && $(<"$file") == fake-cloudflared-binary ]]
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
[[ $1 == is-active ]] && echo active
exit 0
EOF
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
export FAKE_S3_SECRET=fake-s3-secret-0123456789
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
for c in daemon-reload 'enable cloudflared-arm-1.service' 'restart cloudflared-arm-1.service'; do
  grep -qx "$c" "$log/systemctl.args" || fail "systemctl $c not run"
done
no_token "cloudflared"

check 0 "cloudflared again" cloudflared
[[ $(grep -c . "$log/curl.args") == 1 ]] || fail "binary downloaded again although present"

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

# authentik-secrets: the Secrets of namespace authentik, from stdin values only.
password='correct horse battery staple'
printf '%s\n%s\n' "$password" "$password" >"$tmp/pw"
# value <secret> <key>: the decoded value in the fake cluster.
value() { sed -n "s/^  $2: //p" "$root/k8s/secret/$1" | base64 -d; }
no_secret_value() { # name: no secret value in an argument list or the output
  local v
  for v in "$FAKE_AK_TOKEN" "$FAKE_S3_SECRET" "$password" "$(value authentik-secret-key AUTHENTIK_SECRET_KEY)" \
    "$(value authentik-bootstrap AUTHENTIK_BOOTSTRAP_PASSWORD_HASH)"; do
    [[ -n $v ]] || continue
    grep -qF -- "$v" "$log"/*.args && fail "$1: a secret value appeared in an argument list"
    grep -qF -- "$v" "$tmp/out" && fail "$1: a secret value was printed"
  done
  return 0
}
reset
check 0 "authentik-secrets" authentik-secrets <"$tmp/pw"
[[ -e $root/k8s/namespace ]] || fail "namespace authentik not created"
[[ $(value cloudflared-authentik token) == "$FAKE_AK_TOKEN" ]] || fail "tunnel token Secret wrong"
[[ $(value backup-s3 ACCESS_KEY_ID) == fake-access-key-id && $(value backup-s3 ACCESS_SECRET_KEY) == "$FAKE_S3_SECRET" ]] ||
  fail "backup-s3 keys wrong"
[[ $(value backup-s3 ENDPOINT_URL) == https://ns.compat.objectstorage.region-1.example.org && $(value backup-s3 REGION) == region-1 ]] ||
  fail "backup-s3 endpoint or region wrong"
[[ $(value authentik-env AUTHENTIK_WEB__BASE_URL) == https://auth.example.org ]] || fail "base URL wrong"
[[ $(value authentik-secret-key AUTHENTIK_SECRET_KEY | base64 -d | wc -c) == 60 ]] || fail "secret key is not 60 random bytes"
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
no_secret_value "authentik-secrets"

secret_key=$(value authentik-secret-key AUTHENTIK_SECRET_KEY)
FAKE_AK_TOKEN=fake-authentik-tunnel-token-rotated check 0 "authentik-secrets again, no password asked" authentik-secrets </dev/null
[[ $(value cloudflared-authentik token) == fake-authentik-tunnel-token-rotated ]] || fail "tunnel token not replaced"
[[ $(value authentik-secret-key AUTHENTIK_SECRET_KEY) == "$secret_key" ]] || fail "secret key replaced on a second run"
[[ $(value authentik-bootstrap AUTHENTIK_BOOTSTRAP_PASSWORD_HASH) == "$hash" ]] || fail "password hash replaced"
grep -q 'rollout restart' "$log/k3s.args" && fail "restarted a cloudflared deployment that does not exist"
: >"$root/k8s/deployment/cloudflared"
check 0 "authentik-secrets with cloudflared deployed" authentik-secrets </dev/null
grep -qx 'kubectl -n authentik rollout restart deployment cloudflared' "$log/k3s.args" || fail "cloudflared not restarted"
check 0 "status, authentik Secrets" status
grep -qx 'secret/authentik-env' "$tmp/out" || fail "status: Secret names missing"
no_secret_value "status"

reset
printf 'one\ntwo\n' >"$tmp/pw-differ"
check 1 "authentik-secrets, passwords differ" authentik-secrets <"$tmp/pw-differ"
[[ ! -e $root/k8s/namespace ]] || fail "namespace created although the passwords differ"
check 1 "authentik-secrets, empty password" authentik-secrets </dev/null
FAKE_AK_TOKEN='' check 1 "authentik-secrets, no tunnel token" authentik-secrets <"$tmp/pw"
[[ ! -e $root/k8s/namespace ]] || fail "namespace created without a tunnel token"
FAKE_S3_SECRET='' check 1 "authentik-secrets, no S3 secret" authentik-secrets <"$tmp/pw"
[[ -z $(ls "$root/k8s/secret" 2>/dev/null) ]] || fail "a Secret written without the S3 secret"
printf 'export ARM1_SSH=user@vm.example.org TF_VAR_auth_hostname=-bad\n' >"$tmp/conf/arm-1.vars"
check 1 "authentik-secrets, bad hostname" authentik-secrets <"$tmp/pw"
printf '%s\n' "$vars" >"$tmp/conf/arm-1.vars"

check 1 "unknown subcommand" install

exit "$failures"
