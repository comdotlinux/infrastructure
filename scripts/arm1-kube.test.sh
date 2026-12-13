#!/usr/bin/env bash
# Offline test for arm1-kube.sh. cloudflared and arm1-ssh.sh are stubs: cloudflared
# logs its arguments and environment and listens on 127.0.0.1:6443 (python3), as
# `access tcp` does; arm1-ssh.sh logs its command and prints a kubeconfig. Needs port
# 6443 free on this machine.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
log="$tmp/log"
mkdir "$tmp/bin" "$log"

cat >"$tmp/bin/cloudflared" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >"$LOG/cloudflared.args"
env >"$LOG/cloudflared.env"
echo $$ >"$LOG/cloudflared.pid"
[[ -n ${FAKE_CLOUDFLARED_FAIL:-} ]] && exit 1
exec python3 -c '
import socket, time
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 6443))
s.listen()
time.sleep(60)'
EOF
cat >"$tmp/bin/arm1-ssh.sh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >"$LOG/ssh.args"
[[ -n ${FAKE_SSH_FAIL:-} ]] && { echo "ssh: connect to host kube.example.org" >&2; exit 255; }
printf '%s\n' "$FAKE_KUBECONFIG"
EOF
chmod +x "$tmp/bin/"*

good='apiVersion: v1
clusters:
- cluster:
    certificate-authority-data: fake-ca
    server: https://127.0.0.1:6443
  name: default
users:
- name: default
  user:
    client-key-data: fake-key'
export PATH="$tmp/bin:$PATH" LOG="$log"
export ARM1_KUBE_HOSTNAME=kube.example.org ARM1_SSH_PRIVATE_KEY=private-key-body
export TUNNEL_SERVICE_TOKEN_ID=token-id TUNNEL_SERVICE_TOKEN_SECRET=token-secret
export FAKE_KUBECONFIG="$good"
failures=0
fail() { echo "FAIL $*"; failures=$((failures + 1)); }
ok() { echo "ok   $*"; }
stop_listener() { [[ -f $log/cloudflared.pid ]] && { kill "$(<"$log/cloudflared.pid")" 2>/dev/null || true; }; sleep 0.2; }
n=0
check() { # expected-exit name
  local want=$1 name=$2 got=0
  n=$((n + 1))
  mkdir "$tmp/old.$n" && mv "$log" "$tmp/old.$n/" && mkdir "$log"
  export RUNNER_TEMP="$tmp/runner.$n" GITHUB_ENV="$tmp/runner.$n/env"
  mkdir "$RUNNER_TEMP" && touch "$GITHUB_ENV"
  "$here/arm1-kube.sh" >"$tmp/out" 2>&1 || got=$?
  if { [[ $want == 0 ]] && [[ $got == 0 ]]; } || { [[ $want != 0 ]] && [[ $got != 0 ]]; }; then
    ok "$name: $(tail -n 1 "$tmp/out")"
  else
    fail "$name (exit $got): $(tail -n 1 "$tmp/out")"
  fi
  grep -qE 'example\.org|fake-key|fake-ca|token-|private-key' "$tmp/out" && fail "$name: output names the host or shows a secret"
  stop_listener
}
no_env() { [[ ! -s $GITHUB_ENV ]] || fail "GITHUB_ENV written after a failure"; }

check 0 "open the API"
[[ $(<"$log/cloudflared.args") == $'access\ntcp\n--hostname\nkube.example.org\n--url\n127.0.0.1:6443' ]] ||
  fail "cloudflared args: $(tr '\n' ' ' <"$log/cloudflared.args")"
grep -qx 'TUNNEL_SERVICE_TOKEN_ID=token-id' "$log/cloudflared.env" || fail "service token id not in cloudflared's environment"
grep -qx 'TUNNEL_SERVICE_TOKEN_SECRET=token-secret' "$log/cloudflared.env" || fail "service token not in cloudflared's environment"
grep -q 'private-key-body' "$log/cloudflared.env" && fail "SSH private key in cloudflared's environment"
[[ $(<"$log/ssh.args") == 'sudo -n cat /etc/rancher/k3s/k3s.yaml' ]] || fail "ssh command: $(cat "$log/ssh.args")"
cmp -s "$RUNNER_TEMP/kubeconfig" <(printf '%s\n' "$good") || fail "kubeconfig not copied unchanged"
[[ $(stat -c %a "$RUNNER_TEMP/kubeconfig") == 600 ]] || fail "kubeconfig mode is not 600"
[[ $(<"$GITHUB_ENV") == "KUBECONFIG=$RUNNER_TEMP/kubeconfig"$'\n'"KUBE_CONFIG_PATH=$RUNNER_TEMP/kubeconfig" ]] ||
  fail "GITHUB_ENV: $(cat "$GITHUB_ENV")"

FAKE_KUBECONFIG="${good/server: https:\/\/127.0.0.1:6443/server: https:\/\/10.0.0.5:6443}" check 1 "server not the local listener"
no_env
FAKE_KUBECONFIG="${good/certificate-authority-data: fake-ca/insecure-skip-tls-verify: true}" check 1 "no CA, verification off"
no_env
FAKE_KUBECONFIG="$good"$'\n    insecure-skip-tls-verify: true' check 1 "verification off"
no_env
FAKE_KUBECONFIG="$good"$'\n    server: https://127.0.0.1:6443' check 1 "two servers"
no_env
FAKE_SSH_FAIL=1 check 1 "SSH fails"
no_env
FAKE_CLOUDFLARED_FAIL=1 check 1 "cloudflared stops"
[[ ! -e $log/ssh.args ]] || fail "ssh ran without the tunnel"
ARM1_KUBE_HOSTNAME='' check 1 "hostname missing"
[[ ! -e $log/cloudflared.args ]] || fail "cloudflared started without a hostname"

# Something already listens on the port: cloudflared would fail to bind, and the
# wait would take the other listener for the tunnel.
"$tmp/bin/cloudflared" >/dev/null 2>&1 &
other=$!
sleep 1
check 1 "port in use"
[[ ! -e $log/ssh.args ]] || fail "ssh ran although the port was taken"
kill "$other"

exit "$failures"
