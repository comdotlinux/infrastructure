# authentik

`stacks/authentik` runs authentik in the k3s cluster on arm-1, on a CloudNativePG
PostgreSQL 18 cluster with backups to Oracle Object Storage, and publishes its login
page through a Cloudflare tunnel. Status: written, tested offline; not yet applied.

## What it creates

All in the namespace `authentik`, through the Digger project `authentik`
(`depends_on: [platform]`):

| Resource                               | What                                                                  |
| -------------------------------------- | --------------------------------------------------------------------- |
| `ObjectStore` `authentik-backups`      | Barman Cloud target `s3://authentik-backups/`, gzip, retention 7 days |
| `Cluster` `authentik-db`               | PostgreSQL 18, one instance, 5Gi `local-path`, no superuser Secret    |
| `ScheduledBackup` `authentik-db-daily` | base backup at 03:00 every day, the first one at once                 |
| Helm release `authentik`               | server and worker, one replica each, bundled PostgreSQL off           |
| `Deployment` `cloudflared`             | the `authentik` tunnel, `--post-quantum`                              |
| 3 `NetworkPolicy` objects              | ingress: default deny, server from cloudflared, database              |

Versions, newest stable on 2026-12-13:

- authentik 2026.11.0 (released 2026-12-03,
  <https://github.com/goauthentik/authentik/releases>), chart 2026.11.0 from
  `oci://ghcr.io/goauthentik/helm-charts`, pinned by its OCI digest; the chart layer
  is the same archive that `charts.goauthentik.io` lists (sha256 `7717d892...ef360`).
  The image `ghcr.io/goauthentik/server:2026.11.0` is pinned by digest and has
  `linux/arm64`. authentik has not needed Redis since 2025.10 (release notes 2025.10:
  "authentik no longer uses Redis at all"). The chart sets no `kubeVersion`;
  Kubernetes 1.37 is not tested upstream.
- PostgreSQL `ghcr.io/cloudnative-pg/postgresql:18.7-standard-trixie`, pinned by
  digest, `linux/arm64`. authentik 2026.11 documents PostgreSQL 14 to 18
  ([platform.md](platform.md#postgresql-version)).
- cloudflared 2026.12.0 (`docker.io/cloudflare/cloudflared`, pinned by digest,
  `linux/arm64`, runs as user 65532).

Not in this stack, and why:

- The namespace and every Secret: `bootstrap/arm-1/vm-env.sh authentik-secrets`
  makes them on the laptop and on arm-1, so no credential, no S3 endpoint and no
  hostname passes through GitHub, a variable or this stack's state
  ([bootstrap.md](bootstrap.md#secrets-for-authentik)). The stack references Secrets
  by name only and has no variable other than the state passphrase.
- The bucket, its lifecycle rule and the alarms: `bootstrap/state` (`backup.tf`);
  the CI user has no Object Storage or IAM rights.
- The tunnel, its route and DNS record: `bootstrap/arm-1` (`authentik.tf`).
- Outposts, Google sign-in, applications: step 6. The chart's service account and its
  Role (read and write Secrets and Deployments, for managed outposts) are off, so
  authentik has no Kubernetes API rights.

## Configuration

authentik reads everything from environment variables (`global.env`), and the chart
makes no Secret of its own (`authentik.enabled: false`):

- `AUTHENTIK_SECRET_KEY` from `authentik-secret-key`, `AUTHENTIK_WEB__BASE_URL` from
  `authentik-env`, both made by `vm-env.sh`. The base URL is required for an
  automated install (authentik docs, "Automated install").
- `AUTHENTIK_BOOTSTRAP_PASSWORD_HASH` from `authentik-bootstrap`, `optional: true`:
  read on the first start only, so the owner may delete that Secret afterwards.
- `AUTHENTIK_POSTGRESQL__NAME`, `__USER`, `__PASSWORD` from `authentik-db-app`, which
  CloudNativePG generates.
- `AUTHENTIK_POSTGRESQL__HOST=authentik-db-rw.authentik.svc` with
  `AUTHENTIK_POSTGRESQL__SSLMODE=verify-full` and the cluster CA from
  `authentik-db-ca` (only its `ca.crt`), mounted at `/postgres-ca`. CloudNativePG's
  server certificate names `<cluster>-rw.<namespace>.svc` (CloudNativePG docs,
  certificates).

No media volume: uploads (custom icons) are not used yet. If they are needed, a
`local-path` volume shared by server and worker comes first; never the backup bucket,
whose lifecycle rule deletes everything after 14 days.

## Backups

- **Target**: the bucket `authentik-backups` through Oracle's S3 compatibility API.
  The `ObjectStore` has no `endpointURL`, which the plugin allows (it is optional in
  `BarmanObjectStoreConfiguration`), because the endpoint holds the tenancy namespace
  and region. The sidecar gets it from `AWS_ENDPOINT_URL_S3`, read from the Secret
  `backup-s3`. botocore 1.43 (the plugin v0.16.0 sidecar pins boto3 and botocore
  1.43.126, Barman 3.20.1) uses path-style addressing for any configured endpoint
  unless `addressing_style` is `virtual` (`botocore/args.py`), and Barman sets none;
  Oracle's `<namespace>.compat.objectstorage` endpoint needs path style.
- **Keys and region**: `s3Credentials` points at `backup-s3`; Barman Cloud reads the
  Secret for every command.
- **Checksums**: `AWS_REQUEST_CHECKSUM_CALCULATION` and
  `AWS_RESPONSE_CHECKSUM_VALIDATION` set to `when_required`, the plugin docs'
  workaround for S3-compatible stores (plugin-barman-cloud issue #393).
- **Schedule and retention**: a base backup every day at 03:00, the first one when the
  `ScheduledBackup` is created; continuous WAL archiving; CloudNativePG deletes backups
  and WAL older than 7 days (`retentionPolicy: 7d`).

### Retention and the lifecycle rule

The bucket's lifecycle rule deletes every object older than 14 days. It is a backstop
for a broken retention, not the retention: it must stay longer than the retention
plus the interval between base backups (7 + 1 days), or it could delete WAL that the
oldest kept base backup needs. A lifecycle rule cannot tell whether a newer backup
exists. If archiving stops, nothing new arrives, and after 14 days the rule deletes the
last good backup. Alarm 1 ("no writes for 1 hour", by email) is what protects it: act
on it within days.

### WAL volume

PostgreSQL switches to a new 16 MB WAL segment at least every `archive_timeout`
(CloudNativePG default 5 minutes) when anything was written, so at most 288 segments a
day, 4.6 GB before compression. authentik writes to its database all the time (tasks
and cache live in PostgreSQL since 2025.10); a forced switch leaves most of a segment
empty, and gzip shrinks it to a small fraction. Not measured: check the bucket size
(StoredBytes in the OCI Console) one day after the first backup. Alarm 2 fires above
8 GiB; the quota is 10 GiB.

### When archiving fails

Archiving keeps WAL in `pg_wal` until it is archived, so nothing is lost, but `pg_wal`
grows on the boot disk: `local-path` does not enforce the 5Gi size, and the boot disk
has about 40 GB free. On alarm 1:

1. `k3s kubectl -n authentik get cluster authentik-db` and its conditions: the
   `ContinuousArchiving` condition says whether archiving works.
2. `k3s kubectl -n authentik logs authentik-db-1 -c plugin-barman-cloud` shows the
   error.
3. Usual causes: the key was rotated or deleted (run `vm-env.sh authentik-secrets`),
   the bucket hit the quota (alarm 2), or Oracle's endpoint is down (wait).
4. Watch the disk: `df -h /` on arm-1. Never delete files in `pg_wal` by hand: that
   corrupts the database. If the disk fills before archiving recovers, the owner
   decides whether to turn archiving off (losing point-in-time recovery until the next
   base backup) or to free space elsewhere.

## Ingress

cloudflared runs inside the cluster and sends the authentik hostname straight to the
`authentik-server` Service, port 80 (pod port 9000), without Traefik: one hop fewer,
no Ingress object. Its token comes from the Secret `cloudflared-authentik` as
`TUNNEL_TOKEN`. The pod runs as user 65532 with a read-only root file system, no
capabilities, no privilege escalation, `RuntimeDefault` seccomp and no service account
token; liveness is cloudflared's `/ready` on port 2000. The Deployment depends on the
Helm release, which waits until authentik is ready, so the tunnel starts after
authentik has read the bootstrap password hash.

No Cloudflare Access in front: the login page is public, authentik authenticates. Bot
Fight Mode is off in the zone of the tunnels, so server-to-server OIDC calls in step 6
are not challenged.

## Network policies

k3s enforces NetworkPolicy with its embedded controller; `stacks/k3s` does not
disable it. Ingress only, egress stays open (the database needs Object Storage,
cloudflared needs Cloudflare). Kubernetes always allows traffic from the node to its
pods, so kubelet probes pass (Kubernetes docs, "Network Policies").

- `default-deny-ingress`: no ingress to any pod of the namespace.
- `authentik-server-from-cloudflared`: the server pods accept TCP 9000 from the
  cloudflared pods only.
- `authentik-db-ingress`: the database pods accept TCP 5432 from authentik pods, TCP
  8000 and 5432 from the CloudNativePG operator in `cnpg-system` (CloudNativePG docs,
  networking: "the operator can reach every cluster pod on ports 8000 and 5432"), and
  anything from pods of the same cluster. The Barman Cloud sidecar runs inside the
  database pod.

## What the plan shows

Digger posts the plan as a public comment. Each `kubernetes_manifest` prints its whole
object: names of Secrets and keys, image references, sizes, labels and ports. No
value of a Secret, no hostname, no endpoint, no OCID. The `helm_release` prints its
values, which hold the same kind of content. The stack has no output. The owner checks
the diff for `file(`, `external`, `local_file`, `local-exec` and an `exec` block in a
provider configuration before approving, as for `stacks/platform`.

## Order and first login

1. `bootstrap/state` and `bootstrap/arm-1` applied, `vm-env.sh authentik-secrets`
   run ([bootstrap.md](bootstrap.md#steps-for-authentik-in-order)). The DNS record
   exists from then on; the hostname shows a Cloudflare error until cloudflared runs.
2. The pull request for `stacks/authentik` is planned and applied through Digger.
3. Check: the `Cluster` is healthy, `ContinuousArchiving` is true, the first `Backup`
   completed, objects are in the bucket, pods run, no Service other than `ClusterIP`.
4. Only then: the owner opens the login page and signs in as `akadmin` with the
   password typed into `vm-env.sh`. Once akadmin has a usable password, the
   initial-setup flow refuses everyone (policy `default-oobe-password-usable`,
   `blueprints/default/flow-oobe.yaml`, authentik 2026.11.0).

## Not yet tested

- Anything against the cluster: the plan, the apply, the pods, the policies.
- Backups and WAL archiving against Oracle: path-style through `AWS_ENDPOINT_URL_S3`,
  the checksum settings, the region from the Secret; the WAL volume per day; a
  restore.
- `verify-full` against CloudNativePG's server certificate.
- authentik 2026.11 on Kubernetes 1.37; the bootstrap hash accepted by authentik
  (checked against Django 5.2.20 offline only).
- cloudflared with a read-only root file system, its `/ready` probe, and
  `--post-quantum` in the pod.
- That the policies leave the operator, the plugin and the probes working.
- That the bootstrap is applied before the first request reaches a server process:
  gunicorn's first worker applies it at start-up, and the tunnel starts only after the
  release is ready; a second worker serving earlier is not excluded.
- Upgrades of the chart and of PostgreSQL minor versions.
