#!/usr/bin/env bash
# Installs containerd's default AppArmor profile, as containerd v2.3.8 renders it, on
# arm-1 and loads it. Runs there as root: stacks/k3s sends it on stdin to
# `sudo -n bash -s` through scripts/arm1-ssh.sh, after one line that sets
#   PROFILE_B64      the profile (stacks/k3s/cri-containerd.apparmor.d), base64
#   PROFILE_SHA256   SHA-256 of the profile
#
# Why: k3s v1.37.3+k3s1 bundles containerd v2.3.7, whose profile denies signals
# between processes of one container when the kernel stacks the container's label as
# cri-containerd.apparmor.d//&unconfined. containerd loads its own profile only when
# none of that name is loaded, so this file, loaded at boot by apparmor.service and
# here, takes its place. Details: docs/k3s.md#apparmor-profile-for-containers.
#
# Order: check inputs, check what the rendering assumed, write
# /etc/apparmor.d/cri-containerd.apparmor.d (root:root 0644) through a new file and a
# rename when it differs, replace the profile in the kernel with apparmor_parser -r,
# check that it is loaded in enforce mode. Safe to run again. Every line meant for the
# public job log starts with `apparmor: `. A copy of the output stays in
# /var/log/k3s-apparmor.log on arm-1.
#
# ROOT prefixes every path and is empty on arm-1; only apparmor-profile.test.sh sets it.
set -Eeuo pipefail
trap 'echo "apparmor: failed at line $LINENO" >&2' ERR

root=${ROOT:-}
die() { echo "apparmor: $*" >&2; exit 1; }

name=cri-containerd.apparmor.d
dir=$root/etc/apparmor.d
target=$dir/$name

main() {
  [[ ${PROFILE_SHA256:-} =~ ^[0-9a-f]{64}$ ]] || die "PROFILE_SHA256 is not a SHA-256"
  [[ ${PROFILE_B64:-} =~ ^[A-Za-z0-9+/]+=*$ ]] || die "PROFILE_B64 is not base64"
  exec > >(tee -a "$root/var/log/k3s-apparmor.log") 2>&1
  echo "apparmor: $(date -u +%FT%TZ) profile $PROFILE_SHA256"

  local new tmp f
  new=$(mktemp)
  base64 -d <<<"$PROFILE_B64" >"$new" || die "PROFILE_B64 does not decode"
  echo "$PROFILE_SHA256  $new" | sha256sum -c --status || die "profile checksum mismatch"
  grep -qx "profile $name flags=(attach_disconnected,mediate_deleted) {" "$new" ||
    die "the profile is not named $name"

  # containerd's loadData renders these lines only when the files exist; the profile
  # in this repository was rendered with all three.
  for f in abi/3.0 tunables/global abstractions/base; do
    [[ -e $dir/$f ]] || die "$dir/$f is missing: the profile was rendered assuming it exists"
  done
  [[ -r $root/sys/kernel/security/apparmor/profiles ]] || die "AppArmor is not enabled"
  command -v apparmor_parser >/dev/null || die "apparmor_parser not found"

  if cmp -s "$new" "$target"; then
    echo "apparmor: $target is already this profile"
  else
    # The temporary file stays outside /etc/apparmor.d: apparmor.service loads every
    # file in that directory at boot.
    tmp=$(mktemp "$root/etc/.$name.XXXXXX")
    cat "$new" >"$tmp"
    chmod 644 "$tmp"
    chown 0:0 "$tmp"
    mv "$tmp" "$target"
    echo "apparmor: wrote $target"
  fi

  # Replaces the profile in the kernel; running containers confined by it pick up the
  # new rules.
  apparmor_parser -r "$target" || die "apparmor_parser -r failed; the kernel keeps the previous profile"
  grep -qxF "$name (enforce)" "$root/sys/kernel/security/apparmor/profiles" ||
    die "$name is not loaded in enforce mode"
  echo "apparmor: $name loaded in enforce mode"
}

main
