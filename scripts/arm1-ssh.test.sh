#!/usr/bin/env bash
# Offline test for arm1-ssh.sh. ssh, ssh-agent, ssh-add and cloudflared are stubs that
# log their arguments, the environment ssh sees and what reaches the agent.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
log="$tmp/log"
mkdir "$tmp/bin" "$log"

cat >"$tmp/bin/ssh" <<'EOF'
#!/usr/bin/env bash
if [[ $1 == -Q ]]; then printf '%s\n' $FAKE_KEX; exit 0; fi
printf '%s\n' "$@" >"$LOG/ssh.args"
known=$(printf '%s\n' "$@" | sed -n 's/^UserKnownHostsFile=//p')
cp "$known" "$LOG/known_hosts"
env >"$LOG/ssh.env"
EOF
cat >"$tmp/bin/ssh-agent" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$LOG/agent.args"
env >>"$LOG/agent.env"
[[ $1 == -k ]] && exit 0
echo "SSH_AUTH_SOCK=$3; export SSH_AUTH_SOCK; SSH_AGENT_PID=4242; export SSH_AGENT_PID;"
EOF
cat >"$tmp/bin/ssh-add" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$LOG/ssh-add.args"
env >"$LOG/ssh-add.env"
cat >"$LOG/agent.key"
EOF
printf '#!/usr/bin/env bash\nexit 0\n' >"$tmp/bin/cloudflared"
chmod +x "$tmp/bin/"*

key=$'-----BEGIN OPENSSH PRIVATE KEY-----\nkey-body\n-----END OPENSSH PRIVATE KEY-----'
export PATH="$tmp/bin:$PATH" LOG="$log"
export ARM1_SSH_HOSTNAME=ssh-arm.example.org ARM1_SSH_USER=ubuntu ARM1_SSH_HOST_KEY='ssh-ed25519 AAAAhostkey'
export ARM1_SSH_PRIVATE_KEY="$key" TUNNEL_SERVICE_TOKEN_ID=token-id TUNNEL_SERVICE_TOKEN_SECRET=token-secret
export FAKE_KEX='curve25519-sha256 sntrup761x25519-sha512 sntrup761x25519-sha512@openssh.com mlkem768x25519-sha256'
failures=0
fail() { echo "FAIL $*"; failures=$((failures + 1)); }
ok() { echo "ok   $*"; }
n=0
check() { # expected-exit name [args...]
  local want=$1 name=$2 got=0
  shift 2
  n=$((n + 1))
  mkdir "$tmp/old.$n" && mv "$log" "$tmp/old.$n/" && mkdir "$log"
  "$here/arm1-ssh.sh" "$@" >"$tmp/out" 2>&1 || got=$?
  if { [[ $want == 0 ]] && [[ $got == 0 ]]; } || { [[ $want != 0 ]] && [[ $got != 0 ]]; }; then
    ok "$name: $(tail -n 1 "$tmp/out")"
  else
    fail "$name (exit $got): $(tail -n 1 "$tmp/out")"
  fi
}
has() { grep -qxF -- "$1" "$log/ssh.args" || fail "ssh lacks $1"; }

check 0 "run a command" sudo -n true
has '-F'
has 'none'
has 'StrictHostKeyChecking=yes'
has 'BatchMode=yes'
has 'HostKeyAlgorithms=ssh-ed25519'
has 'KexAlgorithms=mlkem768x25519-sha256,sntrup761x25519-sha512,sntrup761x25519-sha512@openssh.com'
has 'ProxyCommand=cloudflared access ssh --hostname %h'
has 'IdentityFile=none'
has 'ubuntu'
[[ $(tail -n 2 "$log/ssh.args" | head -n 1) == ssh-arm.example.org ]] || fail "host is not the tunnel hostname"
[[ $(tail -n 1 "$log/ssh.args") == 'sudo -n true' ]] || fail "remote command not passed as one string"
[[ $(<"$log/known_hosts") == 'ssh-arm.example.org ssh-ed25519 AAAAhostkey' ]] || fail "known_hosts: $(cat "$log/known_hosts")"
if cmp -s "$log/agent.key" <(printf '%s\n' "$key"); then ok "key reached the agent with its final newline"
else fail "key not given to the agent as is"; fi
grep -q 'IdentityAgent=.*/agent$' "$log/ssh.args" || fail "ssh does not use the private agent"
grep -qx 'TUNNEL_SERVICE_TOKEN_SECRET=token-secret' "$log/ssh.env" || fail "service token not in ssh's environment"
grep -qx 'TUNNEL_SERVICE_TOKEN_ID=token-id' "$log/ssh.env" || fail "service token id not in ssh's environment"
grep -q 'key-body' "$log/ssh.env" && fail "private key in ssh's environment"
grep -qE 'key-body|token-secret|token-id' "$log/agent.env" "$log/ssh-add.env" && fail "a secret in the environment of ssh-agent or ssh-add"
grep -qE 'token-secret|token-id|key-body' "$log/ssh.args" "$log/agent.args" "$log/ssh-add.args" && fail "a secret appeared in an argument list"
grep -qx -- '-k' "$log/agent.args" || fail "agent not stopped"

FAKE_KEX='curve25519-sha256 sntrup761x25519-sha512@openssh.com' check 0 "older OpenSSH" true
has 'KexAlgorithms=sntrup761x25519-sha512@openssh.com'

FAKE_KEX='curve25519-sha256' check 1 "no post-quantum key exchange" true
[[ ! -e $log/ssh.args ]] || fail "ssh ran without a post-quantum key exchange"
ARM1_SSH_HOST_KEY='ssh-rsa AAAA' check 1 "host key not Ed25519" true
TUNNEL_SERVICE_TOKEN_SECRET='' check 1 "service token secret missing" true
ARM1_SSH_USER='' check 1 "login user missing" true
check 1 "no command"

exit "$failures"
