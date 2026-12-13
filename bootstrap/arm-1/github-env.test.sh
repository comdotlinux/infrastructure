#!/usr/bin/env bash
# Offline test for bootstrap/arm-1/github-env.sh. gh, ssh, ssh-agent, ssh-add,
# cloudflared, run.sh and vm-env.sh are stubs that log their arguments and the values
# they receive; the config files hold dummy values. XDG_RUNTIME_DIR points at a fresh
# directory under /dev/shm (tmpfs).
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
log="$tmp/log"
mkdir "$tmp/bin" "$tmp/conf" "$log"
runtime=$(mktemp -d /dev/shm/github-env-test.XXXXXX)

ssh-keygen -q -t ed25519 -N '' -C root@real-host-name -f "$tmp/hostkey"
host_key=$(cut -d' ' -f1,2 "$tmp/hostkey.pub")
host_fp=$(ssh-keygen -lf "$tmp/hostkey.pub" | cut -d' ' -f2)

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
if [[ $1 == -Q ]]; then echo mlkem768x25519-sha256; exit 0; fi
if [[ $* == *"cat /etc/ssh/ssh_host_ed25519_key.pub" ]]; then
  echo "$*" >>"$LOG/ssh.args"
  [[ $1 == -n ]] || cat >/dev/null # like real ssh: without -n it eats the prompt's answer
  cat "$FAKE_HOST_PUB"
  exit 0
fi
printf '%s\n' "$@" >"$LOG/tunnel.args"
env >"$LOG/tunnel.env"
EOF
cat >"$tmp/bin/ssh-agent" <<'EOF'
#!/usr/bin/env bash
[[ $1 == -k ]] && exit 0
echo "SSH_AUTH_SOCK=$3; export SSH_AUTH_SOCK; SSH_AGENT_PID=4242; export SSH_AGENT_PID;"
EOF
cat >"$tmp/bin/ssh-add" <<'EOF'
#!/usr/bin/env bash
cat >"$LOG/agent.key"
EOF
cat >"$tmp/run.sh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$LOG/run.args"
case $1 in
  output) printf 'out-%s' "$3" ;;
  plan) for a; do [[ $a == -out=* ]] && echo encrypted-plan >"${a#-out=}"; done ;;
esac
exit 0
EOF
cat >"$tmp/vm-env.sh" <<'EOF'
#!/usr/bin/env bash
echo "$* $(cut -d' ' -f1,2 "$INFRA_CONFIG_DIR/arm-1-ci-ed25519.pub")" >>"$LOG/vm-env.args"
EOF
# A stub cloudflared on PATH, so the tunnel check runs everywhere (the branch without
# cloudflared only prints a note).
printf '#!/usr/bin/env bash\nexit 0\n' >"$tmp/bin/cloudflared"
chmod +x "$tmp/bin/"* "$tmp/run.sh" "$tmp/vm-env.sh"

printf 'export TF_VAR_github_repository=owner/repo\n' >"$tmp/conf/bootstrap.vars"
cat >"$tmp/conf/arm-1.vars" <<'EOF'
export TF_VAR_ssh_hostname=var-ssh TF_VAR_kube_hostname=var-kube ARM1_SSH=user@vm.example.org
EOF
printf 'y\n' >"$tmp/yes"
printf 'n\n' >"$tmp/no"
printf 'y\ny\n' >"$tmp/yes2"

export PATH="$tmp/bin:$PATH" INFRA_CONFIG_DIR="$tmp/conf" LOG="$log" XDG_RUNTIME_DIR="$runtime"
export ARM1_RUN_SH="$tmp/run.sh" ARM1_VM_ENV_SH="$tmp/vm-env.sh" FAKE_LOGIN=owner
export FAKE_HOST_PUB="$tmp/hostkey.pub"
failures=0
fail() { echo "FAIL $*"; failures=$((failures + 1)); }
ok() { echo "ok   $*"; }
n=0
check() { # expected-exit name [args...]
  local want=$1 name=$2 got=0
  shift 2
  n=$((n + 1))
  mkdir "$tmp/old.$n" && mv "$log" "$tmp/old.$n/" && mkdir "$log"
  "$here/github-env.sh" "$@" <"${STDIN:-$tmp/yes}" >"$tmp/out" 2>&1 || got=$?
  if { [[ $want == 0 ]] && [[ $got == 0 ]]; } || { [[ $want != 0 ]] && [[ $got != 0 ]]; }; then
    ok "$name: $(tail -n 1 "$tmp/out")"
  else
    fail "$name (exit $got): $(tail -n 1 "$tmp/out")"
  fi
}
no_private_key_on_disk() { # name
  grep -rlq 'PRIVATE KEY' "$tmp/conf" "$runtime" && fail "$1: a private key file is left"
  return 0
}

check 1 "no subcommand"
check 1 "unknown subcommand" pull
check 1 "push with arguments" push extra
check 1 "rotate-token with -auto-approve" rotate-token -auto-approve
FAKE_LOGIN=someone check 1 "gh logged in as someone else" push
[[ ! -e $log/value.ARM1_SSH_HOSTNAME ]] || fail "secret set although gh is not the owner"

STDIN="$tmp/no" check 1 "push, host key not confirmed" push
grep -qs '^secret set' "$log/gh.args" && fail "secret set although the host key was not confirmed"
grep -qF "$host_fp" "$tmp/out" || fail "host key fingerprint not shown"

