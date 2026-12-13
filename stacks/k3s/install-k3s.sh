#!/usr/bin/env bash
# Installs or upgrades single-node k3s on arm-1. Runs there as root: stacks/k3s sends it
# on stdin to `sudo -n bash -s` through scripts/arm1-ssh.sh, after one line that sets
#   K3S_VERSION        k3s release, for example v1.37.3+k3s1
#   K3S_SHA256         SHA-256 of that release's k3s-arm64
#   INSTALLER_SHA256   SHA-256 of install.sh in the k3s repository at that tag
#   KUBE_HOSTNAME      tunnel hostname of the Kubernetes API, for the certificate
#
# Order: check inputs and the firewall, firewall rules (running, then
# /etc/iptables/rules.v4), k3s config, binary and installer verified against the pinned
# sums, installer (restarts k3s), wait for the node. Safe to run again; a new version
# upgrades in place. Prints no token, no kubeconfig and no hostname; a copy of the
# output stays in /var/log/k3s-install.log on arm-1.
#
# ROOT prefixes every path and is empty on arm-1; only install-k3s.test.sh sets it.
set -euo pipefail

root=${ROOT:-}
die() { echo "install-k3s: $*" >&2; exit 1; }

pod_cidr=10.42.0.0/16
reject='-j REJECT --reject-with icmp-host-prohibited'
# Exactly these three rules, each directly above the REJECT line of its chain.
rules=("INPUT -s $pod_cidr -j ACCEPT" "FORWARD -s $pod_cidr -j ACCEPT" "FORWARD -d $pod_cidr -j ACCEPT")
rules_file=$root/etc/iptables/rules.v4
bin=$root/usr/local/bin/k3s

