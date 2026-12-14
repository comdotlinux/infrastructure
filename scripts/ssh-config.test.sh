#!/usr/bin/env bash
# Offline test for ssh-config.sh: the Host blocks it prints from fake vars files, and
# what it refuses.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
failures=0
fail() { echo "FAIL $*"; failures=$((failures + 1)); }
ok() { echo "ok   $*"; }
n=0
# run <expected-exit> <name> <arm-1.vars> <micro-1.vars>; output in $tmp/out.<n>
run() {
  local want=$1 name=$2 got=0
  n=$((n + 1))
  mkdir "$tmp/c$n"
  printf '%s\n' "$3" >"$tmp/c$n/arm-1.vars"
  [[ $4 == none ]] || printf '%s\n' "$4" >"$tmp/c$n/micro-1.vars"
  INFRA_CONFIG_DIR="$tmp/c$n" "$here/ssh-config.sh" >"$tmp/out.$n" 2>&1 || got=$?
  if { [[ $want == 0 ]] && [[ $got == 0 ]]; } || { [[ $want != 0 ]] && [[ $got != 0 ]]; }; then
    ok "$name"
  else
    fail "$name (exit $got): $(tail -n 1 "$tmp/out.$n")"
  fi
}

arm='TF_VAR_owner_ssh_hostname=ssh-arm1.example.org ARM1_SSH=ubuntu@arm-1-access'
micro='TF_VAR_ssh_hostname=ssh-micro1.example.org MICRO1_SSH=ubuntu@192.0.2.10'

run 0 "prints both blocks" "$arm" "$micro"
expected='# arm-1 and micro-1 through Cloudflare tunnels and Access (docs/ssh-access.md)
Host arm-1-access
  HostName ssh-arm1.example.org
  User ubuntu
  ProxyCommand cloudflared access ssh --hostname %h

Host micro-1-access
  HostName ssh-micro1.example.org
  User ubuntu
  ProxyCommand cloudflared access ssh --hostname %h'
[[ $(cat "$tmp/out.$n") == "$expected" ]] || fail "output differs: $(cat "$tmp/out.$n")"

run 1 "refuses a missing micro-1.vars" "$arm" none
run 1 "refuses a missing hostname" 'ARM1_SSH=ubuntu@x' "$micro"
run 1 "refuses a hostname with a space" 'TF_VAR_owner_ssh_hostname="a b" ARM1_SSH=ubuntu@x' "$micro"
run 1 "refuses a hostname with a newline" "TF_VAR_owner_ssh_hostname=\$'a\\nProxyCommand x' ARM1_SSH=ubuntu@x" "$micro"
run 1 "refuses an SSH variable without user@" "$arm" 'TF_VAR_ssh_hostname=ssh-micro1.example.org MICRO1_SSH=192.0.2.10'

exit "$failures"
