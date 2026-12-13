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
exec "$@"
EOF
cat >"$tmp/run.sh" <<'EOF'
#!/usr/bin/env bash
[[ "$*" == "output -raw tunnel_token" ]] && printf '%s' "$FAKE_TOKEN"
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
chmod +x "$tmp/bin/"* "$tmp/run.sh"
printf 'export ARM1_SSH=user@vm.example.org\n' >"$tmp/conf/arm-1.vars"

export PATH="$tmp/bin:$PATH" INFRA_CONFIG_DIR="$tmp/conf" LOG="$log" ARM1_RUN_SH="$tmp/run.sh"
export PINNED="$pinned" FAKE_TOKEN="$token" FAKE_DOWNLOAD=fake-cloudflared-binary FAKE_SSHD_T=''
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
[[ $(<"$root/etc/cloudflared/arm-1.env") == "TUNNEL_TOKEN=$token" ]] || fail "env file does not hold the token"
[[ $(stat -c %a "$root/etc/cloudflared/arm-1.env") == 600 ]] || fail "env file is not mode 600"
[[ $(stat -c %a "$root/etc/cloudflared") == 700 ]] || fail "/etc/cloudflared is not mode 700"
unit="$root/etc/systemd/system/cloudflared-arm-1.service"
grep -qx "ExecStart=/opt/cloudflared/$version/cloudflared tunnel --no-autoupdate run --post-quantum" "$unit" ||
  fail "unit does not start the pinned binary with --post-quantum"
grep -qx 'EnvironmentFile=/etc/cloudflared/arm-1.env' "$unit" || fail "unit does not read the env file"
grep -qx 'DynamicUser=yes' "$unit" || fail "unit runs as root"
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
[[ ! -e "$root/etc/cloudflared/arm-1.env" ]] || fail "env file written without a token"

reset
check 0 "ci-user" ci-user
[[ -s "$tmp/conf/arm-1-ci-ed25519" && -s "$tmp/conf/arm-1-ci-ed25519.pub" ]] || fail "key pair not created"
[[ $(stat -c %a "$tmp/conf/arm-1-ci-ed25519") == 600 ]] || fail "private key is not mode 600"
ak="$root/home/ci-deploy/.ssh/authorized_keys"
pub=$(cut -d' ' -f1,2 "$tmp/conf/arm-1-ci-ed25519.pub")
[[ $(<"$ak") == "from=\"127.0.0.1,::1\",restrict $pub ci-deploy@arm-1" ]] || fail "authorized_keys: $(cat "$ak")"
[[ $(stat -c %a "$ak") == 600 && $(stat -c %a "$root/home/ci-deploy/.ssh") == 700 ]] || fail "wrong modes on .ssh"
[[ $(<"$root/etc/sudoers.d/ci-deploy") == 'ci-deploy ALL=(ALL) NOPASSWD:ALL' ]] || fail "sudoers line wrong"
[[ $(stat -c %a "$root/etc/sudoers.d/ci-deploy") == 440 ]] || fail "sudoers file is not mode 440"
grep -q '^-cqf ' "$log/visudo.args" || fail "sudoers not checked with visudo"
grep -qx '\-p \* ci-deploy' "$log/usermod.args" || fail "password not set to *"
grep -q 'BEGIN OPENSSH PRIVATE KEY' "$tmp/out" "$log"/*.args && fail "private key printed or in an argument list"
cp "$tmp/conf/arm-1-ci-ed25519" "$tmp/key.first"

check 0 "ci-user again" ci-user
cmp -s "$tmp/conf/arm-1-ci-ed25519" "$tmp/key.first" || fail "key pair replaced on a second run"
[[ $(grep -c . "$log/useradd.args") == 1 ]] || fail "user created twice"
backups=("$ak".bak-*)
[[ ${#backups[@]} == 1 && -e ${backups[0]} ]] || fail "previous authorized_keys not kept"

FAKE_SSHD_T=$'allowusers owner\n' check 0 "ci-user, sshd AllowUsers set" ci-user
grep -q 'WARNING: sshd limits logins' "$tmp/out" || fail "no warning about AllowUsers"

check 0 "status" status
grep -qx 'cloudflared-arm-1.service: active' "$tmp/out" || fail "status: service state missing"
grep -q 'ED25519' "$tmp/out" || fail "status: key fingerprint missing"

check 0 "remove-ci-key" remove-ci-key
[[ ! -e $ak ]] || fail "key still installed"
revoked=("$ak".revoked-*)
[[ -e ${revoked[0]} ]] || fail "removed key not kept as .revoked-<time>"
check 0 "remove-ci-key again" remove-ci-key
grep -q 'no CI key installed' "$tmp/out" || fail "second remove-ci-key did not say so"

check 1 "unknown subcommand" install

exit "$failures"
