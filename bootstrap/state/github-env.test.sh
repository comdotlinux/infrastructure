#!/usr/bin/env bash
# Offline test for github-env.sh. gh and run.sh are replaced with stubs that log their
# arguments and the values they receive; the config files hold dummy values.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
workflow="$here/../../.github/workflows/digger_workflow.yml"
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
cat >"$tmp/run.sh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$LOG/run.args"
if [[ $1 == output ]]; then
  [[ $3 == "${FAKE_FAIL_OUTPUT:-}" ]] && exit 1
  printf 'out-%s' "$3"
fi
EOF
chmod +x "$tmp/bin/gh" "$tmp/run.sh"

cat >"$tmp/conf/bootstrap.vars" <<'EOF'
export TF_VAR_tenancy_ocid=var-tenancy TF_VAR_region=var-region
export TF_VAR_identity_domain_url=var-domain TF_VAR_github_repository=owner/repo
export TF_VAR_state_bucket_name=var-bucket
EOF
cat >"$tmp/conf/stack-oci.vars" <<'EOF'
export TF_VAR_arm_availability_domain=var-arm TF_VAR_micro_availability_domain=var-micro
export TF_VAR_budget_alert_email=var-email
EOF
printf 'pass-phrase\n' >"$tmp/conf/state-passphrase"

export PATH="$tmp/bin:$PATH" INFRA_CONFIG_DIR="$tmp/conf" STATE_RUN_SH="$tmp/run.sh" LOG="$log"
failures=0
fail() { echo "FAIL $*"; failures=$((failures + 1)); }
ok() { echo "ok   $*"; }
reset() { mkdir "$tmp/old.$1" && mv "$log" "$tmp/old.$1/" && mkdir "$log"; }

check() { # expected-exit name [args...]
  local want=$1 name=$2 got=0
  shift 2
  reset "$((++n))"
  "$here/github-env.sh" "$@" <"${STDIN:-/dev/null}" >"$tmp/out" 2>&1 || got=$?
  if { [[ $want == 0 ]] && [[ $got == 0 ]]; } || { [[ $want != 0 ]] && [[ $got != 0 ]]; }; then
    ok "$name: $(tail -n 1 "$tmp/out")"
  else
    fail "$name (exit $got): $(tail -n 1 "$tmp/out")"
  fi
}
n=0
export FAKE_LOGIN=owner

check 1 "no subcommand"
check 1 "unknown subcommand" pull
check 1 "push with arguments" push extra
check 1 "rotate-s3 with another flag" rotate-s3 -destroy
FAKE_LOGIN=someone check 1 "gh logged in as someone else" push
[[ ! -e $log/value.OCI_REGION ]] || fail "secret set although gh is not the owner"
FAKE_FAIL_OUTPUT=oidc_client_id check 1 "failing tofu output" push
[[ ! -e $log/value.OCI_CLIENT_ID ]] || fail "secret set although its value could not be read"

check 0 "push" push
# The workflow's secrets.* names, and the names push set, must be the same list. The
# ARM1_* names belong to bootstrap/arm-1/github-env.sh and are checked by its test.
want=$(grep -oE 'secrets\.[A-Z0-9_]+' "$workflow" | cut -d. -f2 | grep -v '^ARM1_' | sort -u)
got=$(cd "$log" && printf '%s\n' value.* | cut -d. -f2 | sort)
if [[ $want == "$got" ]]; then ok "push sets exactly the workflow's secrets"
else fail "push sets [${got//$'\n'/ }] but the workflow reads [${want//$'\n'/ }]"; fi
[[ $(grep -c '^secret set' "$log/gh.args") == "$(wc -l <<<"$want")" ]] || fail "secret set calls do not match"
grep '^secret set' "$log/gh.args" | grep -vq -- '--env production --repo owner/repo$' && fail "a secret set call lacks --env production --repo owner/repo"
for pair in OCI_CLIENT_SECRET=out-oidc_client_secret STATE_S3_ENDPOINT=out-s3_endpoint \
  OCI_DOMAIN_URL=var-domain BUDGET_ALERT_EMAIL=var-email STATE_PASSPHRASE=pass-phrase; do
  [[ $(<"$log/value.${pair%%=*}") == "${pair#*=}" ]] || fail "wrong value for ${pair%%=*}"
done
if cmp -s "$log/value.STATE_PASSPHRASE" <(printf 'pass-phrase'); then ok "passphrase sent without trailing newline"
else fail "passphrase not sent byte-exact"; fi
grep -qE 'out-|var-|pass-phrase' "$log/gh.args" && fail "a value appeared in gh's arguments"
grep -qE 'out-|var-|pass-phrase' "$tmp/out" && fail "a value was printed"

check 0 "rotate-s3" rotate-s3
[[ $(head -n 1 "$log/run.args") == "apply -replace=oci_identity_domains_customer_secret_key.state_s3" ]] ||
  fail "rotate-s3 did not replace the key first"
[[ -e $log/value.STATE_S3_SECRET_ACCESS_KEY ]] || fail "rotate-s3 did not push"
check 0 "rotate-s3 -auto-approve" rotate-s3 -auto-approve
[[ $(head -n 1 "$log/run.args") == "apply -replace=oci_identity_domains_customer_secret_key.state_s3 -auto-approve" ]] ||
  fail "rotate-s3 did not pass -auto-approve"

check 1 "rotate-oidc stops at end of input" rotate-oidc
[[ ! -e $log/run.args ]] || fail "rotate-oidc ran tofu without confirmation"
echo >"$tmp/enter"
STDIN="$tmp/enter" check 0 "rotate-oidc" rotate-oidc
[[ $(head -n 1 "$log/run.args") == "apply -refresh-only" ]] || fail "rotate-oidc did not refresh first"
[[ -e $log/value.OCI_CLIENT_SECRET ]] || fail "rotate-oidc did not push"

exit "$failures"
