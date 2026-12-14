#!/usr/bin/env bash
# Offline test for apparmor-profile.sh. apparmor_parser and chown are stubs; the
# parser stub logs its arguments and writes the kernel's profile list under ROOT.
# Every case runs in a fresh ROOT.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
profile=$here/cri-containerd.apparmor.d
tmp=$(mktemp -d)
mkdir "$tmp/bin"

# FAKE_PARSER: ok (default), fail, or complain (loads it in complain mode).
cat >"$tmp/bin/apparmor_parser" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$ROOT/parser.args"
case ${FAKE_PARSER:-ok} in
  fail) exit 1 ;;
  complain) echo "cri-containerd.apparmor.d (complain)" >"$ROOT/sys/kernel/security/apparmor/profiles" ;;
  *) echo "cri-containerd.apparmor.d (enforce)" >"$ROOT/sys/kernel/security/apparmor/profiles" ;;
esac
EOF
cat >"$tmp/bin/chown" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$ROOT/chown.args"
EOF
chmod +x "$tmp/bin/"*
export PATH="$tmp/bin:$PATH"

failures=0 n=0
ok() { echo "ok: $*"; }
fail() { echo "FAIL: $*"; failures=$((failures + 1)); }
# check <description> <command...>
check() {
  local d=$1
  shift
  if "$@"; then ok "$d"; else fail "$d"; fi
}

fresh() {
  n=$((n + 1))
  root=$tmp/root.$n
  mkdir -p "$root/etc/apparmor.d/abi" "$root/etc/apparmor.d/tunables" "$root/etc/apparmor.d/abstractions" \
    "$root/sys/kernel/security/apparmor" "$root/var/log"
  touch "$root/etc/apparmor.d/abi/3.0" "$root/etc/apparmor.d/tunables/global" "$root/etc/apparmor.d/abstractions/base"
  printf 'docker-default (enforce)\n' >"$root/sys/kernel/security/apparmor/profiles"
  target=$root/etc/apparmor.d/cri-containerd.apparmor.d
  export ROOT=$root TMPDIR=$root
}

# run <expected exit> <case name>
run() {
  local rc=0
  bash "$here/apparmor-profile.sh" >"$root/out" 2>&1 || rc=$?
  check "$2: exit $rc, want $1 ($(tail -n 1 "$root/out"))" test "$rc" = "$1"
}

# shellcheck disable=SC2317,SC2329 # these three run through check
unchanged() { test ! -e "$target" && test ! -e "$root/parser.args"; }
# shellcheck disable=SC2317,SC2329
prefixed() { ! grep -v '^apparmor: ' "$root/out" | grep -q .; }
# shellcheck disable=SC2317,SC2329
no_tmp_in_dir() { test -z "$(find "$root/etc/apparmor.d" -maxdepth 1 -name 'cri-containerd.apparmor.d.*')"; }

export PROFILE_B64 PROFILE_SHA256
PROFILE_B64=$(base64 -w0 "$profile")
PROFILE_SHA256=$(sha256sum "$profile" | cut -d' ' -f1)

fresh
run 0 "first run"
check "profile written unchanged" cmp -s "$profile" "$target"
check "mode 644" test "$(stat -c %a "$target")" = 644
check "chown 0:0 on the temporary file in /etc" grep -qx "0:0 $root/etc/.cri-containerd.apparmor.d.*" "$root/chown.args"
check "apparmor_parser -r on the file" test "$(cat "$root/parser.args")" = "-r $target"
check "reports enforce" grep -qx 'apparmor: cri-containerd.apparmor.d loaded in enforce mode' "$root/out"
check "no temporary file in /etc/apparmor.d" no_tmp_in_dir
check "every line has the prefix" prefixed

run 0 "second run"
check "second run keeps the file" grep -qx "apparmor: $target is already this profile" "$root/out"
check "second run loads again" test "$(wc -l <"$root/parser.args")" = 2

fresh
PROFILE_SHA256=$(printf '%064d' 0) run 1 "checksum mismatch"
check "nothing changed on mismatch" unchanged

fresh
other=$(printf 'profile other {\n}\n')
PROFILE_B64=$(base64 -w0 <<<"$other") PROFILE_SHA256=$(sha256sum <<<"$other" | cut -d' ' -f1) \
  run 1 "wrong profile name"
check "nothing changed for another profile" unchanged

for f in abi/3.0 tunables/global abstractions/base; do
  fresh
  mv "$root/etc/apparmor.d/$f" "$root/moved"
  run 1 "missing $f"
  check "nothing changed without $f" unchanged
done

fresh
mv "$root/sys/kernel/security/apparmor/profiles" "$root/moved"
run 1 "AppArmor not enabled"
check "nothing changed without AppArmor" unchanged

fresh
FAKE_PARSER=fail run 1 "parser fails"
fresh
FAKE_PARSER=complain run 1 "loaded in complain mode"

# shellcheck disable=SC2016 # the command substitution must stay literal
for bad in PROFILE_SHA256=abc PROFILE_SHA256= 'PROFILE_B64=a b' 'PROFILE_B64=$(id)' PROFILE_B64=; do
  fresh
  b64=$PROFILE_B64 sum=$PROFILE_SHA256
  export "${bad?}"
  run 1 "bad input $bad"
  check "nothing changed with bad input $bad" unchanged
  PROFILE_B64=$b64 PROFILE_SHA256=$sum
done

exit "$failures"