check 0 "push" push
want='ARM1_ACCESS_CLIENT_ID ARM1_ACCESS_CLIENT_SECRET ARM1_KUBE_HOSTNAME ARM1_SSH_HOSTNAME ARM1_SSH_HOST_KEY ARM1_SSH_USER'
got=$(cd "$log" && printf '%s\n' value.* | cut -d. -f2 | LC_ALL=C sort | tr '\n' ' ')
[[ $got == "$want " ]] || fail "push set [$got], want [$want]"
grep '^secret set' "$log/gh.args" | grep -vq -- '--env production --repo owner/repo$' && fail "a secret set call lacks --env production --repo owner/repo"
# digger_workflow.yml reads exactly what push and rotate-key set.
wf=$(grep -oE 'secrets\.ARM1_[A-Z0-9_]+' "$here/../../.github/workflows/digger_workflow.yml" | cut -d. -f2 | LC_ALL=C sort -u | tr '\n' ' ')
[[ $wf == "${want/ARM1_SSH_HOST_KEY/ARM1_SSH_HOST_KEY ARM1_SSH_PRIVATE_KEY} " ]] ||
  fail "the workflow reads [$wf], push and rotate-key set [$want ARM1_SSH_PRIVATE_KEY]"
for pair in ARM1_SSH_HOSTNAME=var-ssh ARM1_KUBE_HOSTNAME=var-kube ARM1_SSH_USER=ubuntu \
  ARM1_ACCESS_CLIENT_ID=out-ci_client_id ARM1_ACCESS_CLIENT_SECRET=out-ci_client_secret; do
  [[ $(<"$log/value.${pair%%=*}") == "${pair#*=}" ]] || fail "wrong value for ${pair%%=*}"
done
if cmp -s "$log/value.ARM1_SSH_HOST_KEY" <(printf '%s' "$host_key"); then ok "host key sent without its comment"
else fail "host key sent as: $(cat "$log/value.ARM1_SSH_HOST_KEY")"; fi
grep -q 'ControlPath=none user@vm.example.org cat /etc/ssh/ssh_host_ed25519_key.pub' "$log/ssh.args" ||
  fail "host key not read over the owner's SSH session"
grep -qE 'out-|var-' "$log/gh.args" && fail "a value appeared in gh's arguments"
grep -qE 'out-ci_client_secret' "$tmp/out" && fail "a secret was printed"

echo 'export ARM1_CI_USER=ci-deploy' >>"$tmp/conf/arm-1.vars"
check 0 "push, ARM1_CI_USER=ci-deploy" push
[[ $(<"$log/value.ARM1_SSH_USER") == ci-deploy ]] || fail "ARM1_SSH_USER not taken from arm-1.vars"
sed -i '/ARM1_CI_USER/d' "$tmp/conf/arm-1.vars"

check 0 "rotate-key, first key" rotate-key
[[ -s $tmp/conf/arm-1-ci-ed25519.pub ]] || fail "public key not kept in the config directory"
pub1=$(cut -d' ' -f1,2 "$tmp/conf/arm-1-ci-ed25519.pub")
[[ $(<"$log/vm-env.args") == "ci-user $pub1" ]] || fail "vm-env.sh ci-user not run with the new public key"
grep -q 'BEGIN OPENSSH PRIVATE KEY' "$log/value.ARM1_SSH_PRIVATE_KEY" || fail "private key not sent"
[[ $(ssh-keygen -yf /dev/stdin < <(cat "$log/value.ARM1_SSH_PRIVATE_KEY"; echo) 2>/dev/null | cut -d' ' -f1,2) == "$pub1" ]] ||
  fail "private key sent does not match the public key"
grep -q 'PRIVATE KEY' "$tmp/out" "$log/gh.args" && fail "private key printed or in an argument list"
no_private_key_on_disk "rotate-key"

check 0 "rotate-key, again" rotate-key
pub2=$(cut -d' ' -f1,2 "$tmp/conf/arm-1-ci-ed25519.pub")
[[ $pub2 != "$pub1" ]] || fail "no new key pair"
olds=("$tmp/conf/arm-1-ci-ed25519.pub.old-"*)
[[ $(cut -d' ' -f1,2 "${olds[0]}") == "$pub1" ]] || fail "previous public key not kept as .old-<time>"
grep -qx 'ubuntu' "$log/tunnel.args" || fail "check did not log in as ubuntu"
[[ $(tail -n 1 "$log/tunnel.args") == *'sudo -n true'* ]] || fail "check did not run sudo -n true"
grep -qx 'TUNNEL_SERVICE_TOKEN_SECRET=out-ci_client_secret' "$log/tunnel.env" || fail "check without the service token"
cmp -s "$log/agent.key" <(printf '%s\n' "$(<"$log/value.ARM1_SSH_PRIVATE_KEY")") || fail "check did not use the new key"
no_private_key_on_disk "rotate-key with check"

STDIN="$tmp/no" check 1 "rotate-token, plan not confirmed" rotate-token
grep -q '^apply' "$log/run.args" && fail "applied although not confirmed"
plans=("$runtime"/arm-1-ci.*/rotate-token.tfplan)
[[ ! -e ${plans[0]} ]] || fail "plan file left on tmpfs after a refusal"
STDIN="$tmp/yes2" check 0 "rotate-token" rotate-token
plan_line=$(head -n 1 "$log/run.args")
[[ $plan_line == "plan -replace=cloudflare_zero_trust_access_service_token.ci -target=cloudflare_zero_trust_access_policy.ci -out=$runtime/"*/rotate-token.tfplan ]] ||
  fail "rotate-token did not plan the token and its policy to a file on tmpfs: $plan_line"
[[ $(sed -n 2p "$log/run.args") == "apply ${plan_line##*-out=}" ]] || fail "rotate-token did not apply the plan file"
[[ -e $log/value.ARM1_ACCESS_CLIENT_SECRET ]] || fail "rotate-token did not push"
[[ ! -e ${plan_line##*-out=} ]] || fail "plan file left on tmpfs"

exit "$failures"
