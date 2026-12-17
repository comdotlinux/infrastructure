#!/usr/bin/env bash
# Laptop only: back up every file that exists only on the laptop into one KeePassXC
# database, and restore them on a new machine (docs/bootstrap.md, "Laptop backup and a
# new laptop"). One entry per file in the group `infrastructure`, the file as its
# attachment, both named after the file.
#
#   $INFRA_KDBX            database, default $INFRA_CONFIG_DIR/infrastructure.kdbx
#   $INFRA_KDBX_YUBIKEY    optional, e.g. 2 or 2:serial: YubiKey challenge-response slot
#   $INFRA_REPO_DIR        optional, default the main checkout of this repository
#
# The master password is read once from the terminal, kept in memory only, and given to
# every keepassxc-cli call on stdin: never in argv, the environment or output.
#
# Usage: bootstrap/keepass.sh store     import each existing file; a rerun replaces it
#        bootstrap/keepass.sh restore   export each missing file (mode 600); never
#                                       overwrites a file that differs
#        bootstrap/keepass.sh check     match, differs, local only or kdbx only per file
set -euo pipefail

conf="${INFRA_CONFIG_DIR:-$HOME/.config/infrastructure}"
db="${INFRA_KDBX:-$conf/infrastructure.kdbx}"
# The state files are gitignored, so they live in the main checkout, not in a worktree.
repo="${INFRA_REPO_DIR:-$(dirname "$(git -C "$(dirname "$0")" rev-parse --path-format=absolute --git-common-dir)")}"
group=infrastructure

# entry name and local path; the state files share a file name, so their entries carry
# the stack directory
files=(
  "bootstrap.vars|$conf/bootstrap.vars"
  "state-passphrase|$conf/state-passphrase"
  "stack-oci.vars|$conf/stack-oci.vars"
  "import-stack-oci.sh|$conf/import-stack-oci.sh"
  "micro-1.vars|$conf/micro-1.vars"
  "cloudflare-token|$conf/cloudflare-token"
  "arm-1.vars|$conf/arm-1.vars"
  "arm-1-ci-ed25519.pub|$conf/arm-1-ci-ed25519.pub"
  "bootstrap-state.tfstate|$repo/bootstrap/state/terraform.tfstate"
  "bootstrap-micro-1.tfstate|$repo/bootstrap/micro-1/terraform.tfstate"
  "bootstrap-arm-1.tfstate|$repo/bootstrap/arm-1/terraform.tfstate"
)

cmd="${1:-}"
case $cmd in
  store | restore | check) ;;
  *) echo "usage: $0 store|restore|check" >&2; exit 2 ;;
esac
[[ -f $db ]] || { echo "missing $db: set INFRA_KDBX to your .kdbx (docs/bootstrap.md)" >&2; exit 1; }

yk=()
[[ -n ${INFRA_KDBX_YUBIKEY:-} ]] && yk=(-y "$INFRA_KDBX_YUBIKEY")

read -rs -p "KeePassXC master password for $db: " pw
echo >&2

# kp <command> [options and arguments after the database]: printf is a builtin, so the
# password never reaches an argument list
kp() {
  local c=$1
  shift
  printf '%s\n' "$pw" | keepassxc-cli "$c" -q "${yk[@]}" "$db" "$@"
}

kp ls >/dev/null || { echo "cannot open $db" >&2; exit 1; }
have_group=1
entries=$(kp ls "$group" 2>/dev/null) || { have_group=0; entries=""; }
in_kdbx() { grep -qxF "$1" <<<"$entries"; }
# export to /dev/stdout: --stdout goes through a text stream and changes binary bytes
export_to() { kp attachment-export "$group/$1" "$1" "$2"; }

status=0
umask 077
[[ $cmd == store && $have_group == 0 ]] && kp mkdir "$group" >/dev/null
for f in "${files[@]}"; do
  name=${f%%|*}
  path=${f#*|}
  case $cmd in
    store)
      if [[ ! -f $path ]]; then
        echo "missing, skipped: $name"
        continue
      fi
      in_kdbx "$name" || kp add "$group/$name" >/dev/null
      kp attachment-import -f "$group/$name" "$name" "$path" >/dev/null
      echo "stored: $name"
      ;;
    restore)
      if ! in_kdbx "$name"; then
        echo "not in kdbx, skipped: $name"
      elif [[ -e $path ]]; then
        if cmp -s <(export_to "$name" /dev/stdout) "$path"; then
          echo "same: $name"
        else
          echo "exists, differs: $name"
          status=1
        fi
      else
        mkdir -p "$(dirname "$path")"
        export_to "$name" "$path" >/dev/null
        echo "restored: $name"
      fi
      ;;
    check)
      if [[ -f $path ]] && in_kdbx "$name"; then
        if cmp -s <(export_to "$name" /dev/stdout) "$path"; then
          echo "match: $name"
        else
          echo "differs: $name"
          status=1
        fi
      elif [[ -f $path ]]; then
        echo "local only: $name"
        status=1
      elif in_kdbx "$name"; then
        echo "kdbx only: $name"
        status=1
      else
        echo "missing: $name"
        status=1
      fi
      ;;
  esac
done
exit "$status"
