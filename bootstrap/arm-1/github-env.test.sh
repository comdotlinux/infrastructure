#!/usr/bin/env bash
# Offline test for bootstrap/arm-1/github-env.sh. gh, ssh, run.sh and vm-env.sh are
# replaced with stubs that log their arguments and the values they receive; the config
# files hold dummy values.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
log="$tmp/log"
mkdir "$tmp/bin" "$tmp/conf" "$log"

cat >"$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$LOG/gh.args"
case "$1 $2" in
  "api user") printf '%s\n' "$FAKE_LOGIN" ;;
  "secret set") cat >"$LOG/value.$3" ;;
  *) exit 2 ;;
esac
EOF
cat >"$tmp/bin/ssh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$LOG/ssh.args"
printf 'ssh-ed25519 AAAAhostkey root@real-host-name\n'
EOF
cat >"$tmp/run.sh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$LOG/run.args"
[[ $1 == output ]] && printf 'out-%s' "$3"
exit 0
EOF
cat >"$tmp/vm-env.sh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$LOG/vm-env.args"
printf 'new-private-key\n' >"$INFRA_CONFIG_DIR/arm-1-ci-ed25519"
printf 'ssh-ed25519 new-public-key\n' >"$INFRA_CONFIG_DIR/arm-1-ci-ed25519.pub"
EOF
chmod +x "$tmp/bin/"* "$tmp/run.sh" "$tmp/vm-env.sh"

printf 'export TF_VAR_github_repository=owner/repo\n' >"$tmp/conf/bootstrap.vars"
cat >"$tmp/conf/arm-1.vars" <<'EOF'
export TF_VAR_ssh_hostname=var-ssh TF_VAR_kube_hostname=var-kube ARM1_SSH=user@vm.example.org
EOF
new_key() { printf -- '-----BEGIN OPENSSH PRIVATE KEY-----\nkey-body\n-----END OPENSSH PRIVATE KEY-----\n' >"$tmp/conf/arm-1-ci-ed25519"; printf 'ssh-ed25519 pub\n' >"$tmp/conf/arm-1-ci-ed25519.pub"; }

export PATH="$tmp/bin:$PATH" INFRA_CONFIG_DIR="$tmp/conf" LOG="$log"
export ARM1_RUN_SH="$tmp/run.sh" ARM1_VM_ENV_SH="$tmp/vm-env.sh" FAKE_LOGIN=owner
failures=0
fail() { echo "FAIL $*"; failures=$((failures + 1)); }
ok() { echo "ok   $*"; }
n=0
check() { # expected-exit name [args...]
  local want=$1 name=$2 got=0
  shift 2
  n=$((n + 1))
  mkdir "$tmp/old.$n" && mv "$log" "$tmp/old.$n/" && mkdir "$log"
  "$here/github-env.sh" "$@" </dev/null >"$tmp/out" 2>&1 || got=$?
  if { [[ $want == 0 ]] && [[ $got == 0 ]]; } || { [[ $want != 0 ]] && [[ $got != 0 ]]; }; then
    ok "$name: $(tail -n 1 "$tmp/out")"
  else
    fail "$name (exit $got): $(tail -n 1 "$tmp/out")"
  fi
}

check 1 "no subcommand"
check 1 "unknown subcommand" pull
check 1 "push with arguments" push extra
check 1 "rotate-token with another flag" rotate-token -destroy
check 1 "push without a key pair" push
grep -qs '^secret set' "$log/gh.args" && fail "secret set without a key pair"
new_key
FAKE_LOGIN=someone check 1 "gh logged in as someone else" push
[[ ! -e $log/value.ARM1_SSH_HOSTNAME ]] || fail "secret set although gh is not the owner"

check 0 "push" push
want='ARM1_ACCESS_CLIENT_ID ARM1_ACCESS_CLIENT_SECRET ARM1_KUBE_HOSTNAME ARM1_SSH_HOSTNAME ARM1_SSH_HOST_KEY ARM1_SSH_PRIVATE_KEY'
got=$(cd "$log" && printf '%s\n' value.* | cut -d. -f2 | LC_ALL=C sort | tr '\n' ' ')
[[ $got == "$want " ]] || fail "push set [$got], want [$want]"
grep '^secret set' "$log/gh.args" | grep -vq -- '--env production --repo owner/repo$' && fail "a secret set call lacks --env production --repo owner/repo"
for pair in ARM1_SSH_HOSTNAME=var-ssh ARM1_KUBE_HOSTNAME=var-kube \
  ARM1_ACCESS_CLIENT_ID=out-ci_client_id ARM1_ACCESS_CLIENT_SECRET=out-ci_client_secret; do
  [[ $(<"$log/value.${pair%%=*}") == "${pair#*=}" ]] || fail "wrong value for ${pair%%=*}"
done
if cmp -s "$log/value.ARM1_SSH_HOST_KEY" <(printf 'ssh-ed25519 AAAAhostkey'); then ok "host key sent without its comment"
else fail "host key sent as: $(cat "$log/value.ARM1_SSH_HOST_KEY")"; fi
grep -q 'ControlPath=none user@vm.example.org cat /etc/ssh/ssh_host_ed25519_key.pub' "$log/ssh.args" ||
  fail "host key not read over the owner's SSH session"
grep -q 'key-body' "$log/value.ARM1_SSH_PRIVATE_KEY" || fail "private key not sent"
grep -qE 'out-|var-|key-body' "$log/gh.args" && fail "a value appeared in gh's arguments"
grep -qE 'out-|var-|key-body|AAAAhostkey' "$tmp/out" && fail "a value was printed"

check 0 "rotate-key" rotate-key
[[ $(<"$log/vm-env.args") == ci-user ]] || fail "rotate-key did not run vm-env.sh ci-user"
olds=("$tmp/conf/arm-1-ci-ed25519.old-"*)
grep -q key-body "${olds[0]}" || fail "old private key not kept as .old-<time>"
[[ $(<"$log/value.ARM1_SSH_PRIVATE_KEY") == new-private-key ]] || fail "rotate-key did not push the new key"

check 0 "rotate-token" rotate-token
[[ $(head -n 1 "$log/run.args") == "apply -replace=cloudflare_zero_trust_access_service_token.ci" ]] ||
  fail "rotate-token did not replace the token first"
[[ -e $log/value.ARM1_ACCESS_CLIENT_SECRET ]] || fail "rotate-token did not push"
check 0 "rotate-token -auto-approve" rotate-token -auto-approve
[[ $(head -n 1 "$log/run.args") == "apply -replace=cloudflare_zero_trust_access_service_token.ci -auto-approve" ]] ||
  fail "rotate-token did not pass -auto-approve"

exit "$failures"
