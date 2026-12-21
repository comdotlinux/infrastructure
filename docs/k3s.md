# k3s on arm-1

`stacks/k3s` installs single-node k3s on arm-1 and upgrades it. Status: planned and
applied through Digger on a pull request (2026-12-13), tested with stubs
(`stacks/k3s/install-k3s.test.sh`). The install has run; an upgrade has not.
It also installs containerd's default AppArmor profile in its v2.3.8 form: written
and applied through Digger on a pull request (2026-12-14) ([below](#apparmor-profile-for-containers)).

## How it runs

The stack has two resources: `terraform_data.k3s`, described here, and
`terraform_data.containerd_apparmor`
([AppArmor profile for containers](#apparmor-profile-for-containers)).
The `local-exec` provisioner of `terraform_data.k3s` pipes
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
in `stacks/oci` allows no inbound TCP, and the host firewall's INPUT REJECT. The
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

## AppArmor profile for containers

Status: written and tested offline (`stacks/k3s/apparmor-profile.test.sh`, a local
apply with a stubbed SSH command, the profile parsed by Ubuntu 26.04's
`apparmor_parser` 5.0.2); applied through Digger on a pull request (2026-12-14): loaded in enforce mode, CloudNativePG postgres starts with it.

### Why

- On arm-1's Ubuntu 26.04 kernel with `kernel.apparmor_restrict_unprivileged_unconfined=1`,
  runc's switch to the container profile becomes a stack: the container's processes
  carry the label `cri-containerd.apparmor.d//&unconfined`
  ([containerd#14485](https://github.com/containerd/containerd/issues/14485),
  [Launchpad 2172640](https://bugs.launchpad.net/ubuntu/+source/linux/+bug/2172640)).
- k3s v1.37.3+k3s1 bundles containerd v2.3.7-k3s1, whose `contrib/apparmor` is the
  same as upstream v2.3.7 (both files compared at k3s-io/containerd commit
  `605c492164bf52dfbf3fb1c9a2388f2483579f77`). Its default profile allows signals and ptrace only with
  `peer=cri-containerd.apparmor.d`, so processes of one container cannot signal each
  other. Seen on arm-1: CloudNativePG's postgres failed with `pg_ctl: could not send
  stop signal: Permission denied`, and authentik failed its startup probes.
- Fixed upstream by [containerd#14487](https://github.com/containerd/containerd/pull/14487), backported to 2.3 in
  [#14590](https://github.com/containerd/containerd/pull/14590) and released in containerd v2.3.8. k3s takes it in its next
  release cycle, with no release before that
  ([k3s#15079](https://github.com/k3s-io/k3s/issues/15079)).
- The sysctl stays at `1`. Setting it to `0` would weaken Ubuntu's restriction on
  unprivileged user namespaces for the whole host; the owner decided against it.

### The profile

`stacks/k3s/cri-containerd.apparmor.d` is `defaultTemplate` from
`contrib/apparmor/template.go` at containerd v2.3.8 (tag commit
[`016b29729935b9c36a2c20a88ec3a648f8550e2f`](https://github.com/containerd/containerd/blob/016b29729935b9c36a2c20a88ec3a648f8550e2f/contrib/apparmor/template.go)), rendered with Go's
`text/template` and the values `loadData` in that file would use on arm-1:

| Field           | Value                          | Why                                                                                           |
| --------------- | ------------------------------ | --------------------------------------------------------------------------------------------- |
| `Name`          | `cri-containerd.apparmor.d`    | `appArmorDefaultProfileName` in `internal/cri/sputil/securityprofile_linux.go`                |
| `Abi`           | `abi/3.0`                      | set when `/etc/apparmor.d/abi/3.0` exists; Ubuntu 26.04's `apparmor` 5.0.2 package ships it   |
| `Imports`       | `#include <tunables/global>`   | `/etc/apparmor.d/tunables/global` exists (same package); otherwise `@{PROC}=/proc/`           |
| `InnerImports`  | `#include <abstractions/base>` | `/etc/apparmor.d/abstractions/base` exists (same package)                                     |
| `DaemonProfile` | `unconfined`                   | containerd's own `/proc/self/attr/current`; k3s's containerd runs unconfined                  |
| `RootlessKit`   | empty                          | set only when `rootlesskit` is on containerd's `PATH`; it only adds a `signal (receive)` rule |

No condition in the template depends on the parser or kernel version: the `abi` line
depends on a file. `apparmor-profile.sh` checks that the three files exist on arm-1
before it changes anything. `DaemonProfile` and `RootlessKit` were not checked on
arm-1.

Difference to v2.3.7 (tag commit
[`6f589cf13dc01a5b493911355427e05b2ff005d7`](https://github.com/containerd/containerd/blob/6f589cf13dc01a5b493911355427e05b2ff005d7/contrib/apparmor/template.go)), rendered with the same
values:

```diff
@@ network @@
   network,
+  # Disallow AF_ALG (Linux kernel crypto API); see https://copy.fail/
+  deny network alg,
+  # Disallow AF_VSOCK to prevent host/guest communication.
+  deny network vsock,
   capability,
@@ signal @@
   signal (send,receive) peer=cri-containerd.apparmor.d,
+  # With kernel.apparmor_restrict_unprivileged_unconfined=1, an unprivileged
+  # profile change is converted to stacking, producing "cri-containerd.apparmor.d//&unconfined".
+  # Allow signals to peers with this stacked label as well.
+  signal (send,receive) peer=cri-containerd.apparmor.d//&unconfined,
@@ ptrace @@
   ptrace (trace,tracedby,read,readby) peer=cri-containerd.apparmor.d,
+  # Same stacked-label peer as the signal rule above.
+  ptrace (trace,tracedby,read,readby) peer=cri-containerd.apparmor.d//&unconfined,
```

- The two stacked-peer rules are the fix.
- The two `deny network` rules are a second change in v2.3.8
  ([#14680](https://github.com/containerd/containerd/pull/14680)): containers can no longer open `AF_ALG` (kernel crypto
  API) or `AF_VSOCK` sockets. k3s will ship them with containerd v2.3.8 too. None of
  the workloads planned here is known to use either family; not tested.
- Ubuntu 26.04's `apparmor_parser` 5.0.2 (`5.0.2-0ubuntu1~26.04.1`) parses both
  renderings (`apparmor_parser -Q -K -S`). Compiled against the `abi/3.0` feature set
  the two give different policy, so the new rules are not dropped.

### How it is installed

`terraform_data.containerd_apparmor` holds the full profile text and the hash of
`apparmor-profile.sh` in `triggers_replace`. The plan comment shows the whole profile
when it is first created and the changed lines after an edit; a change to either
replaces the resource and runs the script again. Its `local-exec` provisioner works
like the k3s one: one line with `PROFILE_B64` and `PROFILE_SHA256`, then the script,
piped to `sudo -n bash -s` on arm-1 through `scripts/arm1-ssh.sh`.

`apparmor-profile.sh`, as root on arm-1:

1. Decodes the profile and checks it against `PROFILE_SHA256` and its profile line.
2. Checks that the three files of the table above exist, that AppArmor is enabled and
   that `apparmor_parser` is installed. Otherwise it stops and changes nothing.
3. Writes `/etc/apparmor.d/cri-containerd.apparmor.d`, root:root, mode 644, through a
   new file in `/etc` and a rename, only when the content differs. The temporary file
   is never in `/etc/apparmor.d`, which `apparmor.service` loads in full at boot.
4. Runs `apparmor_parser -r` on it and checks that
   `/sys/kernel/security/apparmor/profiles` lists `cri-containerd.apparmor.d (enforce)`.

It does not restart k3s or any pod. Its lines start with `apparmor:` and a space; the step
`k3s install log` prints only those from `$RUNNER_TEMP/k3s-apparmor.log`. The full
output stays in `/var/log/k3s-apparmor.log` on arm-1.

### Why it stays in force

- **k3s restarts**: containerd's `LoadDefaultProfile` returns without loading when
  `isLoaded` finds a profile of that name in `/sys/kernel/security/apparmor/profiles`
  ([`contrib/apparmor/apparmor.go`](https://github.com/containerd/containerd/blob/6f589cf13dc01a5b493911355427e05b2ff005d7/contrib/apparmor/apparmor.go) and
  `template.go`, v2.3.7). It runs for every container with the `RuntimeDefault`
  profile (`internal/cri/sputil/apparmor_linux.go`, k3s-io/containerd v2.3.7-k3s1).
  So once this profile is loaded, containerd uses it.
- **Boot**: `apparmor.service` runs `apparmor.systemd reload`, which loads every file in
  `/etc/apparmor.d`; the unit has `DefaultDependencies=no` and
  `Before=sysinit.target`
  ([`init/apparmor.service`](https://gitlab.com/apparmor/apparmor/-/blob/v5.0.2/init/apparmor.service),
  [`init/rc.apparmor.functions`](https://gitlab.com/apparmor/apparmor/-/blob/v5.0.2/init/rc.apparmor.functions),
  AppArmor v5.0.2). The k3s unit that the pinned `install.sh` writes does not set
  `DefaultDependencies=no`, so systemd orders it after `sysinit.target`
  ([systemd.service, Default Dependencies](https://www.freedesktop.org/software/systemd/man/latest/systemd.service.html#Default%20Dependencies)).
  The file is loaded before containerd starts.
- **Running containers**: `apparmor_parser -r` replaces the profile in the kernel.
  `aa_replace_profiles` marks the old version stale, and tasks confined by it switch
  to the new one when they next notice
  ([`security/apparmor/policy.c`](https://github.com/torvalds/linux/blob/v7.0/security/apparmor/policy.c),
  Linux v7.0). That this covers the stacked label of running containers is not
  tested; the steps below recreate the affected pods anyway.

### After the first apply

The owner, on arm-1 or with a kubeconfig
([laptop access](#owner-access-from-the-laptop-kubectl-lens)):

1. Delete the pod `authentik-db-1` in the namespace `authentik` (its database is
   still empty). CloudNativePG recreates it.
2. If the Cluster `authentik-db` stays unrecoverable, the owner decides whether to
   delete the Cluster and its PVC.
3. Restart the authentik deployments in the namespace `authentik`.
4. Run the Digger apply of the authentik pull request again.

### Removal

Once a k3s release bundles containerd v2.3.8 or later (its release notes name the
containerd version), removing the profile is the owner's call: a pull request removes
the resource, the profile and the script, and the owner removes
`/etc/apparmor.d/cri-containerd.apparmor.d` on arm-1 by hand (`tofu destroy` only
drops the resource from the state). The loaded profile stays until the next reboot;
after it, containerd loads its own. Until then this file shadows any later change to
containerd's template.

## Kubeconfig for later stacks

`scripts/arm1-kube.sh`, for `stacks/platform` ([platform.md](platform.md)) and the
stacks after it.
Tested with stubs (`scripts/arm1-kube.test.sh`) and run for the `stacks/platform` plan
and apply on 2026-12-13 ([platform.md](platform.md#tested)). The Digger job
runs it from `.trusted` only when the job's project directory is `stacks/platform` or
`stacks/authentik` (`.job.projectDir` of the spec, [pipeline.md](pipeline.md#projects)). No kubeconfig is stored in state, outputs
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

## Owner access from the laptop (kubectl, Lens)

Port 6443 stays closed; the API is reached through the owner's SSH session.
Both recipes call `scripts/arm1-kubeconfig.sh`, tested with stubs in
`scripts/arm1-kubeconfig.test.sh`.

1. `just arm1-kube-tunnel` copies `/etc/rancher/k3s/k3s.yaml` to `~/.kube/arm-1.yaml`
   (mode 600) if that file is missing, then forwards `127.0.0.1:6443` to the API until
   Ctrl-C; keep its terminal open. If local port 6443 is already in use, it says so
   and exits 0 without a second tunnel.
2. kubectl: `KUBECONFIG=~/.kube/arm-1.yaml kubectl get nodes`. Lens: add the
   kubeconfig file `~/.kube/arm-1.yaml`.
3. `just arm1-kubeconfig` copies the file again. Run it after k3s rotates its
   certificates (kubectl then reports an expired or unknown certificate).

The file is the k3s admin client certificate: cluster admin, never in the repository,
never printed. Its server is `https://127.0.0.1:6443`, valid for the certificate, so
it needs no edit; a copy with another server is refused. A failed copy keeps the
previous file. The file sits on the laptop disk: keep the disk encrypted.

## What is public

The plan comment shows the resource, the version, the two pinned sums, the script's
hash and `kube_hostname = (sensitive value)`; for the AppArmor resource, the
profile text and its script's hash. Because `KUBE_HOSTNAME` is sensitive,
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
- The AppArmor profile on arm-1: the apply, `apparmor_parser` against the real
  kernel, that the profile is loaded at boot before k3s starts, that running
  containers pick up the replaced profile, and that postgres and authentik start
  with it. Also not checked: containerd's `DaemonProfile` and `RootlessKit` values on
  arm-1, and that no workload needs `AF_ALG` or `AF_VSOCK` sockets.
