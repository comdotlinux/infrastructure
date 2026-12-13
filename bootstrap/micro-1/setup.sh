#!/usr/bin/env bash
# One-time setup of micro-1 (Ubuntu, x86_64, 1 GB RAM). Run ON the VM from this
# directory, after copying it there:  sudo ./setup.sh
#   1. 2 GB swap file (idempotent)
#   2. Docker CE + compose plugin from Docker's apt repository (idempotent)
#   3. `docker compose up -d` once secrets.env exists with mode 600
set -euo pipefail

[[ $EUID -eq 0 ]] || { echo "run with sudo" >&2; exit 1; }
cd "$(dirname "$0")"

# 1. Swap
if ! swapon --show=NAME --noheadings | grep -qx /swapfile; then
  if [[ ! -f /swapfile ]]; then
    fallocate -l 2G /swapfile
    chmod 600 /swapfile
    mkswap /swapfile
  fi
  swapon /swapfile
fi
grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >>/etc/fstab
echo 'vm.swappiness=10' >/etc/sysctl.d/90-swappiness.conf
sysctl -q --system

# 2. Docker CE (https://docs.docker.com/engine/install/ubuntu/)
if ! command -v docker >/dev/null || ! docker compose version >/dev/null 2>&1; then
  apt-get update
  apt-get install -y ca-certificates curl
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  # shellcheck source=/dev/null
  codename=$(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}")
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $codename stable" \
    >/etc/apt/sources.list.d/docker.list
  apt-get update
  apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
fi

# 3. Compose stack
if [[ ! -f secrets.env ]]; then
  echo "secrets.env missing: copy secrets.env.example, fill it, chmod 600, rerun" >&2
  exit 1
fi
[[ $(stat -c %a secrets.env) == 600 ]] || { echo "secrets.env must be mode 600" >&2; exit 1; }
docker compose --env-file secrets.env up -d
docker compose --env-file secrets.env ps
free -m
