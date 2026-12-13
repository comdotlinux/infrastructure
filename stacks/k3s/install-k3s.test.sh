#!/usr/bin/env bash
# Offline test for install-k3s.sh. iptables, curl, uname and sleep are stubs; iptables
# works on a file in `iptables -S` form, curl serves a fake k3s binary and installer.
# Every case runs in a fresh ROOT with sample firewall files. One more case runs the
# script against real iptables in a private network namespace, where unprivileged
# user namespaces are allowed (skipped otherwise).
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
mkdir "$tmp/bin" "$tmp/fix"

cat >"$tmp/bin/iptables" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$LOG/iptables.args"
op=$1 chain=$2
shift 2
case $op in
  -S) grep -E "^-[PA] $chain( |$)" "$RUNNING" ;;
  -C) grep -qxF -- "-A $chain $*" "$RUNNING" ;;
  -I) pos=$1; shift
      awk -v c="-A $chain " -v p="$pos" -v r="-A $chain $*" \
        'index($0, c) == 1 && ++n == p { print r } { print }' "$RUNNING" >"$RUNNING.new"
      mv "$RUNNING.new" "$RUNNING" ;;
  *) exit 2 ;;
esac
EOF
cat >"$tmp/bin/curl" <<'EOF'
#!/usr/bin/env bash
while [[ $# -gt 1 ]]; do [[ $1 == -o ]] && out=$2; shift; done
echo "$1" >>"$LOG/curl.urls"
case $1 in
  */k3s-arm64) cp "$FAKE_K3S" "$out" ;;
  */install.sh) cp "$FAKE_INSTALLER" "$out" ;;
  *) exit 22 ;;
esac
[[ -z ${FAKE_CURL_FAIL:-} ]] || exit 22
EOF
printf '#!/usr/bin/env bash\necho aarch64\n' >"$tmp/bin/uname"
printf '#!/usr/bin/env bash\nexit 0\n' >"$tmp/bin/sleep"
chmod +x "$tmp/bin/"*

# Fake k3s: logs its arguments and answers the script's kubectl queries. FAKE_NODE
# (default "$K3S_VERSION True"), FAKE_TRAEFIK (Service type, default ClusterIP, "none":
# no such service), FAKE_TRAEFIK_LB (number of first queries that see LoadBalancer)
# and FAKE_SVC_TYPES (kube-system Service types) change the answers.
cat >"$tmp/fix/k3s" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$LOG/k3s.args"
case "$*" in
  "kubectl --request-timeout=10s get nodes "*) echo "${FAKE_NODE-$K3S_VERSION True}" ;;
  "kubectl --request-timeout=10s -n kube-system get service traefik "*)
    echo x >>"$LOG/traefik.queries"
    if [[ $(wc -l <"$LOG/traefik.queries") -le ${FAKE_TRAEFIK_LB:-0} ]]; then printf LoadBalancer; exit 0; fi
    [[ ${FAKE_TRAEFIK:-} != none ]] || exit 1
    printf '%s' "${FAKE_TRAEFIK:-ClusterIP}" ;;
  "kubectl --request-timeout=10s -n kube-system get services "*) printf '%s\n' ${FAKE_SVC_TYPES:-ClusterIP ClusterIP} ;;
  *) exit 2 ;;
esac
EOF
{ cat "$tmp/fix/k3s"; echo '# next release'; } >"$tmp/fix/k3s-next"
cat >"$tmp/fix/install.sh" <<'EOF'
#!/bin/sh
env | grep '^INSTALL_K3S_' | sort >"$LOG/installer.env"
test -x "$INSTALL_K3S_BIN_DIR/k3s"
EOF
chmod +x "$tmp/fix/"*

