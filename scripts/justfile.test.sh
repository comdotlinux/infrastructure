#!/usr/bin/env bash
# Offline test for the justfile: it parses and is formatted, every recipe dry-runs,
# every script it names exists and is executable, and every subcommand of the
# vm-env.sh and github-env.sh scripts has a recipe (and every recipe's subcommand
# exists in its script). Runs nothing but `just`; needs just on PATH (mise.toml).
set -euo pipefail

cd "$(dirname "$0")/.."
failures=0
fail() { echo "FAIL $*"; failures=$((failures + 1)); }
ok() { echo "ok   $*"; }

if just --fmt --check --unstable >/dev/null 2>&1; then ok "just --fmt --check"
else fail "justfile not formatted: just --fmt --unstable"; fi

recipes=$(just --summary) || { echo "FAIL justfile does not parse"; exit 1; }
for r in $recipes; do
  just --dry-run "$r" >/dev/null 2>&1 || fail "recipe $r does not dry-run"
done
ok "$(wc -w <<<"$recipes") recipes dry-run"

scripts=$(grep -oE '(bootstrap|stacks|scripts)/[A-Za-z0-9/_.-]+\.sh' justfile | sort -u)
for s in $scripts; do
  if [[ ! -x $s ]] || ! git ls-files --error-unmatch "$s" >/dev/null 2>&1; then
    fail "$s: not a tracked executable"
  fi
done
ok "$(wc -w <<<"$scripts") script paths checked"

for s in bootstrap/micro-1/vm-env.sh bootstrap/arm-1/vm-env.sh bootstrap/state/github-env.sh \
  bootstrap/arm-1/github-env.sh; do
  # subcommands: the case labels of the top-level dispatch, two-space indented
  subs=$(sed -nE 's/^  ([a-z][a-z0-9-]*)\).*/\1/p' "$s")
  for sub in $subs; do
    grep -qE "^    $s $sub( |\$)" justfile || fail "$s $sub has no recipe"
  done
  while IFS= read -r sub; do
    grep -qx "$sub" <<<"$subs" || fail "recipe calls $s $sub, which the script lacks"
  done < <(sed -nE "s|^    $s ([a-z][a-z0-9-]*).*|\1|p" justfile)
done
ok "subcommands and recipes checked"

exit "$failures"
