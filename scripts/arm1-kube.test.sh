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
listen='
import socket, time
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 6443))
s.listen()
time.sleep(60)'
# Another process takes the port and cloudflared exits once it listens.
if [[ -n ${FAKE_OTHER_LISTENER:-} ]]; then
  python3 -c "$listen" </dev/null >/dev/null 2>&1 &
  echo $! >"$LOG/other.pid"
  until (exec 3<>/dev/tcp/127.0.0.1/6443) 2>/dev/null; do sleep 0.05; done
  exit 0
fi
exec python3 -c "$listen"
EOF
cat >"$tmp/bin/arm1-ssh.sh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >"$LOG/ssh.args"
[[ -n ${FAKE_SSH_FAIL:-} ]] && { echo "ssh: connect to host kube.example.org" >&2; exit 255; }
printf '%s\n' "$FAKE_KUBECONFIG"
EOF
chmod +x "$tmp/bin/"*

# The shape k3s writes.
good='apiVersion: v1
clusters:
- cluster:
    certificate-authority-data: Q0E=
    server: https://127.0.0.1:6443
  name: default
contexts:
- context:
    cluster: default
    user: default
  name: default
current-context: default
kind: Config
users:
- name: default
  user:
    client-certificate-data: Q0VSVA==
    client-key-data: S0VZ'
export PATH="$tmp/bin:$PATH" LOG="$log"
export ARM1_KUBE_HOSTNAME=kube.example.org ARM1_SSH_PRIVATE_KEY=private-key-body
export TUNNEL_SERVICE_TOKEN_ID=token-id TUNNEL_SERVICE_TOKEN_SECRET=token-secret
export FAKE_KUBECONFIG="$good"
failures=0
fail() { echo "FAIL $*"; failures=$((failures + 1)); }
ok() { echo "ok   $*"; }
stop_listener() {
  local f
  for f in "$log/cloudflared.pid" "$log/other.pid"; do
    [[ -f $f ]] && { kill "$(<"$f")" 2>/dev/null || true; }
  done
  sleep 0.2
}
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
  grep -qE 'example\.org|S0VZ|Q0VSVA|token-|private-key' "$tmp/out" && fail "$name: output names the host or shows a secret"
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
[[ $(stat -c %a "$RUNNER_TEMP/arm1-kube.log") == 600 ]] || fail "log mode is not 600"
[[ $(<"$GITHUB_ENV") == "KUBECONFIG=$RUNNER_TEMP/kubeconfig"$'\n'"KUBE_CONFIG_PATH=$RUNNER_TEMP/kubeconfig" ]] ||
  fail "GITHUB_ENV: $(cat "$GITHUB_ENV")"

FAKE_KUBECONFIG="${good/server: https:\/\/127.0.0.1:6443/server: https:\/\/10.0.0.5:6443}" check 1 "server not the local listener"
no_env
FAKE_KUBECONFIG="${good/certificate-authority-data: Q0E=/insecure-skip-tls-verify: true}" check 1 "no CA, verification off"
no_env
FAKE_KUBECONFIG="$good"$'\n    insecure-skip-tls-verify: true' check 1 "verification off"
no_env
FAKE_KUBECONFIG="$good"$'\n    server: https://127.0.0.1:6443' check 1 "two servers"
no_env
FAKE_KUBECONFIG="${good/    certificate-authority-data: Q0E=$'\n'/}" check 1 "CA line removed"
no_env
FAKE_KUBECONFIG="$good"$'\n    exec:\n      command: /bin/sh\n      apiVersion: client.authentication.k8s.io/v1' check 1 "exec block"
no_env
FAKE_KUBECONFIG="$good"$'\n    "exec":\n      command: /bin/sh' check 1 "quoted exec key"
no_env
FAKE_KUBECONFIG="$good"$'\n- {name: other, user: {exec: {command: /bin/sh}}}' check 1 "flow-style user"
no_env
FAKE_KUBECONFIG="${good/    server: https:\/\/127.0.0.1:6443/    server: https:\/\/127.0.0.1:6443$'\n'    proxy-url: http:\/\/10.0.0.5:3128}" check 1 "proxy-url"
no_env
FAKE_KUBECONFIG="$good"$'\n    token: fake-token' check 1 "token"
no_env
FAKE_KUBECONFIG="$good"$'\n- name: other\n  user: {exec: {command: /bin/sh}}' check 1 "flow-style value of an allowed key"
no_env
FAKE_KUBECONFIG="$good"$'\n    users' check 1 "line without a key"
no_env

# From a review: each parses for client-go, but it then uses no CA or no server.
ca_in_unused_cluster='apiVersion: v1
clusters:
- cluster:
    server: https://127.0.0.1:6443
  name: used
- cluster:
    certificate-authority-data: Q0E=
  name: unused
contexts:
- context:
    cluster: used
    user: default
  name: default
current-context: default
kind: Config
users:
- name: default
  user:
    client-certificate-data: Q0VSVA==
    client-key-data: S0VZ'
FAKE_KUBECONFIG="$ca_in_unused_cluster" check 1 "CA in an unused cluster"
no_env
FAKE_KUBECONFIG="${good/  name: default$'\n'contexts:/  name: default$'\n'  cluster:$'\n'    certificate-authority-data: Q0E=$'\n'contexts:}" check 1 "duplicate cluster key, server lost"
no_env
server_under_user="${good/    server: https:\/\/127.0.0.1:6443/    server:}"
FAKE_KUBECONFIG="${server_under_user/    client-certificate-data: Q0VSVA==/    server: https:\/\/127.0.0.1:6443}" check 1 "server moved under user"
no_env
ca_in_user="${good/    certificate-authority-data: Q0E=$'\n'/}"
FAKE_KUBECONFIG="$ca_in_user"$'\n    certificate-authority-data: Q0E=' check 1 "CA moved under user"
no_env
FAKE_KUBECONFIG="${good/certificate-authority-data: Q0E=/certificate-authority-data:}" check 1 "CA value empty"
no_env
FAKE_KUBECONFIG="${good/kind: Config/kind: Config$'\n'preferences: \{\}}" check 1 "preferences line, which k3s does not write"
no_env
FAKE_KUBECONFIG="${good/current-context: default/current-context: {default: x\}}" check 1 "flow value in the layout"
no_env
FAKE_KUBECONFIG="${good/client-key-data: S0VZ/client-key-data: S0VZ$'\r'    exec:}" check 1 "carriage return inside a value"
no_env
FAKE_KUBECONFIG="${good/client-key-data: S0VZ/client-key-data: S0VZ$'\xc2\x85'    exec:}" check 1 "NEL inside a value"
no_env
FAKE_SSH_FAIL=1 check 1 "SSH fails"
no_env
FAKE_CLOUDFLARED_FAIL=1 check 1 "cloudflared stops"
[[ ! -e $log/ssh.args ]] || fail "ssh ran without the tunnel"
ARM1_KUBE_HOSTNAME='' check 1 "hostname missing"
[[ ! -e $log/cloudflared.args ]] || fail "cloudflared started without a hostname"

FAKE_OTHER_LISTENER=1 check 1 "listener not cloudflared's"
[[ ! -e $log/ssh.args ]] || fail "ssh ran through another process's listener"

# Something already listens on the port: cloudflared would fail to bind, and the
# wait would take the other listener for the tunnel.
"$tmp/bin/cloudflared" >/dev/null 2>&1 &
other=$!
sleep 1
check 1 "port in use"
[[ ! -e $log/ssh.args ]] || fail "ssh ran although the port was taken"
kill "$other"

exit "$failures"
