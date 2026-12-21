#!/usr/bin/env bash
# Offline test for arm1-kubeconfig.sh. ssh is a stub: it logs its arguments, answers
# `sudo -n cat /etc/rancher/k3s/k3s.yaml` from FAKE_K3S_YAML, and returns at once for
# the tunnel (-N). ss is a stub: port 6443 is in use when FAKE_PORT_BUSY is set.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
mkdir -p "$tmp/bin" "$tmp/conf"
echo 'export ARM1_SSH=owner@arm-1.example.org' >"$tmp/conf/arm-1.vars"

cat >"$tmp/bin/ssh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$LOG"
case "$*" in
  *" -N -L 127.0.0.1:6443:127.0.0.1:6443 owner@arm-1.example.org") exit 0 ;;
  *" owner@arm-1.example.org sudo -n cat /etc/rancher/k3s/k3s.yaml")
    [[ -z ${FAKE_SSH_FAIL:-} ]] || exit 255
    printf '%s' "$FAKE_K3S_YAML" ;;
  *) echo "ssh stub: unexpected $*" >&2; exit 1 ;;
esac
EOF
cat >"$tmp/bin/ss" <<'EOF'
#!/usr/bin/env bash
[[ "$*" == "-Hltn sport = :6443" ]] || { echo "ss stub: unexpected $*" >&2; exit 1; }
[[ -z ${FAKE_PORT_BUSY:-} ]] || echo "LISTEN 0 128 127.0.0.1:6443 0.0.0.0:*"
EOF
chmod +x "$tmp/bin/ssh" "$tmp/bin/ss"

good=$'apiVersion: v1\nclusters:\n- cluster:\n    certificate-authority-data: QUJD\n    server: https://127.0.0.1:6443\n  name: default\n'
export PATH="$tmp/bin:$PATH" INFRA_CONFIG_DIR="$tmp/conf" FAKE_K3S_YAML="$good"
failures=0
fail() { echo "FAIL $*"; failures=$((failures + 1)); }
ok() { echo "ok   $*"; }
n=0
run() { # expected-exit name args...: runs the script with a fresh kubeconfig path and log
  local want=$1 name=$2 got=0
  shift 2
  n=$((n + 1))
  export ARM1_KUBECONFIG="$tmp/case$n/kube/arm-1.yaml" LOG="$tmp/log$n"
  : >"$LOG"
  [[ -z ${PRESEED:-} ]] || { mkdir -p "$tmp/case$n/kube" && echo "$PRESEED" >"$ARM1_KUBECONFIG"; }
  out=$("$here/arm1-kubeconfig.sh" "$@" 2>&1) || got=$?
  if [[ $got == "$want" ]]; then ok "$name (exit $got)"; else fail "$name: exit $got, want $want"; echo "$out"; fi
}
tunnel() { grep -q -- '-N -L 127.0.0.1:6443:127.0.0.1:6443' "$LOG"; }
fetched() { grep -q 'k3s.yaml' "$LOG"; }

# --- tunnel ---
run 0 "tunnel: missing kubeconfig is fetched, then the tunnel opens" tunnel
cmp -s "$ARM1_KUBECONFIG" <(printf %s "$good") || fail "fetched file differs from k3s.yaml"
[[ $(stat -c %a "$ARM1_KUBECONFIG") == 600 ]] || fail "kubeconfig mode is not 600"
[[ $(stat -c %a "$(dirname "$ARM1_KUBECONFIG")") == 700 ]] || fail "new directory mode is not 700"
tunnel || fail "no tunnel after fetch"
grep -q -- '-o ServerAliveInterval=30' "$LOG" || fail "tunnel without ServerAliveInterval"
! grep -q QUJD <<<"$out" || fail "output shows kubeconfig content"

PRESEED=existing run 0 "tunnel: existing kubeconfig is kept" tunnel
[[ $(cat "$ARM1_KUBECONFIG") == existing ]] || fail "existing kubeconfig was overwritten"
! fetched || fail "fetched although the kubeconfig exists"
tunnel || fail "no tunnel with an existing kubeconfig"

PRESEED=existing FAKE_PORT_BUSY=1 run 0 "tunnel: busy port, says so, no second tunnel" tunnel
grep -q 'already in use' <<<"$out" || fail "busy port not reported"
! tunnel || fail "tunnel started although port 6443 is in use"

FAKE_K3S_YAML=$'    server: https://evil.example.org:6443\n' run 1 "tunnel: refuses another server" tunnel
[[ ! -e $ARM1_KUBECONFIG ]] || fail "wrote a kubeconfig with another server"
! tunnel || fail "tunnel opened after a refused kubeconfig"

FAKE_SSH_FAIL=1 run 1 "tunnel: ssh failure writes nothing" tunnel
[[ ! -e $ARM1_KUBECONFIG ]] || fail "wrote a kubeconfig although ssh failed"
! tunnel || fail "tunnel opened after ssh failed"

# --- fetch ---
PRESEED=old run 0 "fetch: replaces an existing kubeconfig" fetch
cmp -s "$ARM1_KUBECONFIG" <(printf %s "$good") || fail "fetch did not replace the old file"
! tunnel || fail "fetch opened a tunnel"

PRESEED=old FAKE_SSH_FAIL=1 run 1 "fetch: ssh failure keeps the old file" fetch
[[ $(cat "$ARM1_KUBECONFIG") == old ]] || fail "failed fetch changed the old file"

PRESEED=old FAKE_K3S_YAML='garbage' run 1 "fetch: bad content keeps the old file" fetch
[[ $(cat "$ARM1_KUBECONFIG") == old ]] || fail "refused fetch changed the old file"

# --- usage ---
run 1 "no subcommand"
run 1 "unknown subcommand" open
INFRA_CONFIG_DIR="$tmp/none" run 1 "missing arm-1.vars" tunnel

((failures == 0)) || { echo "$failures failure(s)"; exit 1; }
echo "all passed"
