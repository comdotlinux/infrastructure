# k3s on arm-1

`stacks/k3s` installs single-node k3s on arm-1 and upgrades it. Status: planned and
applied through Digger on a pull request (2026-12-13), tested with stubs
(`stacks/k3s/install-k3s.test.sh`). The install has run; an upgrade has not.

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
2. Downloads `install.sh` from the k3s repository at the pinned tag and checks it
   against its pinned SHA-256. Then downloads `k3s-arm64` of that release next to
   `/usr/local/bin/k3s` and checks it the same way; skipped when the installed binary
   already has that sum. A wrong sum stops the script before anything has changed.
3. Firewall: the three rules below, in the running rules and in
   `/etc/iptables/rules.v4`.
4. Writes `/etc/rancher/k3s/config.yaml` and the Traefik setting, and renames the new
   binary into place.
5. Runs the installer with `INSTALL_K3S_SKIP_DOWNLOAD=true` (it uses the checked
   binary) and `INSTALL_K3S_FORCE_RESTART=true` (a changed config takes effect). It
   writes the `k3s` systemd service and restarts k3s.
6. Waits until the node reports the pinned version (`kubeletVersion`) and `Ready`,
   then until the `traefik` service is `ClusterIP` (it may briefly have another type
   before the setting is applied); then fails if `kube-system` has a `LoadBalancer`
   or `NodePort` service. Each wait: 60 tries, 5 seconds apart; every `kubectl` call
   has a 10-second request timeout. A failing command prints
   `install-k3s: failed at line <n>`, counted from the first line sent on stdin.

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
`HelmChartConfig` with `service.spec.type: ClusterIP`. k3s `v1.37.3+k3s1` bundles the
chart `traefik-42.4.101+up42.4.1` (`manifests/traefik.yaml` at that tag, image
`traefik:3.7.19`). Its `templates/_service.tpl` copies `service.spec` into the
Service, and its `values.yaml` sets `service.spec.type: LoadBalancer`.

The API server keeps its default bind address, `0.0.0.0`: pods reach it on the node
address. Port 6443 stays closed to the internet by two layers: the OCI security list
in `stacks/oci` allows only port 22 inbound, and the host firewall's INPUT REJECT. The
tunnel reaches the API on `localhost:6443`.

