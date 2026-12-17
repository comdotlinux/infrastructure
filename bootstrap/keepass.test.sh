#!/usr/bin/env bash
# Offline test for bootstrap/keepass.sh. keepassxc-cli is a stub that checks the
# password on stdin, logs its arguments and environment, and keeps each attachment as a
# file under a temporary directory; the database and every file hold dummy values.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
mkdir "$tmp/bin" "$tmp/log" "$tmp/log-yubikey" "$tmp/kdbx"

cat >"$tmp/bin/keepassxc-cli" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$LOG/argv"
env >>"$LOG/env"
IFS= read -r pw
[[ $pw == "$(<"$FAKE_PW_FILE")" ]] || { echo "Invalid credentials" >&2; exit 1; }
c=$1
shift
pos=()
while (($#)); do
  case $1 in
    -q | -f) ;;
    -y) echo "yubikey $2" >>"$LOG/yubikey"; shift ;;
    *) pos+=("$1") ;;
  esac
  shift
done
s="$STORE/${pos[1]:-}"
case $c in
  ls) [[ -d $s ]] || { echo "Cannot find group ${pos[1]:-}." >&2; exit 1; }; ls "$s" ;;
  mkdir | add) mkdir "$s" ;;
  attachment-import) [[ -d $s ]] || exit 1; cat "${pos[3]}" >"$s/${pos[2]}" ;;
  attachment-export) [[ -f $s/${pos[2]} ]] || exit 1; cat "$s/${pos[2]}" >"${pos[3]}" ;;
  *) exit 2 ;;
esac
EOF
chmod +x "$tmp/bin/keepassxc-cli"

pw='dummy master password 1234'
printf '%s' "$pw" >"$tmp/pw"
printf 'other' >"$tmp/other-pw"
export PATH="$tmp/bin:$PATH" LOG="$tmp/log" STORE="$tmp/kdbx" FAKE_PW_FILE="$tmp/pw"
export INFRA_CONFIG_DIR="$tmp/conf" INFRA_REPO_DIR="$tmp/repo"
unset INFRA_KDBX INFRA_KDBX_YUBIKEY
conf_files=(bootstrap.vars state-passphrase stack-oci.vars import-stack-oci.sh micro-1.vars
  cloudflare-token arm-1.vars arm-1-ci-ed25519.pub)
states=(state micro-1 arm-1)

laptop() { # fills conf and repo with dummy files; the state files hold binary bytes
  mkdir -p "$tmp/conf" "${states[@]/#/$tmp/repo/bootstrap/}"
  for f in "${conf_files[@]}"; do echo "dummy $f" >"$tmp/conf/$f"; done
  for d in "${states[@]}"; do printf 'state %s \x00\xff\x80\n' "$d" >"$tmp/repo/bootstrap/$d/terraform.tfstate"; done
  touch "$tmp/conf/infrastructure.kdbx"
}

failures=0
fail() { echo "FAIL $*"; failures=$((failures + 1)); }
ok() { echo "ok   $*"; }
check() { # expected-exit name args...
  local want=$1 name=$2 got=0
  shift 2
  printf '%s\n' "$pw" | "$here/keepass.sh" "$@" >"$tmp/out" 2>&1 || got=$?
  cat "$tmp/out" >>"$tmp/all"
  if [[ $got == "$want" ]]; then ok "$name"; else fail "$name: exit $got, want $want"; cat "$tmp/out"; fi
}
count() { grep -c "^$1: " "$tmp/out" || true; }

laptop
mv "$tmp/conf/import-stack-oci.sh" "$tmp/import.saved"
check 0 "store, one file missing" store
[[ $(count stored) == 10 ]] || fail "store did not store 10 files"
grep -qx 'missing, skipped: import-stack-oci.sh' "$tmp/out" || fail "missing file not reported"
mv "$tmp/import.saved" "$tmp/conf/import-stack-oci.sh"
check 1 "check, kdbx lacks one file" check
grep -qx 'local only: import-stack-oci.sh' "$tmp/out" || fail "local only not reported"

check 0 "store again replaces" store
check 0 "check after store" check
[[ $(count match) == 11 ]] || fail "check did not match all 11 files"
cmp -s "$tmp/kdbx/infrastructure/bootstrap-arm-1.tfstate/bootstrap-arm-1.tfstate" \
  "$tmp/repo/bootstrap/arm-1/terraform.tfstate" || fail "state not stored under its own entry"

echo changed >>"$tmp/conf/arm-1.vars"
check 1 "check after a local change" check
grep -qx 'differs: arm-1.vars' "$tmp/out" || fail "differs not reported"
[[ $(count match) == 10 ]] || fail "other files no longer match"
check 1 "restore refuses to overwrite a file that differs" restore
grep -qx 'exists, differs: arm-1.vars' "$tmp/out" || fail "exists, differs not reported"
[[ $(tail -n 1 "$tmp/conf/arm-1.vars") == changed ]] || fail "restore overwrote a file that differs"
[[ $(count same) == 10 ]] || fail "identical files not reported as same"

# a new laptop: empty config and repo directories, the kdbx only
mv "$tmp/conf" "$tmp/conf.old"
mv "$tmp/repo" "$tmp/repo.old"
export INFRA_KDBX="$tmp/conf.old/infrastructure.kdbx"
check 1 "check on an empty machine" check
[[ $(count "kdbx only") == 11 ]] || fail "kdbx only not reported for all 11 files"
check 0 "restore into an empty directory" restore
[[ $(count restored) == 11 ]] || fail "restore did not restore 11 files"
for f in "$tmp/conf/"* "$tmp/repo/bootstrap/"*/terraform.tfstate; do
  [[ $(stat -c %a "$f") == 600 ]] || fail "mode of $f is not 600"
done
cmp -s "$tmp/repo/bootstrap/state/terraform.tfstate" "$tmp/repo.old/bootstrap/state/terraform.tfstate" ||
  fail "restored state differs"
check 0 "check after restore" check
[[ $(count match) == 11 ]] || fail "restored files do not match the kdbx"

FAKE_PW_FILE="$tmp/other-pw" check 1 "wrong password refused" check
grep -q 'cannot open' "$tmp/out" || fail "wrong password not reported"

LOG="$tmp/log-yubikey" INFRA_KDBX_YUBIKEY=2:123 check 0 "YubiKey slot passed" check
[[ -s $tmp/log-yubikey/argv ]] || fail "keepassxc-cli not called"
grep -v -- '-y 2:123' "$tmp/log-yubikey/argv" && fail "-y missing from some calls"

INFRA_KDBX="$tmp/none.kdbx" check 1 "missing database" check
grep -q 'set INFRA_KDBX to your .kdbx' "$tmp/out" || fail "missing database error does not name INFRA_KDBX"
check 2 "unknown subcommand" nope

grep -qF "$pw" "$tmp"/log*/argv && fail "password in an argument list"
grep -qF "$pw" "$tmp"/log*/env && fail "password in the environment of keepassxc-cli"
grep -qF "$pw" "$tmp/all" && fail "password in output"
for f in "${conf_files[@]}"; do
  grep -qF "dummy $f" "$tmp/all" && fail "file content printed: $f"
done

exit "$failures"
