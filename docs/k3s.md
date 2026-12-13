# k3s on arm-1

`stacks/k3s` installs single-node k3s on arm-1 and upgrades it. Status: written,
tested with stubs (`stacks/k3s/install-k3s.test.sh`); not yet run. Nothing below has
run against arm-1.

## How it runs

The stack has one resource, `terraform_data.k3s`. Its `local-exec` provisioner pipes
`stacks/k3s/install-k3s.sh` to `sudo -n bash -s` on arm-1 through
`scripts/arm1-ssh.sh`, over the `arm-1-ci` tunnel and Access
([bootstrap.md](bootstrap.md#bootstraparm-1)). OpenTofu's own SSH connection cannot
use cloudflared as a proxy command, so it is not used.

The inputs (version, two SHA-256 sums, Kubernetes hostname) go to the VM on stdin, on
one line before the script: never on a command line. The resource is replaced, and
the script runs again, when the version, a sum, the script or the hostname changes.

`install-k3s.sh`, as root on arm-1, in this order:

1. Checks its inputs and that the machine is arm64.
2. Firewall: the three rules below, in the running rules and in
   `/etc/iptables/rules.v4`.
3. Writes `/etc/rancher/k3s/config.yaml` and the Traefik setting.
4. Downloads `k3s-arm64` of the pinned release next to `/usr/local/bin/k3s`, checks
   it against the pinned SHA-256 and renames it into place. Skipped when the binary
   already has that sum.
5. Downloads `install.sh` from the k3s repository at the same tag, checks it against
   its pinned SHA-256 and runs it with `INSTALL_K3S_SKIP_DOWNLOAD=true` (it uses the
   checked binary) and `INSTALL_K3S_FORCE_RESTART=true` (a changed config takes
   effect). It writes the `k3s` systemd service and restarts k3s.
6. Waits for the node to be `Ready` (60 tries).

Pins in `stacks/k3s/main.tf`: k3s `v1.37.3+k3s1` (stable channel on 2026-12-13). The
binary's sum is the `k3s-arm64` line of the release's `sha256sum-arm64.txt`, equal
to the hash of the downloaded file. The installer's sum is the hash of `install.sh`
downloaded at that tag.

## Upgrade

Change `k3s_version`, `k3s_arm64_sha256` and `installer_sha256` in
`stacks/k3s/main.tf` in a pull request. The plan shows the resource replaced with the
new version; the apply runs the script again, which replaces the binary and restarts
k3s in place. Data stays in `/var/lib/rancher/k3s` on the boot disk.

## No destroy path

There is none, on purpose. `tofu destroy` only removes `terraform_data.k3s` from the
state; k3s keeps running on arm-1. To remove k3s, run `/usr/local/bin/k3s-uninstall.sh`
on arm-1 by hand.

## Server configuration

`/etc/rancher/k3s/config.yaml`, mode 600:

| Setting                                         | Why                                                                                           |
| ----------------------------------------------- | --------------------------------------------------------------------------------------------- |
| `tls-san`: the Kubernetes hostname, `127.0.0.1` | the API certificate is valid through the tunnel hostname and a local listener on a runner     |
| `write-kubeconfig-mode: "0600"`                 | the admin kubeconfig stays readable by root only                                              |
| `secrets-encryption: true`                      | Secrets are encrypted at rest in the datastore                                                |
| `disable: [servicelb]`                          | ServiceLB would bind ports 80 and 443 on the node's interfaces for every LoadBalancer service |
| Traefik kept, as a `ClusterIP` service          | ingress will come only through a cloudflared Deployment in the cluster, so no node port       |
| default flannel (VXLAN), default `local-path`   | one node; volumes on the existing boot disk, no new block volume                              |

Traefik is set by `/var/lib/rancher/k3s/server/manifests/traefik-config.yaml`, a
`HelmChartConfig` with `service.spec.type: ClusterIP` (the packaged Traefik chart
42.4.1 takes the service type under `service.spec`).

The API server keeps its default bind address, `0.0.0.0`: pods reach it on the node
address. Port 6443 stays closed to the internet by two layers: the OCI security list
in `stacks/oci` allows only port 22 inbound, and the host firewall rejects everything
else that is not allowed explicitly. The tunnel reaches the API on `localhost:6443`.

## Firewall

arm-1's firewall (iptables-nft, saved in `/etc/iptables/rules.v4`) ends the `INPUT`
and `FORWARD` chains with `-j REJECT --reject-with icmp-host-prohibited`. Without
exceptions it would drop pod traffic. The script adds exactly these rules, each
directly above the REJECT line of its chain:

```text
-A INPUT -s 10.42.0.0/16 -j ACCEPT      pods to the node: API server, kubelet, DNS
-A FORWARD -s 10.42.0.0/16 -j ACCEPT    pods to pods and to the internet
-A FORWARD -d 10.42.0.0/16 -j ACCEPT    replies and service traffic to pods
```

`10.42.0.0/16` is k3s's default pod network. None of the rules opens a port to the
internet.

- **Running rules**: rule by rule, each checked with `iptables -C` and inserted with
  `iptables -I` at the position of the REJECT line. Docker's chains stay as they are.
- **`rules.v4`**: edited in place after a copy, `rules.v4.bak-<time>`, only when a
  rule is missing. The file is never loaded wholesale: Docker adds its own chains at
  runtime.
- The script checks first that each chain has exactly one REJECT line in the running
  rules and in the file. Otherwise it stops and changes nothing.

The k3s documentation for ufw and firewalld also trusts `10.43.0.0/16`, the service
network, as a source. These rules do not: service addresses are translated to pod
addresses before the filter rules see the packets. If pods cannot reach services,
that rule is the first suspect.

The k3s installer, before it restarts k3s, reloads the running rules from
`iptables-save` without the `KUBE-` and flannel lines. That keeps the rules above and
Docker's chains; it is k3s's own behaviour on every install and upgrade.

## Kubeconfig for later stacks

Not built yet; the plan for `stacks/platform` and the stacks after it. No kubeconfig
is stored in state, outputs or GitHub secrets. A job reads
`/etc/rancher/k3s/k3s.yaml` over `scripts/arm1-ssh.sh` (`sudo -n cat`) into a file
under `$RUNNER_TEMP` (mode 600), and starts
`cloudflared access tcp --hostname <kube hostname> --url 127.0.0.1:6443` in the
background. The file's server is already `https://127.0.0.1:6443`, and the certificate
is valid for `127.0.0.1`, so it works unchanged with the kubernetes and helm
providers. `stacks/k3s` itself does not need it.

## What is public

The plan comment shows the resource, the version, the two pinned sums, the script's
hash and `kube_hostname = (sensitive value)`. The apply comment shows one fixed line
from the provisioner. What ssh and the script print goes to
`$RUNNER_TEMP/k3s-install.log`, which the step `k3s install log` prints into the
public job log, with GitHub masking the secret values. The script prints no node
token, kubeconfig or hostname, and keeps a copy of its output in
`/var/log/k3s-install.log` on arm-1.

## Before the first plan

`bootstrap/arm-1` applied, `vm-env.sh cloudflared`, `github-env.sh push` and
`github-env.sh rotate-key` run ([bootstrap.md](bootstrap.md#steps-in-order)): the
plan fails without `ARM1_KUBE_HOSTNAME`, the apply without the other `ARM1_*`
secrets.

## Not yet tested

- Anything on arm-1: the firewall change, the install, the config, the node.
- SSH from a GitHub runner through the tunnel (OpenSSH 9.6 on `ubuntu-24.04`).
- Whether pods reach services without a rule for `10.43.0.0/16`.
- That GitHub masks every line of the multi-line `ARM1_SSH_PRIVATE_KEY` in the log.
