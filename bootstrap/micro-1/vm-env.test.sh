#!/usr/bin/env bash
# Offline test for vm-env.sh prepare-app, set-app and install-policy. ssh runs the
# remote script locally (joining its arguments into one shell command, as real ssh
# does) with HOME pointing at a fake VM directory; sudo, wl-paste and wl-copy are stubs
# that log their arguments.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
log="$tmp/log"
vm="$tmp/vm/infrastructure/bootstrap/micro-1"
mkdir -p "$tmp/bin" "$tmp/conf" "$log" "$vm"

cat >"$tmp/bin/ssh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$LOG/ssh.args"
[[ $1 != -n ]] || shift
while [[ $1 == -o ]]; do shift 2; done
shift # host
cd "$FAKE_VM" && HOME=$FAKE_VM exec bash -c "$*"
EOF
cat >"$tmp/bin/sudo" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$LOG/sudo.args"
[[ $* == *psql* ]] && printf '%s' "$FAKE_ORGS"
exit 0
EOF
cat >"$tmp/bin/wl-paste" <<'EOF'
#!/usr/bin/env bash
[[ -s $FAKE_PAGE ]] || exit 1
cat "$FAKE_PAGE"
EOF
cat >"$tmp/bin/wl-copy" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$LOG/wl-copy.args"
EOF
# One line of $FAKE_STATES per call; `drop` is an SSH connection that fails.
cat >"$tmp/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$LOG/systemctl.args"
state=$(sed -n "$(grep -c . "$LOG/systemctl.args")p" <<<"$FAKE_STATES")
[[ $state != drop ]] || exit 255
echo "${state:-activating}"
EOF
printf '#!/usr/bin/env bash\n' >"$tmp/bin/sleep"
chmod +x "$tmp/bin/"*
printf 'export MICRO1_SSH=user@vm.example.org TF_VAR_digger_hostname=digger.example.org\n' \
  >"$tmp/conf/micro-1.vars"

