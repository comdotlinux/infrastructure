# Database platform

`stacks/platform` installs the operators that the authentik database will need into
the k3s cluster on arm-1 ([k3s.md](k3s.md)), as Helm releases. Status: planned and
applied through Digger on a pull request (2026-12-13): "Apply complete! Resources: 3
added, 0 changed, 0 destroyed." What was checked: [Tested](#tested).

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
  `stacks/authentik` ([authentik.md](authentik.md), not yet applied).

Order: the plugin's release depends on cert-manager. In `digger.yml` the project
`platform` has `depends_on: [k3s]`: when one pull request changes both, Digger runs
`k3s` first. It does not run `k3s` otherwise; the cluster must exist before the first
`platform` plan.

Upgrade: change a version in `stacks/platform/main.tf` in a pull request. The plan
shows the release updated; the apply upgrades it with `helm upgrade`. For
cert-manager, change the digest with the version ([Chart integrity](#chart-integrity)).

## How the job reaches the Kubernetes API

For the `platform` project only, the Digger job runs `scripts/arm1-kube.sh` from the
default branch before the Digger step: `cloudflared access tcp` to `127.0.0.1:6443`,
the k3s kubeconfig copied over SSH into a mode 600 file under `$RUNNER_TEMP` and
checked against the layout k3s writes, and `KUBE_CONFIG_PATH` for the helm provider,
whose `provider` block is empty. Steps, checks and security properties:
[k3s.md](k3s.md#kubeconfig-for-later-stacks).

The kubeconfig holds k3s's admin client certificate, so the job is cluster admin.
The script keeps the file out of the log, arguments and `$GITHUB_ENV`. It stays out
of the plan, the state and the pull request comments only as long as the stack code
does not read it: OpenTofu code in a pull request runs with the same file on the
same runner. Before approving a `platform` run, the owner checks the diff for
`file(`, `external`, `local_file`, `local-exec`, and for an `exec` block in the
helm provider configuration.

## What is public

The plan comment shows each release's name, namespace, chart, version and values
(replicas and resources): no identifier and no secret. The helm provider stores the
release's values and metadata in the state, which is encrypted.

## Chart integrity

- cert-manager comes from an OCI registry and is pinned by digest:
  `chart = "cert-manager@sha256:e482675aec32862d323a9218293ff7de81192337998615e4378c56498473f240"`,
  with `version = "v1.21.3"` kept. Helm (v3.20.2 in helm provider 3.3.0,
  `pkg/registry/client.go`, `ValidateReference`) pulls by digest and fails with
  "chart reference digest mismatch" if the tag `v1.21.3` points elsewhere.
- The two CloudNativePG charts come from a classic Helm repository, which cannot be
  pinned by digest in `helm_release`. Their archives on 2026-12-13, equal to the
  `digest` in the repository's `index.yaml`:
  - `cloudnative-pg-0.30.0.tgz`:
    `993da831f6ef8dd38b8d22da88a4c21fc4d5a520c02a1ceee4cde4f593e77c3c`
  - `plugin-barman-cloud-0.9.0.tgz`:
    `7fb78e89f25c18737e5649ae3c5e840065052f89757d541eaf310a1706ebd7dd`

## PostgreSQL version for the database

For `stacks/authentik` ([authentik.md](authentik.md)): CloudNativePG publishes PostgreSQL 19 images
(`ghcr.io/cloudnative-pg/postgresql:19.0-standard-trixie`, with `linux/arm64`), but
authentik 2026.11 documents PostgreSQL 14 to 18. The newest major both support is 18.

## Tested

On 2026-12-13, through Digger on a pull request:

- The first plan failed closed at the kube step: "the kubeconfig does not have the
  layout k3s writes". The layout taken from the k3s source had a `preferences:`
  line that the real `k3s.yaml` lacks; fixed in the script, confirmed against the
  VM by key names only. The second plan ("3 to add, 0 to change, 0 to destroy") and
  the apply then succeeded. The kube step logged
  `arm1-kube.sh: Kubernetes API on 127.0.0.1:6443, kubeconfig in $RUNNER_TEMP`.
- The helm provider pulled the digest-pinned cert-manager chart.
- On the node afterwards: the pods `cert-manager`, `cert-manager-cainjector`,
  `cert-manager-webhook`, `cnpg-cloudnative-pg` and `plugin-barman-cloud` Running;
  the certificates `barman-cloud-client` and `barman-cloud-server` Ready; no Service
  other than `ClusterIP`; no PersistentVolume or claim; no pod with `hostNetwork` or
  a `hostPort`. From outside, ports 6443, 10250, 80 and 443 closed.
- cert-manager v1.21.3 runs on Kubernetes 1.37.3, beyond its upstream test matrix,
  which ends at 1.36.
- The public logs of both runs held no OCID, hostname, key material or kubeconfig
  field.

## Not yet tested

- A chart upgrade by a version bump.
- A database cluster and backups ([authentik.md](authentik.md), not yet applied).
- Whether `cloudflared access tcp` negotiated the hybrid post-quantum key exchange
  with Cloudflare's edge.
