# authentik

`stacks/authentik` runs authentik in the k3s cluster on arm-1, on a CloudNativePG
PostgreSQL 18 cluster with backups to Oracle Object Storage, and publishes its login
page through a Cloudflare tunnel. Status: applied through Digger on a pull request
(2026-12-14) with the tunnel off; checks and first login through a port-forward done
(2026-12-14); a second pull request (#32) turned the tunnel on, applied the same day;
outside checks passed (2026-12-14).

## What it creates

All in the namespace `authentik`, through the Digger project `authentik`
(`depends_on: [platform]`):

| Resource                               | What                                                                        |
| -------------------------------------- | --------------------------------------------------------------------------- |
| `ObjectStore` `authentik-backups`      | Barman Cloud target `s3://authentik-backups/`, gzip, retention 7 days       |
| `Cluster` `authentik-db`               | PostgreSQL 18, one instance, 5Gi `local-path`, no superuser Secret          |
| `ScheduledBackup` `authentik-db-daily` | base backup at 03:00 every day, the first one at once                       |
| Helm release `authentik`               | server and worker, one replica each, bundled PostgreSQL off                 |
| `Deployment` `cloudflared`             | `authentik` tunnel, `--post-quantum`; 0 replicas if `tunnel_enabled` false  |
| 4 `NetworkPolicy` objects              | ingress: default deny, server from cloudflared, database; authentik egress  |

Versions, newest stable on 2026-12-13:

- authentik 2026.11.0 (the first version; current pins: `stacks/authentik/images.yaml`,
  <https://github.com/goauthentik/authentik/releases>), chart 2026.11.0 from
  `oci://ghcr.io/goauthentik/helm-charts`, pinned by its OCI digest; the chart layer
  is the same archive that `charts.goauthentik.io` lists (sha256 `7717d892...ef360`).
  The digest is enforced: the helm provider 3.3.0 joins repository and chart into
  `oci://.../authentik@sha256:...` and passes the version to Helm v3.20.2's
  `LocateChart` (`helm/resource_helm_release.go`, `chartPathOptions`); Helm's
  `ValidateReference` then pulls `repository@digest` and refuses a `2026.11.0` tag
  that resolves to another digest ("chart reference digest mismatch",
  `pkg/registry/client.go`, v3.20.2). Read in source, not tried with a wrong digest.
  The image `ghcr.io/goauthentik/server:2026.11.0` is pinned by digest and has
  `linux/arm64`. authentik has not needed Redis since 2025.10 (release notes 2025.10:
  "authentik no longer uses Redis at all"). The chart sets no `kubeVersion`;
  Kubernetes 1.37 is not tested upstream.
- PostgreSQL `ghcr.io/cloudnative-pg/postgresql:18.7-standard-trixie`, pinned by
  digest, `linux/arm64`. authentik 2026.11 documents PostgreSQL 14 to 18
  ([platform.md](platform.md#postgresql-version-for-the-database)).
- cloudflared 2026.12.0 (`docker.io/cloudflare/cloudflared`, pinned by digest,
  `linux/arm64`, runs as user 65532).

Not in this stack, and why:

- The namespace and every Secret: `bootstrap/arm-1/vm-env.sh authentik-secrets`
  makes them from the laptop, each with an Oracle Vault copy, so no credential, no S3
  endpoint and no hostname passes through GitHub, a variable or this stack's state
  ([bootstrap.md](bootstrap.md#secrets-for-authentik)). The stack references Secrets
  by name only. Its variables are the state passphrase and `tunnel_enabled` (see
  [Order and first login](#order-and-first-login)).
- The bucket, its compartment and quota, its lifecycle rules and the alarms:
  `bootstrap/state` (`backup.tf`);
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
- `AUTHENTIK_BOOTSTRAP_PASSWORD_HASH` from `authentik-bootstrap`, required: if the
  Secret or key is missing, the pods do not start (`CreateContainerConfigError`).
  Without it authentik would start with no akadmin password and an open initial-setup
  flow on the public hostname. The Secret stays for good: it holds only a hash, and
  authentik applies it only while the instance is not set up ("Only read on the
  first startup", authentik docs "Automated install";
  `authentik/core/setup/signals.py` returns early once `Setup` is set, 2026.11).
- `AUTHENTIK_POSTGRESQL__USER` and `__PASSWORD` from `authentik-db-owner`, a
  `kubernetes.io/basic-auth` Secret made by `vm-env.sh`; the `Cluster` names it in
  `bootstrap.initdb.secret`, so CloudNativePG sets the owner's password from it and
  makes no `authentik-db-app` (CloudNativePG docs, bootstrap). `__NAME` is
  `authentik`.
- `AUTHENTIK_POSTGRESQL__HOST=authentik-db-rw.authentik.svc` with
  `AUTHENTIK_POSTGRESQL__SSLMODE=verify-full` and the cluster CA from
  `authentik-db-ca` (only its `ca.crt`), mounted at `/postgres-ca`. CloudNativePG's
  server certificate names `<cluster>-rw.<namespace>.svc` (CloudNativePG docs,
  certificates).

No media volume: uploads (custom icons) are not used yet. If they are needed, a
`local-path` volume shared by server and worker comes first; never the backup bucket,
whose lifecycle rule deletes everything after 30 days.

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
  and WAL older than 7 days (`retentionPolicy: 7d`), checked once a day
  (`retentionPolicyIntervalSeconds: 86400` in `instanceSidecarConfiguration`; the
  plugin's default is 1800, `api/v1/objectstore_types.go`, v0.16.0).

### Retention and the lifecycle rule

The bucket's first lifecycle rule deletes every object older than 30 days. It is a
safety net for a broken retention, not the retention: it must stay longer than the
retention plus the interval between base backups (7 + 1 days), or it could delete
WAL that the oldest kept base backup needs. A lifecycle rule cannot tell whether a
newer backup exists. If base backups keep failing while WAL still arrives, or
archiving stops altogether, the last good base backup is deleted after 30 days and
kept 7 more as a previous version. Alarm 1 ("no writes for 1 hour", by email) covers
archiving only; nothing alarms on failed base backups. The owner checks
`LastBackupSucceeded` weekly ([PostgreSQL](#postgresql), "Cluster and backup
status") and acts within those 30 days.

Versioning is on in the bucket. Every delete, by CloudNativePG's retention, by the
first rule or by anyone holding the backup key, keeps the object as a previous
version, and the second rule deletes previous versions 7 days later. A backup
deleted by mistake or by an attacker on arm-1 can be recovered within those 7 days
([bootstrap.md](bootstrap.md#recovering-deleted-backup-objects)). Nothing raises an
alarm on deletes: the owner notices from the `Backup` objects or the bucket.

### WAL volume

PostgreSQL switches to a new 16 MB WAL segment at least every `archive_timeout`
(CloudNativePG default 5 minutes) when anything was written, so at most 288 segments a
day, 4.6 GB before compression. authentik writes to its database all the time (tasks
and cache live in PostgreSQL since 2025.10); a forced switch leaves most of a segment
empty, and gzip shrinks it to a small fraction. Not measured: check the bucket size
(StoredBytes in the OCI Console) one day after the first backup. Alarm 2 fires above
6 GiB; the compartment quota is 8 GiB, beyond which uploads fail.

With versioning, what the retention deletes stays 7 more days, so the bucket holds
about 15 days of WAL and base backups instead of 8: roughly twice the size measured
one day after the first backup, times 8. If that estimate passes 6 GiB, shorten
`retentionPolicy` or the previous-version rule. The 30-day rule changes nothing while
the retention works.

Requests, an estimate: each WAL segment is at least one upload, 288 a day at most,
about 8,600 a month. One retention run a day lists the WAL prefix (about 2,300
current objects, a few pages of 1,000) and reads each backup's `backup.info`, about a
dozen requests, some 360 a month; at the plugin's default of every 30 minutes it
would be about 17,000. The daily base backup adds its upload parts. In total roughly
10,000 of the 50,000 Object Storage requests a month in Always Free, which the state
bucket shares. Alarm 3 fires above 1500 requests a day. Not measured.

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

### Post-quantum

Checked on 2026-12-14:

- Tunnel, cloudflared to Cloudflare's edge: the cloudflared log shows
  `post-quantum:true` and `Tunnel connection curve preferences: [X25519MLKEM768
  CurveID(65074)]` for all 4 connections. `--post-quantum` is strict: no fallback to a
  classical key exchange.
- Visitor to Cloudflare's edge: `openssl s_client -groups X25519MLKEM768` negotiated
  TLSv1.3 with group `X25519MLKEM768`. The certificate signature is ECDSA P-256: the
  web PKI has no post-quantum certificates yet, so only the key exchange is
  post-quantum.
- Anyone can check their own connection at `https://auth.example.org/cdn-cgi/trace`:
  `kex=X25519MLKEM768` for a post-quantum capable client, `kex=X25519` for a client
  limited to classical key exchange.
- cloudflared to authentik, inside the node: plain HTTP, reachable from the
  cloudflared and Traefik pods only ([Network policies](#network-policies)).

## Network policies

k3s enforces NetworkPolicy with its embedded controller; `stacks/k3s` does not
disable it. Egress is restricted for the authentik pods only; it stays open for the
database (Object Storage) and cloudflared (Cloudflare). Kubernetes always allows traffic from the node to its
pods, so kubelet probes pass (Kubernetes docs, "Network Policies").

- `default-deny-ingress`: no ingress to any pod of the namespace.
- `authentik-server-from-cloudflared`: the server pods accept TCP 9000 from the
  cloudflared pods and from the Traefik pods in `kube-system`
  (`app.kubernetes.io/name=traefik`), which call the embedded outpost for pgAdmin's
  forward auth (`stacks/pgadmin`, [pgadmin.md](pgadmin.md)).
- `authentik-db-ingress`: the database pods accept TCP 5432 from authentik pods, TCP
  8000 and 5432 from the CloudNativePG operator in `cnpg-system` (CloudNativePG docs,
  networking: "the operator can reach every cluster pod on ports 8000 and 5432"),
  anything from pods of the same cluster, and TCP 5432 from the pgAdmin pod
  (`app.kubernetes.io/name=pgadmin` in namespace `pgadmin`). The Barman Cloud sidecar
  runs inside the database pod.
- `authentik-egress`: the authentik server and worker pods
  (`app.kubernetes.io/name=authentik`) may connect to DNS (UDP and TCP 53 to the
  `k8s-app=kube-dns` pods in `kube-system`), to the database pods on TCP 5432, and to
  `0.0.0.0/0` except `169.254.0.0/16`. That blocks the instance metadata service
  (`169.254.169.254`), so a request forged through authentik (for example a
  server-side fetch of a URL) cannot read the VM's metadata. DNS and PostgreSQL are
  also allowed by pod selector, so they do not depend on whether the policy
  controller matches pod addresses against `ipBlock`. Not yet applied; after the
  apply, check that the login page loads and sign-in works.

## What the plan shows

Digger posts the plan as a public comment. Each `kubernetes_manifest` prints its whole
object: names of Secrets and keys, image references, sizes, labels and ports. No
value of a Secret, no hostname, no endpoint, no OCID. The `helm_release` prints its
values, which hold the same kind of content. The stack has no output. The owner checks
the diff for `file(`, `external`, `local_file`, `local-exec` and an `exec` block in a
provider configuration before approving, as for `stacks/platform`.

## Order and first login

The public tunnel starts only in a second pull request: if the bootstrap failed in a
way authentik only logs (an invalid blueprint makes `signals.py` return without
error), the pods would be ready with the initial setup open.

1. `bootstrap/state` and `bootstrap/arm-1` applied, `vm-env.sh authentik-secrets`
   run ([bootstrap.md](bootstrap.md#steps-for-authentik-in-order)). The DNS record
   exists from then on; the hostname shows a Cloudflare error until cloudflared runs.
2. The pull request for `stacks/authentik` is planned and applied through Digger with
   `tunnel_enabled = false` (then the default): the Deployment `cloudflared` has no
   replica. Done 2026-12-14 (pull request #30).
3. Check: the `Cluster` is healthy, `ContinuousArchiving` is true, the first `Backup`
   completed, objects are in the bucket, pods run, no Service other than `ClusterIP`.
   Done 2026-12-14: `Cluster` healthy, `ContinuousArchiving` and `LastBackupSucceeded`
   true, two backups completed with Barman backup IDs, no Service other than
   `ClusterIP`. A read-only OCI check listed the bucket `authentik-backups` at about
   24 MB (2026-12-14), so the objects are there.
4. Through a port-forward, from the laptop only (both ends on loopback):

   ```sh
   ssh -L 19000:127.0.0.1:19000 "$ARM1_SSH" \
     sudo k3s kubectl -n authentik port-forward service/authentik-server 19000:80
   ```

   Open `http://127.0.0.1:19000/if/flow/initial-setup/`: it must refuse (a message
   pointing to the root URL, no password form). Then `http://127.0.0.1:19000/`: it
   must show the login page. Sign in as `akadmin` with the password typed into
   `vm-env.sh` and enrol the second factor
   ([After the first login](#authentik-login-and-recovery), step 1). If the setup
   form appears, stop: do not open the tunnel. Done 2026-12-14: initial-setup refused
   with "Request has been denied." and a link to the root URL; `akadmin` logged in;
   TOTP enrolled.
5. A second pull request sets the default of `tunnel_enabled` to `true`; Digger plans
   and applies it, cloudflared starts. Then the outside checks of
   [After the first login](#authentik-login-and-recovery), step 2. Done 2026-12-14
   (pull request #32): cloudflared runs with 1 replica and 4 tunnel connections over
   QUIC; the outside checks passed (see there); still no Service other than
   `ClusterIP`.

The initial-setup flow is closed twice over in authentik 2026.11.0 source (its docs
do not say): the setup view redirects away once `Setup` is set, which the bootstrap
does at the first start (`authentik/core/setup/views.py`, `signals.py`), and the
flow's policy `default-oobe-password-usable` refuses unless the flow was started by
that view and akadmin has no usable password
(`blueprints/default/flow-oobe.yaml`).

## Access

For the owner, from the laptop. Placeholders: `auth.example.org` is the value of
`TF_VAR_auth_hostname`, and `$ARM1_SSH` comes from `arm-1.vars`:

```sh
source ~/.config/infrastructure/arm-1.vars
```

Every command that runs on arm-1 goes over the owner's SSH session with
`sudo k3s kubectl`. For kubectl or Lens on the laptop instead, see
[k3s.md](k3s.md#owner-access-from-the-laptop-kubectl-lens).

### authentik login and recovery

- Login page: `https://auth.example.org/`. Admin interface:
  `https://auth.example.org/if/admin/`.
- Admin user: `akadmin`. Its password is in the owner's password manager and in the
  Vault (`authentik-admin-password`); arm-1 holds only its hash
  (`authentik-bootstrap`). To read it from the Vault (owner only; **this prints the
  akadmin password to the terminal**, so clear the screen afterwards and never run it
  in a recorded or shared session):

  ```sh
  export OCI_CLI_PROFILE=DEFAULT OCI_CLI_AUTH=security_token
  ~/.local/bin/oci session authenticate
  vault=$(bootstrap/state/run.sh output -raw vault_id)
  ~/.local/bin/oci secrets secret-bundle get-secret-bundle-by-name --vault-id "$vault" \
    --secret-name authentik-admin-password --query 'data."secret-bundle-content".content' \
    --raw-output | base64 -d; echo
  ```

- After the first login:
  1. Enrol a second factor for akadmin: user interface (`/if/user/`), Settings, MFA
     Devices; a WebAuthn key or TOTP.
  2. From outside, open `https://auth.example.org/if/flow/initial-setup/`: it must
     refuse (a message pointing to the root URL, no password form). Then open
     `https://auth.example.org/`: it must show the login page, not the setup.
     Done 2026-12-14: `/` returns 302 to
     `/flows/-/default/authentication/?next=/`. `/if/flow/initial-setup/` loads the
     page shell, but the flow executor API
     `/api/v3/flows/executor/initial-setup/` answers with the component
     `ak-stage-access-denied`: no password form. The owner logged in as `akadmin`
     over the public hostname with TOTP.
  3. Keep `authentik-bootstrap`: the pods need it to start, and it is not used once
     setup is done (see [Configuration](#configuration)).
- Locked out: authentik's recovery key, a one-time login link for a user
  ([I can't log in to authentik](https://docs.goauthentik.io/troubleshooting/login/),
  `website/docs/troubleshooting/login.mdx` on branch `version-2026.11`):

  ```sh
  ssh "$ARM1_SSH" sudo k3s kubectl -n authentik exec deployment/authentik-worker -c worker -- \
    ak create_recovery_key 10 akadmin
  ```

  The first argument is the validity in minutes (default 60), the second the user name
  (`authentik/recovery/management/commands/create_recovery_key.py`, 2026.11). It
  prints a path, `/recovery/use-token/<key>/`; open it under
  `https://auth.example.org`. Anyone with that link is akadmin until it expires: it is
  a secret.

### PostgreSQL

- No public endpoint. The Services `authentik-db-rw`, `authentik-db-ro` and
  `authentik-db-r` are `ClusterIP`, and the policy `authentik-db-ingress` admits only
  authentik, the operator, the cluster's own pods and the pgAdmin pod
  ([pgadmin.md](pgadmin.md)).
- Database `authentik`, owned by the role `authentik` (password: Secret
  `authentik-db-owner`, Vault `authentik-db-owner-password`). The superuser `postgres`
  has no network password (`enableSuperuserAccess: false`); it logs in only through
  the local socket inside the pod. CloudNativePG adds its own roles
  `streaming_replica` and `cnpg_metrics_exporter`.
- No `authentik-db-app` Secret: CloudNativePG makes `<cluster>-app` only when
  `bootstrap.initdb.secret` is not set. When it does, the Secret holds `username`,
  `user`, `password`, `dbname`, `host`, `port`, `pgpass`, `uri`, `jdbc-uri`,
  `fqdn-uri` and `fqdn-jdbc-uri` (`pkg/specs/secrets.go`, release-1.31).
- psql on the primary, as `postgres` over the local socket:

  ```sh
  ssh -t "$ARM1_SSH" 'sudo k3s kubectl -n authentik exec -it \
    "$(sudo k3s kubectl -n authentik get pod -l cnpg.io/cluster=authentik-db,cnpg.io/instanceRole=primary -o name)" \
    -c postgres -- psql authentik'
  ```

  The `kubectl cnpg psql` plugin does the same (`kubectl exec` with `psql` as
  `postgres` in the primary pod, CloudNativePG docs "Launching psql"), so it is not
  installed. Used on 2026-12-19 to create the pgAdmin roles
  ([pgadmin.md](pgadmin.md#postgresql-roles)).
- A local client on the laptop (psql, pgcli), through an SSH port forward straight to
  the ClusterIP of `authentik-db-rw`. The laptop end listens on loopback only; the IP
  stays in a shell variable:

  ```sh
  source ~/.config/infrastructure/arm-1.vars
  ip=$(ssh "$ARM1_SSH" "sudo k3s kubectl -n authentik get svc authentik-db-rw -o jsonpath='{.spec.clusterIP}'")
  ssh -N -L "15432:$ip:5432" "$ARM1_SSH"
  # second terminal; the client asks for the password of the role authentik
  psql "host=127.0.0.1 port=15432 dbname=authentik user=authentik sslmode=require"
  ```

  The password of the role `authentik` is in Secret `authentik-db-owner` (key
  `password`) and in the Vault (`authentik-db-owner-password`). `sslmode=require`
  because the server certificate names the Service, not `127.0.0.1`. Needs TCP
  forwarding allowed in arm-1's sshd (the OpenSSH default). The connection starts on
  the node itself, which the network policies do not block
  ([Network policies](#network-policies)). Tested on 2026-12-19: three probes with
  `pg_isready`, then the owner's pgcli session.

  Do not use `kubectl port-forward` for this: it exits on any TCP reset
  (`error: lost connection to pod`). pgcli opens a second, short-lived connection and
  closes it abruptly, which ends the forward and the main session with it (seen on
  2026-12-19).
- Cluster and backup status:

  ```sh
  ssh "$ARM1_SSH" sudo k3s kubectl -n authentik get cluster authentik-db
  ssh "$ARM1_SSH" sudo k3s kubectl -n authentik get cluster authentik-db \
    -o "jsonpath={range .status.conditions[*]}{.type}={.status} {.reason}{'\n'}{end}"
  ssh "$ARM1_SSH" sudo k3s kubectl -n authentik get backup -l cnpg.io/cluster=authentik-db
  ssh "$ARM1_SSH" sudo k3s kubectl -n authentik get scheduledbackup authentik-db-daily
  ```

  `Ready`, `ContinuousArchiving` (WAL archiving works) and `LastBackupSucceeded` (the
  latest base backup) should be `True` (CloudNativePG docs, troubleshooting, "Backup
  and WAL archiving"). Each `Backup` object shows its phase; `completed` is good.

### Secrets inventory

**These commands print secrets to the terminal. Only the owner runs them; agents
never do.** Each one reads the working copy on arm-1 over SSH and decodes it on the
laptop. The Vault copy is read as in
[secrets-and-rotation.md](secrets-and-rotation.md#reading-a-secret).

```sh
ssh "$ARM1_SSH" sudo k3s kubectl -n authentik get secret SECRET -o 'jsonpath={.data.KEY}' | base64 -d; echo
```

| Secret                     | Key                                 | Vault secret name                       |
| -------------------------- | ----------------------------------- | --------------------------------------- |
| `cloudflared-authentik`    | `token`                             | `authentik-tunnel-token`                |
| `authentik-env`            | `AUTHENTIK_WEB__BASE_URL`           | `authentik-base-url`                    |
| `backup-s3`                | `ACCESS_KEY_ID`                     | `authentik-backup-s3-access-key-id`     |
| `backup-s3`                | `ACCESS_SECRET_KEY`                 | `authentik-backup-s3-secret-access-key` |
| `backup-s3`                | `ENDPOINT_URL`                      | `authentik-backup-s3-endpoint`          |
| `backup-s3`                | `REGION`                            | `authentik-backup-s3-region`            |
| `authentik-secret-key`     | `AUTHENTIK_SECRET_KEY`              | `authentik-secret-key`                  |
| `authentik-db-owner`       | `password`                          | `authentik-db-owner-password`           |
| `authentik-db-owner`       | `username` (always `authentik`)     | none: fixed                             |
| `authentik-bootstrap`      | `AUTHENTIK_BOOTSTRAP_PASSWORD_HASH` | `authentik-bootstrap-password-hash`     |
| none: Vault only           | akadmin password                    | `authentik-admin-password`              |
| `authentik-db-ca`          | `ca.crt`, `ca.key`                  | none: made by CloudNativePG             |
| `authentik-db-server`      | `tls.crt`, `tls.key`                | none: made by CloudNativePG             |
| `authentik-db-replication` | `tls.crt`, `tls.key`                | none: made by CloudNativePG             |

The CloudNativePG certificates have no Vault copy: the operator makes new ones for a
rebuilt cluster, and authentik reads the CA from the Secret. Where each value comes
from and how to rotate it:
[secrets-and-rotation.md](secrets-and-rotation.md#authentik-on-arm-1).
`bootstrap/arm-1/vm-env.sh check` compares the working copies with the Vault copies
without printing them, and the Vault's akadmin password with the bootstrap hash.

### Oracle Vault

The ten Vault secrets are in the vault `secret-store` from `bootstrap/state`. The
owner reads and writes them with the OCI CLI session from `oci session authenticate`
(`~/.local/bin/oci`, `OCI_CLI_PROFILE=DEFAULT`, `OCI_CLI_AUTH=security_token`); the
commands, the Console path, the free-tier limits, the naming scheme and what the CI
user may do there are in
[secrets-and-rotation.md](secrets-and-rotation.md#oracle-vault). After a rebuild of
arm-1, `bootstrap/arm-1/vm-env.sh restore-secrets` writes the Secrets of
`authentik-secrets` from their Vault copies; the Secrets of the other subcommands come
back as in [Disaster recovery](#disaster-recovery).

## Disaster recovery

- arm-1 rebuilt: `bootstrap/arm-1/vm-env.sh restore-secrets` writes the Secrets of
  `authentik-secrets` from their Vault copies ([Oracle Vault](#oracle-vault)); then the
  stack is applied again. It does not write the others: run `identity-secrets` and
  `identity-sources-secrets` with Enter at every prompt (Vault copies) and
  `turnstile-secrets` (from `bootstrap/arm-1` state) before the next plan of
  `stacks/identity`, and `pgadmin-secrets` with Enter at the prompt before the next
  plan of `stacks/pgadmin` ([pgAdmin](pgadmin.md#rebuild)).
- Database: restore from the bucket with CloudNativePG's recovery bootstrap, as the
  [Restore test](#restore-test) does into a separate cluster; that restore ran and
  passed on 2026-12-14. Restoring over the live cluster is not yet written or tried.
- Bootstrap hash: authentik validates it only on a fresh install (empty database;
  `signals.py` returns before the check once `Setup` is set). If authentik moves to a
  Django whose PBKDF2 iteration default differs from the 1,000,000 of Django 5.2, a
  fresh install with the stored hash refuses to start (`ImproperlyConfigured`,
  failing closed). Then regenerate the hash, as the owner on the laptop:

  1. Add a new Vault version of `authentik-bootstrap-password-hash`, made from the
     Vault's `authentik-admin-password` with the new iteration count. The password
     and the hash pass only through pipes, never an argument or a file:

     ```sh
     export OCI_CLI_PROFILE=DEFAULT OCI_CLI_AUTH=security_token
     oci=~/.local/bin/oci
     $oci session authenticate
     vault=$(bootstrap/state/run.sh output -raw vault_id)
     compartment=$(bootstrap/state/run.sh output -raw vault_compartment_id)
     n=1200000 # the new Django PBKDF2 default; check the authentik release notes
     id=$($oci vault secret list --compartment-id "$compartment" --vault-id "$vault" \
       --name authentik-bootstrap-password-hash --lifecycle-state ACTIVE \
       --query 'data[0].id' --raw-output)
     $oci secrets secret-bundle get-secret-bundle-by-name --vault-id "$vault" \
       --secret-name authentik-admin-password \
       --query 'data."secret-bundle-content".content' --raw-output |
       python3 -I -c 'import base64, hashlib, json, secrets, string, sys
     n = int(sys.argv[1])
     pw = base64.b64decode(sys.stdin.read())
     salt = "".join(secrets.choice(string.ascii_letters + string.digits) for _ in range(22))
     digest = base64.b64encode(hashlib.pbkdf2_hmac("sha256", pw, salt.encode(), n)).decode()
     h = "pbkdf2_sha256$%d$%s$%s" % (n, salt, digest)
     print(json.dumps({"secretContentContent": base64.b64encode(h.encode()).decode()}))' "$n" |
       $oci vault secret update-base64 --secret-id "$id" --force \
         --wait-for-state ACTIVE --from-json file:///dev/stdin >/dev/null
     ```

  2. Unless arm-1 was rebuilt, delete the old Secret by hand first:
     `authentik-bootstrap` is a "once" Secret, and `restore-secrets` refuses one that
     differs from its Vault copy ("differs from the Vault copy; nothing written").

     ```sh
     ssh "$ARM1_SSH" sudo k3s kubectl -n authentik delete secret authentik-bootstrap
     ```

  3. `bootstrap/arm-1/vm-env.sh restore-secrets` writes it again from the Vault, then
     `ssh "$ARM1_SSH" sudo k3s kubectl -n authentik rollout restart deployment
     authentik-server authentik-worker`.
  4. Change the iteration count in `bootstrap/arm-1/vm-env.sh` to the new default in
     a pull request, for hashes made later. `vm-env.sh check` then compares the
     password with the new hash.

  Not yet tried.

## Restore test

`scripts/restore-test.sh` restores the latest backup of `authentik-db` into a second
`Cluster`, `authentik-db-restore-test`, in the namespace `authentik`, and checks the
copy with read-only SQL. The owner runs it from the laptop over the SSH session from
`arm-1.vars` (`sudo -n k3s kubectl`); agents never do. Built and tested offline
(`scripts/restore-test.test.sh`); first run against arm-1 on 2026-12-14: PASS (see
[First run](#first-run)).

```sh
just restore-test-start         # create the test cluster; refuses if it exists
just restore-test-check         # wait until healthy, then read-only checks: PASS or FAIL
just restore-test-status        # the test cluster and its pods
just restore-test-clean         # list what would be deleted
just restore-test-clean --yes   # delete it
```

What `start` applies:

- A `Cluster` with one instance, the same `imageName` as `authentik-db` (read from
  the live cluster with `kubectl get`), 5Gi `local-path` on the boot volume,
  requests 100m CPU and 256Mi memory, limit 1Gi. `bootstrap.recovery` reads from an
  `externalCluster` with the Barman Cloud Plugin, `barmanObjectName:
  authentik-backups` and `serverName: authentik-db`, the syntax of the plugin docs
  for v0.16.0 ("Restoring a Cluster",
  <https://cloudnative-pg.io/plugin-barman-cloud/docs/usage/>). Recovery replays to
  the latest archived WAL. `database` and `owner` are `authentik`, so CloudNativePG
  makes no `app` database; it makes its own Secrets for the test cluster (an `-app`
  Secret with a new password for the copy's `authentik` role, and certificates).
- A `NetworkPolicy` `authentik-db-restore-test-ingress`: the test pods accept TCP
  8000 and 5432 from the CloudNativePG operator only, as `authentik-db-ingress` does
  for the live cluster. `default-deny-ingress` would otherwise block the operator;
  authentik pods get no access. Egress of the test pods is open, so the restore
  reaches Object Storage.

Why it is safe:

- A separate cluster: the live `authentik-db` is only read (`get`), authentik keeps
  using it.
- No archiving: the test cluster has no `.spec.plugins`, so no WAL archiver, and no
  `ScheduledBackup` names it. It reads the bucket and never writes to it. The plugin
  docs: without `.spec.plugins` a restored cluster does not archive WAL.
- No cost: `local-path` is a directory on the boot volume, no new block volume.
  Requests to Object Storage: one restore reads one base backup and the WAL since it,
  some hundreds of requests at most, against 50,000 a month in Always Free.
- `clean` lists the `Cluster`, its PVCs (found by the label
  `cnpg.io/cluster=authentik-db-restore-test`) and the `NetworkPolicy`, and deletes
  only with `--yes`. It refuses any name other than those test names, so it never
  deletes `authentik-db` or `authentik-backups`. The Secrets CloudNativePG made for
  the test cluster go with the `Cluster` (owner references).

What `check` does and what PASS means. It stops at once if the test cluster does not
exist. It waits up to 20 minutes for `Ready`, then up to 10 more for the phase
`Cluster in healthy state`: after recovery the plugin restarts the instance once to
drop its restore sidecar, so a query right after `Ready` can hit a terminating pod.
The query then runs up to 5 times, 15 seconds apart. One query as `postgres` over the
local socket (`kubectl exec ... -c postgres -- psql -d authentik -At`) prints only
counts, booleans and one timestamp, never a user name, password hash, TOTP secret,
token or email: the number of users named `akadmin`, the number of users, the number
of TOTP devices, whether the copy is still in recovery, its timeline, and the latest
`last_login` of any user in the copy. That timestamp shows how fresh the restored
data is; it is printed only and is not part of PASS. PASS: the cluster became healthy,
exactly one `akadmin`, at least one user and one TOTP device, and the copy is
promoted (not in recovery). That shows a base backup and its WAL in the bucket
restore to a working database with the authentik data. It does not start authentik
against the copy. Run `clean --yes` afterwards: the copy holds the same data as the
live database.

### First run

2026-12-14, from the laptop: `just restore-test-start`, `just restore-test-check`,
then `just restore-test-clean --yes`.

- `check` printed: `akadmin` users 1, users 3, TOTP devices 1, in recovery `f`,
  timeline 2. The latest login in the copy matched same-day activity, so the copy
  held current data. Result: PASS.
- `clean --yes` removed the test `Cluster`, its PVC and the `NetworkPolicy`.
- The live `authentik-db` stayed in the phase `Cluster in healthy state` throughout.

## Not yet tested

Checked on 2026-12-14 and so no longer listed: authentik 2026.11 runs on k3s
v1.37.3 (server and worker Running, 1/1); authentik accepted the bootstrap password
hash (`akadmin` logged in with the Vault password over the port-forward, then over
the public hostname, TOTP enrolled).

- Login through a restored copy: it would need a second authentik instance on the
  copy. The [Restore test](#restore-test) checks the database only.
- That the `local-path` data directory of the test cluster is gone from the host
  after the PVC is deleted: not checked on the host.
- The WAL volume per day. Backups and WAL archiving to Oracle work
  (`ContinuousArchiving` and `LastBackupSucceeded` true, 2026-12-14).
- `verify-full` against CloudNativePG's server certificate.
- That the network policies refuse a connection from another namespace. With the
  policies in place, the operator, the plugin and the probes work (2026-12-14:
  `Cluster` healthy, backups completed, pods Ready).
- That the bootstrap is applied before the first request reaches a server process:
  gunicorn's first worker applies it at start-up, and the tunnel starts only after the
  release is ready; a second worker serving earlier is not excluded.
- Upgrades of the chart and of PostgreSQL minor versions.
- The access commands above: `create_recovery_key` in the worker, the MFA menu path.
- The security contexts of server and worker (`runAsNonRoot` as user 1000, no
  privilege escalation, no capabilities, `RuntimeDefault` seccomp) on the real pods;
  checked by rendering the chart only. Namespace `authentik` enforces Pod Security
  `baseline` and warns on `restricted`.
- The request estimate and alarm 3.
- Versioning with Barman Cloud through Oracle's S3 API: deletes leave delete markers,
  listings hide them; the undelete commands in
  [bootstrap.md](bootstrap.md#recovering-deleted-backup-objects).
- CloudNativePG taking the owner's password from `authentik-db-owner`, and applying a
  changed one.