firewall() {
  local chain listing n r pos missing=() line m c tmp
  # Check both places first: without exactly one REJECT line per chain, change nothing.
  for chain in INPUT FORWARD; do
    # Captured first: grep -q may stop reading early, and pipefail would count that.
    listing=$(iptables -S "$chain") || die "cannot list the $chain chain"
    grep -qxF -- "-A $chain $reject" <<<"$listing" ||
      die "running $chain chain has no '-A $chain $reject'; nothing changed"
    n=$(grep -cxF -- "-A $chain $reject" "$rules_file") || true
    [[ $n == 1 ]] || die "$rules_file has ${n:-no} '-A $chain $reject' lines, not 1; nothing changed"
  done

  # Running rules, one by one: Docker's chains stay as they are.
  for r in "${rules[@]}"; do
    chain=${r%% *}
    # shellcheck disable=SC2086 # the rule is split into its words on purpose
    if ! iptables -C $r 2>/dev/null; then
      listing=$(iptables -S "$chain")
      # Rule number of the REJECT line: inserting there puts the rule directly above it.
      pos=$(grep '^-A ' <<<"$listing" | grep -nxF -- "-A $chain $reject" | cut -d: -f1)
      # shellcheck disable=SC2086
      iptables -I "$chain" "$pos" ${r#* }
      echo "firewall: inserted '-A $r' (running)"
    fi
  done

  # The saved rules, edited in place after a copy; never loaded wholesale.
  for r in "${rules[@]}"; do
    grep -qxF -- "-A $r" "$rules_file" || missing+=("-A $r")
  done
  [[ ${#missing[@]} -gt 0 ]] || { echo "firewall: rules in place"; return 0; }
  cp -p "$rules_file" "$rules_file.bak-$(date +%Y%m%dT%H%M%S)"
  tmp=$(mktemp "$rules_file.XXXXXX")
  while IFS= read -r line || [[ -n $line ]]; do
    for m in "${missing[@]}"; do
      c=${m#-A }
      [[ $line != "-A ${c%% *} $reject" ]] || printf '%s\n' "$m"
    done
    printf '%s\n' "$line"
  done <"$rules_file" >"$tmp"
  chmod --reference="$rules_file" "$tmp"
  chown --reference="$rules_file" "$tmp"
  mv "$tmp" "$rules_file"
  printf 'firewall: added %s to %s\n' "${missing[*]}" "$rules_file"
}

# Writes $2 to $1 through a new file and a rename, mode 600.
write() {
  local tmp
  tmp=$(mktemp "$1.XXXXXX")
  printf '%s' "$2" >"$tmp"
  chmod 600 "$tmp"
  mv "$tmp" "$1"
}

main() {
  [[ ${K3S_VERSION:-} =~ ^v[0-9]+\.[0-9]+\.[0-9]+\+k3s[0-9]+$ ]] || die "K3S_VERSION is not a k3s release"
  [[ ${K3S_SHA256:-} =~ ^[0-9a-f]{64}$ ]] || die "K3S_SHA256 is not a SHA-256"
  [[ ${INSTALLER_SHA256:-} =~ ^[0-9a-f]{64}$ ]] || die "INSTALLER_SHA256 is not a SHA-256"
  [[ ${KUBE_HOSTNAME:-} =~ ^[a-z0-9.-]+$ ]] || die "KUBE_HOSTNAME is not a host name"
  [[ $(uname -m) == aarch64 ]] || die "not an arm64 machine"
  exec > >(tee -a "$root/var/log/k3s-install.log") 2>&1
  echo "install-k3s: $(date -u +%FT%TZ) $K3S_VERSION"

  firewall

  # Before k3s (re)starts. bind-address stays 0.0.0.0: pods reach the API server on
  # the node address. Port 6443 is closed to the internet by the OCI security list
  # (stacks/oci, SSH only) and by the host firewall's REJECT; the tunnel reaches it
  # on localhost.
  install -d -m 755 "$root/etc/rancher/k3s" "$root/var/lib/rancher/k3s/server/manifests"
  write "$root/etc/rancher/k3s/config.yaml" "# Written by stacks/k3s/install-k3s.sh
tls-san:
  - \"$KUBE_HOSTNAME\"
  - \"127.0.0.1\"
write-kubeconfig-mode: \"0600\"
secrets-encryption: true
disable:
  - servicelb
"
  # The packaged Traefik as a ClusterIP service: no node port, no host port.
  write "$root/var/lib/rancher/k3s/server/manifests/traefik-config.yaml" "# Written by stacks/k3s/install-k3s.sh
apiVersion: helm.cattle.io/v1
kind: HelmChartConfig
metadata:
  name: traefik
  namespace: kube-system
spec:
  valuesContent: |-
    service:
      spec:
        type: ClusterIP
"

  local url=https://github.com/k3s-io/k3s/releases/download/${K3S_VERSION/+/%2B}
  if echo "$K3S_SHA256  $bin" | sha256sum -c --status 2>/dev/null; then
    echo "install-k3s: $bin is already $K3S_VERSION"
  else
    # Next to the target, then a rename: the running binary is never written to.
    curl -fsSL --retry 3 -o "$bin.new" "$url/k3s-arm64"
    echo "$K3S_SHA256  $bin.new" | sha256sum -c --status ||
      die "k3s-arm64 checksum mismatch, left in $bin.new"
    chmod 755 "$bin.new"
    mv "$bin.new" "$bin"
  fi

  local installer
  installer=$(mktemp)
  curl -fsSL --retry 3 -o "$installer" "https://raw.githubusercontent.com/k3s-io/k3s/${K3S_VERSION/+/%2B}/install.sh"
  echo "$INSTALLER_SHA256  $installer" | sha256sum -c --status ||
    die "install.sh checksum mismatch, left in $installer"
  # The binary is in place; the installer writes the service and restarts k3s.
  INSTALL_K3S_SKIP_DOWNLOAD=true INSTALL_K3S_FORCE_RESTART=true INSTALL_K3S_BIN_DIR="$root/usr/local/bin" \
    sh "$installer" </dev/null

  local i
  for i in $(seq 60); do
    if "$bin" kubectl wait --for=condition=Ready node --all --timeout=10s >/dev/null 2>&1; then
      echo "install-k3s: $K3S_VERSION running, node ready"
      return 0
    fi
    sleep 5
  done
  die "node not ready after $i attempts: journalctl -u k3s on arm-1"
}

main
