#!/usr/bin/env bash
# Laptop only: kubectl or Lens from the laptop to k3s on arm-1, over the owner's SSH
# session (ARM1_SSH from arm-1.vars, sudo without a password). Port 6443 on arm-1
# stays closed. Details: docs/k3s.md, "Owner access from the laptop (kubectl, Lens)".
#
# Usage: scripts/arm1-kubeconfig.sh tunnel   copy the kubeconfig if it is missing, then
#                                            hold 127.0.0.1:6443 to the API until Ctrl-C;
#                                            exits 0 without a tunnel if 6443 is taken
#        scripts/arm1-kubeconfig.sh fetch    copy the kubeconfig again (after k3s
#                                            rotates its certificates)
#
# The kubeconfig (default ~/.kube/arm-1.yaml, or ARM1_KUBECONFIG) holds the k3s admin
# client certificate: cluster admin. It is written mode 600 and never printed. A failed
# copy keeps the previous file.
set -euo pipefail

die() { echo "arm1-kubeconfig.sh: $*" >&2; exit 1; }

conf="${INFRA_CONFIG_DIR:-$HOME/.config/infrastructure}"
[[ -r "$conf/arm-1.vars" ]] || die "missing $conf/arm-1.vars"
# shellcheck source=/dev/null
source "$conf/arm-1.vars"
: "${ARM1_SSH:?missing in arm-1.vars}"

cfg="${ARM1_KUBECONFIG:-$HOME/.kube/arm-1.yaml}"

fetch() {
  umask 077
  mkdir -p "$(dirname "$cfg")"
  local part="$cfg.part"
  # Own connection (ControlPath=none), like the tunnel below.
  ssh -o ControlPath=none "$ARM1_SSH" sudo -n cat /etc/rancher/k3s/k3s.yaml >"$part" ||
    die "could not read k3s.yaml on arm-1; $cfg is unchanged"
  # k3s writes this server; the tunnel serves it, and the certificate is valid for it.
  grep -qx '    server: https://127.0.0.1:6443' "$part" ||
    die "$part does not look like k3s.yaml (server is not https://127.0.0.1:6443); $cfg is unchanged"
  mv "$part" "$cfg"
  echo "arm1-kubeconfig.sh: wrote $cfg" >&2
}

case ${1:-} in
  fetch)
    fetch
    ;;
  tunnel)
    [[ -s $cfg ]] || fetch
    if [[ -n $(ss -Hltn 'sport = :6443') ]]; then
      echo "arm1-kubeconfig.sh: port 6443 is already in use (another tunnel or port-forward?), not starting one." >&2
      echo "  KUBECONFIG=$cfg kubectl get nodes" >&2
      exit 0
    fi
    echo "arm1-kubeconfig.sh: tunnel on 127.0.0.1:6443, Ctrl-C to close. In another shell:" >&2
    echo "  KUBECONFIG=$cfg kubectl get nodes" >&2
    # Own connection (ControlPath=none): with a shared master, -N -L hands off and exits.
    exec ssh -o ControlPath=none -o ExitOnForwardFailure=yes -o ServerAliveInterval=30 \
      -N -L 127.0.0.1:6443:127.0.0.1:6443 "$ARM1_SSH"
    ;;
  *) die "usage: $0 tunnel|fetch" ;;
esac