NodePorts and hostPorts: the layer that keeps them off the internet is the **OCI
security list**. The host firewall does not reliably: kube-proxy puts its
`KUBE-FORWARD` chain at the top of `FORWARD`, and that chain accepts NodePort traffic
(it carries kube-proxy's masquerade mark) before the REJECT line is reached
(`pkg/proxy/iptables/proxier.go`, Kubernetes v1.37.3). hostPort traffic from outside
has no such mark and stops at the REJECT, because the rules below accept only
replies towards pods. The script's check keeps `kube-system` free of `NodePort` and
`LoadBalancer` services; other namespaces are not checked.

## Firewall

arm-1's firewall (iptables-nft, saved in `/etc/iptables/rules.v4`) ends the `INPUT`
and `FORWARD` chains with `-j REJECT --reject-with icmp-host-prohibited`. Without
exceptions it would drop pod traffic. The script adds exactly these rules, each
directly above the REJECT line of its chain, written as `iptables -S` prints them:

```text
-A INPUT -s 10.42.0.0/16 -i cni0 -j ACCEPT
-A FORWARD -s 10.42.0.0/16 -i cni0 -j ACCEPT
-A FORWARD -d 10.42.0.0/16 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
```

- `10.42.0.0/16` is k3s's default pod network; `cni0` is the pod bridge. k3s writes a
  flannel CNI config without a bridge name (`pkg/agent/flannel/setup_linux.go`), the
  flannel CNI plugin delegates to the `bridge` plugin, and that plugin's default
  bridge is `cni0`.
- INPUT: pods to the node (API server through the `kubernetes` service, kubelet).
- FORWARD from `cni0`: pods to pods, to services (CoreDNS included) and to the
  internet. With bridge netfilter, which k3s turns on, traffic between two pods on the
  bridge passes `FORWARD` with `cni0` as its input interface.
- FORWARD to pods: only replies to connections that pods opened (`RELATED,ESTABLISHED`).
  A new connection towards a pod from anywhere else, such as a hostPort or a Docker
  container, does not match and reaches the REJECT.
- Replies to the node's own connections into pods come in on `INPUT` from `cni0`.

None of the rules opens a port to the internet. flannel's own `FLANNEL-FWD` chain
also accepts `10.42.0.0/16` traffic, but flannel appends its jump to `FORWARD`, below
the REJECT, so it never sees a packet (`pkg/trafficmngr/iptables/iptables.go`,
flannel v0.28.11).

- **Running rules**: rule by rule, each checked with `iptables -C` and inserted with
  `iptables -I` at the position of the REJECT line. Docker's chains stay as they are.
- **`rules.v4`**: edited in place after a copy, `rules.v4.bak-<time>`, only when a
  rule is missing. The file is never loaded wholesale: Docker adds its own chains at
  runtime.
- The script checks first that each chain has exactly one REJECT line in the running
  rules and in the file. Otherwise it stops and changes nothing.
- The self-test also runs the firewall part against real iptables in a private
  network namespace when the machine allows it.

The k3s documentation for ufw and firewalld also trusts `10.43.0.0/16`, the service
network, as a source. These rules do not: service addresses are translated to pod
addresses before the filter rules see the packets. If pods cannot reach services,
that rule is the first suspect.

The pinned k3s `install.sh`, before it starts k3s, reloads the running rules from
`iptables-save` without the `KUBE-` and flannel lines (`service_enable_and_start`,
lines 1191 to 1195 at that tag; `k3s-killall.sh` has a similar line). That keeps the
rules above and Docker's chains.

## Kubeconfig for later stacks

`scripts/arm1-kube.sh`, for `stacks/platform` ([platform.md](platform.md)) and the
stacks after it.
Tested with stubs (`scripts/arm1-kube.test.sh`) and run for the `stacks/platform` plan
and apply on 2026-12-13 ([platform.md](platform.md#tested)). The Digger job
runs it from `.trusted` only when the job's project is `platform`
(`fromJSON(inputs.spec).job.projectName`). No kubeconfig is stored in state, outputs
or GitHub secrets.

1. It starts `cloudflared access tcp --hostname <kube hostname> --url
   127.0.0.1:6443` in the background, for the rest of the job. cloudflared reads the
   service token from `TUNNEL_SERVICE_TOKEN_ID` and `TUNNEL_SERVICE_TOKEN_SECRET`;
   the SSH private key is removed from its environment. It fails if the port is
   taken, cloudflared stops, or the listener is not cloudflared's.
2. It reads `/etc/rancher/k3s/k3s.yaml` over `scripts/arm1-ssh.sh` (`sudo -n cat`)
   into `$RUNNER_TEMP/kubeconfig` (mode 600). The file's server is already
   `https://127.0.0.1:6443` and the certificate is valid for `127.0.0.1`, so it is used
   unchanged. It fails unless:
   - the file is printable ASCII and newlines only (YAML also breaks lines at CR,
     NEL, LS and PS);
   - each line, reduced to its indentation, list dash and key, gives exactly the layout
     k3s writes: `clientaccess.WriteClientKubeConfig` in
     `pkg/clientaccess/kubeconfig.go` (k3s v1.37.3+k3s1), through client-go's
     `clientcmd.WriteToFile`, with one cluster, one context and one user and no
     `preferences`. The layout (key names only) was confirmed against arm-1's
     `k3s.yaml` on 2026-12-13;
   - no value has flow style, quotes, anchors,
     aliases, tags, block scalars or comments;
   - the `server` value is exactly `https://127.0.0.1:6443` and the CA line
     has a base64 value.

   So `exec`, `auth-provider`, `token`, `tokenFile`, `proxy-url`, `tls-server-name`,
   `insecure-skip-tls-verify`, the file path forms, a second cluster, context or user,
   and keys moved to another block are refused: in a kubeconfig changed by root on
   arm-1 they would make client-go in the helm provider run a program, skip the CA
   or use another server on the runner, next to the job's secrets. The errors are
   fixed messages without file content. A k3s release that writes another layout
   makes the step fail with "the kubeconfig does not have the layout k3s writes"
   until the skeleton in the script is updated.
3. It appends `KUBECONFIG` and `KUBE_CONFIG_PATH` (the path, not the content) to
   `$GITHUB_ENV`.

- The kubeconfig holds the k3s admin client certificate: the job is cluster admin. It
  stays a file on the GitHub-hosted runner, discarded after the job, never in a
  variable, an argument, the log, a plan or the state.
- Kubernetes TLS runs end to end, checked against the cluster CA; the tunnel carries
  it as TCP. Only the Access service token opens the tunnel.
- Post-quantum: `access tcp` connects to Cloudflare's edge with Go's default TLS
  settings (cloudflared 2026.12.0, `carrier/websocket.go`), which offer the hybrid
  `X25519MLKEM768` first and fall back to classical key agreement. No flag requires
  it, unlike the tunnel's `--post-quantum`.
- Its output names neither the host nor the kubeconfig; cloudflared and ssh messages
  go to `$RUNNER_TEMP/arm1-kube.log` (mode 600), which is never printed.

`stacks/k3s` itself does not need it.

## What is public

The plan comment shows the resource, the version, the two pinned sums, the script's
hash and `kube_hostname = (sensitive value)`. Because `KUBE_HOSTNAME` is sensitive,
the apply shows `(output suppressed due to sensitive value in config)` for the
provisioner; with `-concise` it shows nothing. On failure, the error shows the
provisioner's command text and one fixed line.

What ssh and the script print goes to `$RUNNER_TEMP/k3s-install.log` on the runner.
The step `k3s install log` prints only its lines that start with `install-k3s:`,
`firewall:` or the installer's `[INFO]`, `[WARN]` or `[ERROR]`, each followed by a
space (no message of the pinned `install.sh` names a host or address for a server
install), never ssh, cloudflared or sudo messages,
which can name the host, the team domain or the host key. The script prints no node
token, kubeconfig or hostname. The full output of the script stays in
`/var/log/k3s-install.log` on arm-1; ssh and cloudflared messages exist only in the
runner's file and are gone with the runner.

## Before the first plan

`bootstrap/arm-1` applied, `vm-env.sh cloudflared`, `github-env.sh push` and
`github-env.sh rotate-key` run ([bootstrap.md](bootstrap.md#steps-in-order)): the
plan fails without `ARM1_KUBE_HOSTNAME`, the apply without the other `ARM1_*`
secrets.

## Tested

On 2026-12-13, through Digger on a pull request:

- k3s v1.37.3+k3s1 installed; the node is Ready at that version.
- Traefik is a ClusterIP service; no service of type LoadBalancer or NodePort.
- The three firewall rules are in the running rules and in the saved rules file.
- From outside, ports 6443, 10250, 80, 443 and one port in the NodePort range are
  closed.
- `scripts/arm1-ssh.sh` from a GitHub-hosted runner through the tunnel.
- `scripts/arm1-kube.sh`: the k3s API through the tunnel for the `stacks/platform`
  plan and apply, after the layout fix ([platform.md](platform.md#tested)).
- The apply log held no OCIDs, no hostnames and no `Refreshing state` lines.

## Not yet tested

- A k3s upgrade by a version bump.
- Whether `cloudflared access tcp` negotiated the hybrid post-quantum key exchange.
- Workloads in the cluster. Pod-to-service traffic under the narrowed rules is so far
  shown only by the system pods running: CoreDNS, metrics-server, Traefik and
  local-path-provisioner. Not checked: that `cni0` is the bridge name on arm-1.
- That GitHub masks every line of the multi-line `ARM1_SSH_PRIVATE_KEY` in the log.