# Running rules as `iptables -S` prints them: Docker's jumps in FORWARD.
cat >"$tmp/fix/running" <<'EOF'
-P INPUT ACCEPT
-P FORWARD ACCEPT
-P OUTPUT ACCEPT
-N DOCKER-FORWARD
-N DOCKER-USER
-A INPUT -m state --state RELATED,ESTABLISHED -j ACCEPT
-A INPUT -p icmp -j ACCEPT
-A INPUT -i lo -j ACCEPT
-A INPUT -p tcp -m state --state NEW -m tcp --dport 22 -j ACCEPT
-A INPUT -j REJECT --reject-with icmp-host-prohibited
-A FORWARD -j DOCKER-USER
-A FORWARD -j DOCKER-FORWARD
-A FORWARD -j REJECT --reject-with icmp-host-prohibited
-A DOCKER-USER -j RETURN
EOF
cat >"$tmp/fix/running.want" <<'EOF'
-P INPUT ACCEPT
-P FORWARD ACCEPT
-P OUTPUT ACCEPT
-N DOCKER-FORWARD
-N DOCKER-USER
-A INPUT -m state --state RELATED,ESTABLISHED -j ACCEPT
-A INPUT -p icmp -j ACCEPT
-A INPUT -i lo -j ACCEPT
-A INPUT -p tcp -m state --state NEW -m tcp --dport 22 -j ACCEPT
-A INPUT -s 10.42.0.0/16 -i cni0 -j ACCEPT
-A INPUT -j REJECT --reject-with icmp-host-prohibited
-A FORWARD -j DOCKER-USER
-A FORWARD -j DOCKER-FORWARD
-A FORWARD -s 10.42.0.0/16 -i cni0 -j ACCEPT
-A FORWARD -d 10.42.0.0/16 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
-A FORWARD -j REJECT --reject-with icmp-host-prohibited
-A DOCKER-USER -j RETURN
EOF
# The saved rules: no Docker chains, as in /etc/iptables/rules.v4.
cat >"$tmp/fix/rules.v4" <<'EOF'
*filter
:INPUT ACCEPT [0:0]
:FORWARD ACCEPT [0:0]
:OUTPUT ACCEPT [0:0]
:InstanceServices - [0:0]
-A INPUT -m state --state RELATED,ESTABLISHED -j ACCEPT
-A INPUT -p icmp -j ACCEPT
-A INPUT -i lo -j ACCEPT
-A INPUT -p tcp -m state --state NEW -m tcp --dport 22 -j ACCEPT
-A INPUT -j REJECT --reject-with icmp-host-prohibited
-A FORWARD -j REJECT --reject-with icmp-host-prohibited
-A OUTPUT -d 169.254.0.0/16 -j InstanceServices
COMMIT
EOF
cat >"$tmp/fix/rules.v4.want" <<'EOF'
*filter
:INPUT ACCEPT [0:0]
:FORWARD ACCEPT [0:0]
:OUTPUT ACCEPT [0:0]
:InstanceServices - [0:0]
-A INPUT -m state --state RELATED,ESTABLISHED -j ACCEPT
-A INPUT -p icmp -j ACCEPT
-A INPUT -i lo -j ACCEPT
-A INPUT -p tcp -m state --state NEW -m tcp --dport 22 -j ACCEPT
-A INPUT -s 10.42.0.0/16 -i cni0 -j ACCEPT
-A INPUT -j REJECT --reject-with icmp-host-prohibited
-A FORWARD -s 10.42.0.0/16 -i cni0 -j ACCEPT
-A FORWARD -d 10.42.0.0/16 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
-A FORWARD -j REJECT --reject-with icmp-host-prohibited
-A OUTPUT -d 169.254.0.0/16 -j InstanceServices
COMMIT
EOF

sum() { sha256sum "$1" | cut -d' ' -f1; }
export PATH="$tmp/bin:$PATH" FAKE_K3S="$tmp/fix/k3s" FAKE_INSTALLER="$tmp/fix/install.sh"
export K3S_VERSION=v1.37.3+k3s1 K3S_SHA256 INSTALLER_SHA256 KUBE_HOSTNAME=kube.example.org
K3S_SHA256=$(sum "$tmp/fix/k3s")
INSTALLER_SHA256=$(sum "$tmp/fix/install.sh")
failures=0
fail() { echo "FAIL $*"; failures=$((failures + 1)); }
ok() { echo "ok   $*"; }
n=0

