# Database platform

`stacks/platform` installs the operators that the authentik database will need into
the k3s cluster on arm-1 ([k3s.md](k3s.md)), as Helm releases. Status: written,
tested offline (`tofu validate`, the `scripts/arm1-kube.sh` self-test); not yet
applied.

## What it installs

| Release               | Namespace      | Chart                                                 | Version                      |
| --------------------- | -------------- | ----------------------------------------------------- | ---------------------------- |
| `cert-manager`        | `cert-manager` | `oci://quay.io/jetstack/charts/cert-manager`          | `v1.21.3`                    |
| `cnpg`                | `cnpg-system`  | `cloudnative-pg` from `cloudnative-pg.github.io`      | `0.30.0` (operator `1.31.0`) |
| `plugin-barman-cloud` | `cnpg-system`  | `plugin-barman-cloud` from `cloudnative-pg.github.io` | `0.9.0` (plugin `v0.16.0`)   |

- Newest stable releases on 2026-12-13. Every image has a `linux/arm64` build; each
  chart's `kubeVersion` allows Kubernetes 1.37.
- **cert-manager** is there because the Barman Cloud Plugin requires it: the plugin
  chart creates an `Issuer` and two `Certificate`s for the TLS between the operator and
  the plugin. Its CRDs are installed by the chart and kept on uninstall.
  cert-manager 1.21 lists Kubernetes 1.33 to 1.36 as supported; no stable release
  lists 1.37 yet (1.22 is in beta). It is expected to work, but that is not tested
  upstream.
- **CloudNativePG** 1.31 supports Kubernetes 1.35 to 1.37 and PostgreSQL 15 to 19.
  It is the last minor release with the built-in Barman Cloud support; backups go
  through the plugin from the start.
- **Barman Cloud Plugin**: installed with its Helm chart, the documented default, in
  the operator's namespace, as its documentation requires. It needs CloudNativePG 1.30
  or newer.
- One replica each, no pod disruption budget. Small requests and memory limits for one
  node; no CPU limits. Every service is `ClusterIP`; no `NodePort`, `LoadBalancer`,
  `hostPort` or `hostNetwork` (checked by rendering the charts with these values).
- Not in this stack: a database cluster, an object store, credentials. They come with
  `stacks/authentik` (planned).

Order: the plugin's release depends on cert-manager. In `digger.yml` the project
`platform` has `depends_on: [k3s]`: when one pull request changes both, Digger runs
`k3s` first. It does not run `k3s` otherwise; the cluster must exist before the first
`platform` plan.

Upgrade: change a version in `stacks/platform/main.tf` in a pull request. The plan
shows the release updated; the apply upgrades it with `helm upgrade`. Chart versions
are pinned, but the charts are not checked by digest or signature.

## How the job reaches the Kubernetes API

The Digger job runs `scripts/arm1-kube.sh` (from the default branch) only when the job's
project is `platform` (`fromJSON(inputs.spec).job.projectName`):

1. It starts `cloudflared access tcp --hostname <kube hostname> --url 127.0.0.1:6443`
   in the background. cloudflared reads the Access service token from
   `TUNNEL_SERVICE_TOKEN_ID` and `TUNNEL_SERVICE_TOKEN_SECRET`; the SSH private key is
   removed from its environment. The route on the other side is the `arm-1-ci`
   tunnel's `tcp://localhost:6443` ([bootstrap.md](bootstrap.md#bootstraparm-1)).
   The script fails if the port is already taken or cloudflared stops.
2. It reads `/etc/rancher/k3s/k3s.yaml` over `scripts/arm1-ssh.sh` with `sudo -n cat`
   into `$RUNNER_TEMP/kubeconfig`, mode 600. k3s writes the server as
   `https://127.0.0.1:6443`, and the API certificate is valid for `127.0.0.1`
   (`tls-san`), so the file is used unchanged. The script fails unless it has exactly
   one server, that one, a `certificate-authority-data` and no
   `insecure-skip-tls-verify`.
3. It appends `KUBECONFIG` and `KUBE_CONFIG_PATH` (the path) to `$GITHUB_ENV`. The helm
   provider reads `KUBE_CONFIG_PATH`; its `provider` block is empty.

Security properties:

- The kubeconfig holds k3s's admin client certificate: whoever runs the job is
  cluster admin for that job. It is a file under `$RUNNER_TEMP`, on a GitHub-hosted
  runner that is discarded after the job. It never goes into a variable, an argument,
  the log, the plan, the state or an artifact.
- The API's TLS is end to end between the helm provider and the API server, verified
  against the cluster CA from the kubeconfig; the tunnel carries it as TCP.
- The tunnel opens only with the Access service token, and cloudflared on arm-1 checks
  that token too. No port on arm-1 is opened.
- Post-quantum: the `access tcp` client connects to Cloudflare's edge with Go's default
  TLS settings (cloudflared 2026.12.0, `carrier/websocket.go`: no `TLSClientConfig`
  of its own), which offer the hybrid `X25519MLKEM768` first and fall back to
  classical key agreement. It has no flag to require it, unlike the tunnel's
  `--post-quantum`. arm-1's tunnel runs with `--post-quantum`.
- What the script prints names neither the host nor the kubeconfig. cloudflared and ssh
  messages go to `$RUNNER_TEMP/arm1-kube.log`, which is never printed.
- The step runs for the `platform` project only; the `ARM1_*` secrets reach the Digger
  step of every project, as before ([pipeline.md](pipeline.md#projects)).

## What is public

The plan comment shows each release's name, namespace, chart, version and values
(replicas and resources): no identifier and no secret. The helm provider stores the
release's values and metadata in the state, which is encrypted.

## First plan

The workflow file comes from the pull request's branch, but `arm1-kube.sh` from the
default branch. Until the script is on `main`, the step fails with "scripts/arm1-kube.sh
is not on the default branch yet", and so does a `platform` plan. `stacks/k3s` avoided
this because `arm1-ssh.sh` was merged with `bootstrap/arm-1` first.

## PostgreSQL version for the database

For `stacks/authentik` (planned): CloudNativePG publishes PostgreSQL 19 images
(`ghcr.io/cloudnative-pg/postgresql:19.0-standard-trixie`, with `linux/arm64`), but
authentik 2026.11 documents PostgreSQL 14 to 18. The newest major both support is 18.

## Not yet tested

- Anything against the cluster: the plan, the install, the releases running.
- `scripts/arm1-kube.sh` against the real tunnel and API (offline self-test only).
- That cloudflared keeps running between the step that starts it and the Digger step.
- cert-manager on Kubernetes 1.37.