export PATH="$tmp/bin:$PATH" INFRA_CONFIG_DIR="$tmp/conf" LOG="$log" FAKE_VM="$tmp/vm"
export FAKE_PAGE="$tmp/page" FAKE_ORGS=''
failures=0
fail() { echo "FAIL $*"; failures=$((failures + 1)); }
ok() { echo "ok   $*"; }
n=0
reset() { # fresh logs and a fresh secrets.env as vm-env.sh init writes it
  n=$((n + 1))
  mkdir "$tmp/old.$n" && mv "$log" "$tmp/old.$n/" && mkdir "$log"
  mkdir "$tmp/old.$n/vm" && mv "$vm" "$tmp/old.$n/vm/" && mkdir "$vm"
  printf '%s\n' DIGGER_HOSTNAME=digger.example.org GITHUB_ORG=owner POSTGRES_PASSWORD=pg-pass \
    GITHUB_APP_ID= GITHUB_APP_CLIENT_ID= GITHUB_APP_CLIENT_SECRET= GITHUB_APP_PRIVATE_KEY_BASE64= \
    GITHUB_WEBHOOK_SECRET=generated-secret >"$vm/secrets.env"
  chmod 600 "$vm/secrets.env"
  cp -p "$vm/secrets.env" "$tmp/before"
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
unchanged() { # name
  cmp -s "$tmp/before" "$vm/secrets.env" || fail "$1: secrets.env changed"
  [[ ! -e $log/ssh.args ]] || fail "$1: ssh was called"
}

key=$(printf -- '-----BEGIN RSA PRIVATE KEY-----\nfake-key-body\n-----END RSA PRIVATE KEY-----\n' | base64 -w0)
secrets=(Iv23liFAKECLIENT fake-client-secret-0123 "$key" fake-webhook-secret)
page() { # client-secret key webhook-secret: the result page as a browser copies it
  cat >"$FAKE_PAGE" <<EOF
Digger github setup

Github app created successfully!

Visit https://github.com/apps/digger-app-42/installations/new to install the app for your user or organization:

    gh-app-id:
    123456
    gh-app-client-id:
    Iv23liFAKECLIENT
    gh-app-client-secret:
    $1
    gh-app-key-file Base64 encoded:
    $2
    gh-webhook-secret:
    $3
EOF
}

reset
page fake-client-secret-0123 "$key" fake-webhook-secret
check 0 "set-app" set-app
want=$(sed -e 's/^GITHUB_APP_ID=$/GITHUB_APP_ID=123456/' \
  -e 's/^GITHUB_APP_CLIENT_ID=$/GITHUB_APP_CLIENT_ID=Iv23liFAKECLIENT/' \
  -e 's/^GITHUB_APP_CLIENT_SECRET=$/GITHUB_APP_CLIENT_SECRET=fake-client-secret-0123/' \
  -e "s|^GITHUB_APP_PRIVATE_KEY_BASE64=\$|GITHUB_APP_PRIVATE_KEY_BASE64=$key|" \
  -e 's/^GITHUB_WEBHOOK_SECRET=.*/GITHUB_WEBHOOK_SECRET=fake-webhook-secret/' "$tmp/before")
if [[ $(<"$vm/secrets.env") == "$want" ]]; then ok "set-app replaced the five values, kept the rest"
else fail "set-app wrote: $(cat "$vm/secrets.env")"; fi
[[ $(stat -c %a "$vm/secrets.env") == 600 ]] || fail "secrets.env is not mode 600"
backups=("$vm"/secrets.env.bak-*)
if [[ ${#backups[@]} == 1 ]] && cmp -s "$tmp/before" "${backups[0]}"; then ok "previous secrets.env kept as backup"
else fail "no single backup with the previous content"; fi
[[ $(stat -c %a "${backups[0]}") == 600 ]] || fail "backup is not mode 600"
grep -qx 'docker compose --env-file secrets.env up -d' "$log/sudo.args" || fail "backend not restarted"
[[ $(cat "$log/wl-copy.args") == --clear ]] || fail "clipboard not cleared"
for s in "${secrets[@]}"; do
  grep -qF -- "$s" "$log/ssh.args" "$log/sudo.args" "$log/wl-copy.args" && fail "a secret appeared in an argument list"
  grep -qF -- "$s" "$tmp/out" && fail "a secret was printed"
done
grep -qF "gh variable set DIGGER_APP_BOT --body 'digger-app-42[bot]'" "$tmp/out" || fail "no DIGGER_APP_BOT hint"
grep -q '123456' "$tmp/out" || fail "App id not printed"

reset
page fake-client-secret-0123 "$key" fake-webhook-secret
tr '\n' '\t' <"$FAKE_PAGE" >"$tmp/oneline" && mv "$tmp/oneline" "$FAKE_PAGE"
check 0 "set-app, page copied as one line with tabs" set-app
grep -qx 'GITHUB_WEBHOOK_SECRET=fake-webhook-secret' "$vm/secrets.env" || fail "one-line page not parsed"

reset
page fake-client-secret-0123 "$key" ''
check 1 "set-app, webhook secret missing" set-app
unchanged "webhook secret missing"
[[ $(cat "$log/wl-copy.args") == --clear ]] || fail "clipboard not cleared after a refusal"

reset
page '' "$key" fake-webhook-secret
check 1 "set-app, client secret empty" set-app
unchanged "client secret empty"

reset
page fake-client-secret-0123 "$key" fake-webhook-secret
grep -v 'gh-app-id:' "$FAKE_PAGE" >"$tmp/nolabel" && mv "$tmp/nolabel" "$FAKE_PAGE"
check 1 "set-app, label missing" set-app
unchanged "label missing"

reset
page fake-client-secret-0123 "${key:0:20}" fake-webhook-secret
check 1 "set-app, truncated key" set-app
unchanged "truncated key"

reset
: >"$FAKE_PAGE"
check 1 "set-app, empty clipboard" set-app
unchanged "empty clipboard"

reset
check 0 "prepare-app" prepare-app
grep -qx 'GITHUB_ORG=' "$vm/secrets.env" || fail "GITHUB_ORG not cleared"
[[ $(grep -c . "$vm/secrets.env") == "$(grep -c . "$tmp/before")" ]] || fail "prepare-app changed the line count"
grep -qx 'docker compose --env-file secrets.env up -d' "$log/sudo.args" || fail "backend not restarted"

reset
{ grep -v '^DIGGER_HOSTNAME=' "$vm/secrets.env"; echo 'DIGGER_HOSTNAME=old.example.org'; } >"$tmp/before"
cp "$tmp/before" "$vm/secrets.env"
check 0 "set-hostname" set-hostname
grep -qx 'DIGGER_HOSTNAME=digger.example.org' "$vm/secrets.env" || fail "hostname not set"
[[ $(grep -c . "$vm/secrets.env") == "$(grep -c . "$tmp/before")" ]] || fail "set-hostname changed the line count"

reset
FAKE_ORGS='dggr-def-0123abcd' check 0 "install-policy" install-policy
grep -qx './install-policy.sh dggr-def-0123abcd' "$log/sudo.args" || fail "install-policy.sh not run for the organisation"
reset
FAKE_ORGS='' check 1 "install-policy, no organisation" install-policy
reset
FAKE_ORGS=$'dggr-def-0123abcd\ndggr-def-89abcdef' check 1 "install-policy, two organisations" install-policy
# $tmp/old.$n/log holds the run without an organisation.
grep -q install-policy.sh "$tmp/old.$n/log/sudo.args" "$log/sudo.args" &&
  fail "install-policy.sh run without exactly one organisation"

# deploy: vm-env.sh runs from a scratch clone whose origin is a local bare repository.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.org
export GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.org
git init -q --bare -b main "$tmp/origin.git"
git clone -q "$tmp/origin.git" "$tmp/repo" 2>/dev/null
src="$tmp/repo/bootstrap/micro-1"
mkdir -p "$src"
cp -p "$here"/{vm-env.sh,compose.yml,install-policy.sh,access-policy.rego,setup.sh} "$src/"
git -C "$tmp/repo" add -A && git -C "$tmp/repo" commit -qm init && git -C "$tmp/repo" push -q origin main
deploy() { # expected-exit name
  local want=$1 name=$2 got=0
  "$src/vm-env.sh" deploy >"$tmp/out" 2>&1 || got=$?
  if [[ $want == "$got" ]]; then ok "$name: $(tail -n 1 "$tmp/out")"
  else fail "$name (exit $got): $(cat "$tmp/out")"; fi
}

# What deploy must run on the VM, word for word; $0 is the directory.
# shellcheck disable=SC2016 # the remote shell expands it
deploy_remote='set -euo pipefail; mkdir -p "$HOME/$0"; cd "$HOME/$0"
[[ -f secrets.env ]] || { echo "no secrets.env on the VM" >&2; exit 1; }
tar -x -f - -C "$HOME/$0"
sudo docker compose --env-file secrets.env pull --quiet
sudo systemd-run --quiet --no-block --unit="$1" --service-type=oneshot --property=RemainAfterExit=yes --property="ExecStartPre=/bin/sleep 3" --working-directory="$PWD" docker compose --env-file secrets.env up -d --wait --wait-timeout 180'

reset
export FAKE_STATES=$'activating\ndrop\nactive'
deploy 0 "deploy, clean checkout at origin/main, SSH drops during the restart"
unit=$(grep -oE 'micro1-deploy-[0-9]+' "$log/systemctl.args" | sort -u)
want="-o ControlPath=none user@vm.example.org bash -c $(printf '%q' "$deploy_remote") infrastructure/bootstrap/micro-1 $unit"
[[ $(<"$log/ssh.args") == "$want"$'\n'* ]] || fail "deploy ssh call: $(<"$log/ssh.args")"
[[ $(grep -c . "$log/systemctl.args") == 3 ]] || fail "deploy did not poll until active"
copied=$(cd "$vm" && echo *)
[[ $copied == "access-policy.rego compose.yml install-policy.sh secrets.env" ]] || fail "files on the VM: $copied"
for f in compose.yml install-policy.sh access-policy.rego; do
  cmp -s <(git -C "$tmp/repo" show "origin/main:bootstrap/micro-1/$f") "$vm/$f" ||
    fail "$f on the VM is not the blob of origin/main"
done
[[ -x $vm/install-policy.sh ]] || fail "install-policy.sh not executable on the VM"
want=$'docker compose --env-file secrets.env pull --quiet\n'"systemd-run --quiet --no-block --unit=$unit --service-type=oneshot --property=RemainAfterExit=yes --property=ExecStartPre=/bin/sleep 3 --working-directory=$vm docker compose --env-file secrets.env up -d --wait --wait-timeout 180"$'\ndocker compose --env-file secrets.env ps --format table {{.Service}}\\t{{.State}}\\t{{.Status}}'
[[ $(<"$log/sudo.args") == "$want" ]] || fail "deploy ran on the VM: $(<"$log/sudo.args")"
cmp -s "$tmp/before" "$vm/secrets.env" || fail "deploy changed secrets.env"
grep -q 'POSTGRES_PASSWORD\|pg-pass' "$tmp/out" && fail "deploy printed a secret"

reset
FAKE_STATES=$'activating\nfailed' deploy 1 "deploy, restart failed on the VM"
grep -q "is 'failed', see: sudo journalctl -u micro1-deploy-" "$tmp/out" || fail "no hint for the failed restart"

reset
FAKE_STATES='' deploy 1 "deploy, restart never finishes"
[[ $(grep -c . "$log/systemctl.args") == 60 ]] || fail "deploy did not stop after 60 polls"

reset
echo '# local edit' >>"$src/compose.yml"
deploy 1 "deploy, uncommitted change refused"
grep -q 'not clean' "$tmp/out" || fail "no reason for the refusal"
unchanged "deploy, dirty"
git -C "$tmp/repo" checkout -q -- .

reset
: >"$src/untracked"
deploy 1 "deploy, untracked file refused"
unchanged "deploy, untracked"
mkdir "$tmp/untracked.$n" && mv "$src/untracked" "$tmp/untracked.$n/"

reset
git -C "$tmp/repo" update-index --skip-worktree bootstrap/micro-1/compose.yml
echo '# hidden edit' >>"$src/compose.yml"
deploy 1 "deploy, skip-worktree refused"
grep -q 'skip-worktree' "$tmp/out" || fail "no reason for the refusal"
unchanged "deploy, skip-worktree"
git -C "$tmp/repo" update-index --no-skip-worktree bootstrap/micro-1/compose.yml
git -C "$tmp/repo" checkout -q -- .

reset
git -C "$tmp/repo" update-index --assume-unchanged bootstrap/micro-1/access-policy.rego
deploy 1 "deploy, assume-unchanged refused"
unchanged "deploy, assume-unchanged"
git -C "$tmp/repo" update-index --no-assume-unchanged bootstrap/micro-1/access-policy.rego

reset
git -C "$tmp/repo" commit -q --allow-empty -m ahead
deploy 1 "deploy, HEAD ahead of origin/main refused"
grep -q 'is not origin/main' "$tmp/out" || fail "no reason for the refusal"
unchanged "deploy, not at main"

exit "$failures"