fresh() { # running-rules rules.v4: a new ROOT with these firewall files
  n=$((n + 1))
  root="$tmp/root.$n"
  mkdir -p "$root/etc/iptables" "$root/usr/local/bin" "$root/var/log"
  cp "$1" "$root/running"
  cp "$2" "$root/etc/iptables/rules.v4"
}
run() { # expected-exit name: runs install-k3s.sh in the current ROOT
  local want=$1 name=$2 got=0
  [[ ! -d $root/log ]] || mv "$root/log" "$root/log.$((++runs))"
  mkdir "$root/log"
  ROOT=$root RUNNING=$root/running LOG=$root/log bash "$here/install-k3s.sh" >"$root/out" 2>&1 || got=$?
  if { [[ $want == 0 ]] && [[ $got == 0 ]]; } || { [[ $want != 0 ]] && [[ $got != 0 ]]; }; then
    ok "$name: $(tail -n 1 "$root/out")"
  else
    fail "$name (exit $got): $(tail -n 1 "$root/out")"
  fi
}
same() { cmp -s "$1" "$2" || fail "$3: $(diff "$2" "$1" | head -n 5 | tr '\n' ' ')"; }
backups() { find "$root/etc/iptables" -name 'rules.v4.bak-*' | wc -l; }
runs=0

fresh "$tmp/fix/running" "$tmp/fix/rules.v4"
run 0 "first install"
same "$root/running" "$tmp/fix/running.want" "running rules"
same "$root/etc/iptables/rules.v4" "$tmp/fix/rules.v4.want" "rules.v4"
[[ $(backups) == 1 ]] || fail "no single backup of rules.v4"
same "$(find "$root/etc/iptables" -name 'rules.v4.bak-*')" "$tmp/fix/rules.v4" "backup is the old file"
[[ $(grep -c '^-I' "$root/log/iptables.args") == 3 ]] || fail "not three inserts"
same "$root/usr/local/bin/k3s" "$tmp/fix/k3s" "k3s binary"
cfg="$root/etc/rancher/k3s/config.yaml"
for line in '  - "kube.example.org"' '  - "127.0.0.1"' 'write-kubeconfig-mode: "0600"' \
  'secrets-encryption: true' '  - servicelb'; do
  grep -qxF -- "$line" "$cfg" || fail "config.yaml lacks: $line"
done
[[ $(stat -c %a "$cfg") == 600 ]] || fail "config.yaml mode $(stat -c %a "$cfg")"
grep -qx '        type: ClusterIP' "$root/var/lib/rancher/k3s/server/manifests/traefik-config.yaml" ||
  fail "Traefik not set to ClusterIP"
grep -qx 'https://github.com/k3s-io/k3s/releases/download/v1.37.3%2Bk3s1/k3s-arm64' "$root/log/curl.urls" ||
  fail "binary URL: $(head -n 1 "$root/log/curl.urls")"
grep -qx 'https://raw.githubusercontent.com/k3s-io/k3s/v1.37.3%2Bk3s1/install.sh' "$root/log/curl.urls" ||
  fail "installer URL: $(tail -n 1 "$root/log/curl.urls")"
for e in INSTALL_K3S_SKIP_DOWNLOAD=true INSTALL_K3S_FORCE_RESTART=true "INSTALL_K3S_BIN_DIR=$root/usr/local/bin"; do
  grep -qxF "$e" "$root/log/installer.env" || fail "installer without $e"
done
grep -q 'kubeletVersion' "$root/log/k3s.args" || fail "node version not awaited"
grep '^kubectl' "$root/log/k3s.args" | grep -vq -- '^kubectl --request-timeout=10s ' && fail "a kubectl call without --request-timeout=10s"
grep -q 'kube.example.org' "$root/out" "$root/var/log/k3s-install.log" && fail "host name printed"
grep -q 'Traefik is ClusterIP' "$root/var/log/k3s-install.log" || fail "no log on the VM"
grep -vqE '^(install-k3s|firewall): ' "$root/out" && fail "a line without a fixed prefix: $(grep -vE '^(install-k3s|firewall): ' "$root/out" | head -n 1)"

