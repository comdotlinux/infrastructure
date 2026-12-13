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
while [[ $1 == -o ]]; do shift 2; done
shift # host
HOME=$FAKE_VM exec bash -c "$*"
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

exit "$failures"