run 0 "second run, same version"
same "$root/running" "$tmp/fix/running.want" "running rules after a re-run"
same "$root/etc/iptables/rules.v4" "$tmp/fix/rules.v4.want" "rules.v4 after a re-run"
grep -q '^-I' "$root/log/iptables.args" && fail "re-run inserted a rule"
[[ $(backups) == 1 ]] || fail "re-run made another backup"
grep -q 'k3s-arm64' "$root/log/curl.urls" && fail "re-run downloaded the binary again"
[[ -s $root/log/installer.env ]] || fail "re-run did not run the installer"

FAKE_K3S="$tmp/fix/k3s-next" K3S_VERSION=v1.37.4+k3s1 K3S_SHA256=$(sum "$tmp/fix/k3s-next") \
  run 0 "upgrade to a new version"
same "$root/usr/local/bin/k3s" "$tmp/fix/k3s-next" "binary after the upgrade"
grep -q 'v1.37.4%2Bk3s1/k3s-arm64' "$root/log/curl.urls" || fail "new version not downloaded"

fresh "$tmp/fix/running.want" "$tmp/fix/rules.v4.want"
run 0 "rules already present"
same "$root/running" "$tmp/fix/running.want" "running rules unchanged"
same "$root/etc/iptables/rules.v4" "$tmp/fix/rules.v4.want" "rules.v4 unchanged"
[[ $(backups) == 0 ]] || fail "backup made although nothing changed"

for chain in INPUT FORWARD; do
  grep -vxF -- "-A $chain -j REJECT --reject-with icmp-host-prohibited" "$tmp/fix/running" >"$tmp/fix/running.no-$chain"
  fresh "$tmp/fix/running.no-$chain" "$tmp/fix/rules.v4"
  run 1 "running $chain without REJECT"
  same "$root/running" "$tmp/fix/running.no-$chain" "running rules changed"
  same "$root/etc/iptables/rules.v4" "$tmp/fix/rules.v4" "rules.v4 changed"
  [[ ! -e $root/usr/local/bin/k3s ]] || fail "k3s installed although the firewall check failed"

  grep -vxF -- "-A $chain -j REJECT --reject-with icmp-host-prohibited" "$tmp/fix/rules.v4" >"$tmp/fix/rules.v4.no-$chain"
  fresh "$tmp/fix/running" "$tmp/fix/rules.v4.no-$chain"
  run 1 "rules.v4 $chain without REJECT"
  same "$root/running" "$tmp/fix/running" "running rules changed"
  same "$root/etc/iptables/rules.v4" "$tmp/fix/rules.v4.no-$chain" "rules.v4 changed"
  [[ $(backups) == 0 ]] || fail "backup made although the check failed"
done

# A bad sum of either download changes nothing: no firewall change, no config, no binary.
nothing_changed() { # name
  same "$root/running" "$tmp/fix/running" "$1: running rules changed"
  same "$root/etc/iptables/rules.v4" "$tmp/fix/rules.v4" "$1: rules.v4 changed"
  [[ ! -e $root/usr/local/bin/k3s && ! -e $root/etc/rancher ]] || fail "$1: k3s binary or config written"
  [[ ! -e $root/log/installer.env ]] || fail "$1: installer ran"
}
fresh "$tmp/fix/running" "$tmp/fix/rules.v4"
K3S_SHA256=$(sum "$tmp/fix/k3s-next") run 1 "binary checksum mismatch"
nothing_changed "binary checksum mismatch"
fresh "$tmp/fix/running" "$tmp/fix/rules.v4"
INSTALLER_SHA256=$K3S_SHA256 run 1 "installer checksum mismatch"
nothing_changed "installer checksum mismatch"
grep -q 'k3s-arm64' "$root/log/curl.urls" && fail "binary downloaded although the installer was bad"

# Two REJECT lines in a running chain: nothing changed.
{ cat "$tmp/fix/running"; echo '-A INPUT -j REJECT --reject-with icmp-host-prohibited'; } >"$tmp/fix/running.two"
fresh "$tmp/fix/running.two" "$tmp/fix/rules.v4"
run 1 "running INPUT with two REJECT lines"
same "$root/running" "$tmp/fix/running.two" "running rules changed"
same "$root/etc/iptables/rules.v4" "$tmp/fix/rules.v4" "rules.v4 changed"

fresh "$tmp/fix/running" "$tmp/fix/rules.v4"
FAKE_NODE='' run 1 "node never ready"
fresh "$tmp/fix/running" "$tmp/fix/rules.v4"
FAKE_NODE='v1.37.2+k3s1 True' run 1 "node Ready at the old version"
fresh "$tmp/fix/running" "$tmp/fix/rules.v4"
FAKE_NODE="$K3S_VERSION False" run 1 "node at the version, not Ready"
fresh "$tmp/fix/running" "$tmp/fix/rules.v4"
FAKE_TRAEFIK=none run 1 "Traefik service never appears"
fresh "$tmp/fix/running" "$tmp/fix/rules.v4"
FAKE_TRAEFIK=LoadBalancer run 1 "Traefik is a LoadBalancer throughout"
fresh "$tmp/fix/running" "$tmp/fix/rules.v4"
FAKE_TRAEFIK_LB=3 run 0 "Traefik a LoadBalancer for 3 tries, then ClusterIP"
[[ $(wc -l <"$root/log/traefik.queries") == 4 ]] || fail "Traefik not queried until ClusterIP"
fresh "$tmp/fix/running" "$tmp/fix/rules.v4"
FAKE_CURL_FAIL=1 run 1 "download fails"
grep -q '^install-k3s: failed at line [0-9]' "$root/out" || fail "no line number for a failing command"
nothing_changed "download fails"
for t in NodePort LoadBalancer; do
  fresh "$tmp/fix/running" "$tmp/fix/rules.v4"
  FAKE_SVC_TYPES="ClusterIP $t" run 1 "a $t service in kube-system"
done

# The firewall against real iptables in a private network namespace: the sample
# running rules are loaded, the script runs twice, the rules must equal running.want.
real=$(PATH=/usr/sbin:/sbin:/usr/bin:/bin command -v iptables || true)
if [[ -n $real ]] && unshare -rn "$real" -S >/dev/null 2>&1; then
  fresh "$tmp/fix/running" "$tmp/fix/rules.v4"
  mkdir "$root/realbin"
  ln -s "$real" "$root/realbin/iptables"
  cat >"$root/netns.sh" <<'EOF'
set -euo pipefail
while read -r op rest; do
  case $op in -P | -N | -A) eval "iptables $op $rest" ;; esac
done <"$FIX/running"
for n in 1 2; do
  mkdir "$ROOT/log.real.$n"
  ROOT=$ROOT LOG=$ROOT/log.real.$n bash "$HERE/install-k3s.sh" >"$ROOT/out.real.$n" 2>&1
  iptables -S >"$ROOT/real.$n"
done
EOF
  if PATH="$root/realbin:$PATH" ROOT=$root FIX=$tmp/fix HERE=$here unshare -rn bash "$root/netns.sh" 2>"$root/netns.err"; then
    ok "real iptables: two runs"
    same "$root/real.1" "$tmp/fix/running.want" "real iptables after the first run"
    same "$root/real.2" "$tmp/fix/running.want" "real iptables after the second run"
  else
    fail "real iptables: $(tail -n 1 "$root/netns.err") $(tail -n 1 "$root/out.real.1" 2>/dev/null)"
  fi
else
  echo "skip real iptables: no unprivileged network namespace here"
fi

for bad in K3S_VERSION=1.37.3 KUBE_HOSTNAME='a b' 'KUBE_HOSTNAME=x;id' K3S_SHA256=abc INSTALLER_SHA256=; do
  fresh "$tmp/fix/running" "$tmp/fix/rules.v4"
  export "${bad?}"
  run 1 "bad input $bad"
  [[ ! -e $root/log/iptables.args ]] || fail "firewall touched with bad input $bad"
  export K3S_VERSION=v1.37.3+k3s1 KUBE_HOSTNAME=kube.example.org
  K3S_SHA256=$(sum "$tmp/fix/k3s")
  INSTALLER_SHA256=$(sum "$tmp/fix/install.sh")
done

exit "$failures"
