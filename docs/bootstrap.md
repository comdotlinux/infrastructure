# Bootstrap from the laptop

`bootstrap/` is applied from the owner's laptop only, never by the pipeline: Digger
cannot deploy the backend it runs on, nor the state bucket and OIDC trust it needs.
Agents cannot run these steps: they need the state passphrase.

## Files in `~/.config/infrastructure/`

Outside the repository; `INFRA_CONFIG_DIR` overrides the directory. Names and
purpose only:

| File                   | Purpose                                                                               |
| ---------------------- | ------------------------------------------------------------------------------------- |
| `bootstrap.vars`       | exports tenancy, region, identity domain URL, repository, bucket name and alarm email |
| `state-passphrase`     | state encryption passphrase, mode 600, also in the password manager                   |
| `stack-oci.vars`       | exports the availability domains and the budget alert email                           |
| `import-stack-oci.sh`  | one-time `tofu import` of the existing resources, with their OCIDs                    |
| `micro-1.vars`         | exports Cloudflare ids, team name, two hostnames, owner email, OTP IdP id, SSH        |
| `cloudflare-token`     | Cloudflare API token (permissions below), mode 600                                    |
| `arm-1.vars`           | exports Cloudflare ids, team name, six hostnames, owner email, OTP IdP id, SSH        |
| `arm-1-ci-ed25519.pub` | CI public key for arm-1; the private key is never kept on the laptop                  |

The Cloudflare API token needs, for `bootstrap/micro-1`: Account, Cloudflare Tunnel,
Edit; Account, Access: Apps and Policies, Edit (the owner's SSH application,
[ssh-access.md](ssh-access.md)); Zone, DNS, Edit. `bootstrap/arm-1` needs in addition:
Account, Access: Service Tokens, Edit (the API names these "Access:
Apps and Policies Write" and "Access: Service Tokens Write"); and for the Turnstile
widget of `authentik.tf`: Account, Turnstile, Edit (the API and the provider's
`cloudflare_turnstile_widget` docs, v5.30.0, name it "Turnstile Sites Write"). The
zone of the arm-1 hostnames must be in the token's DNS zone resources.

## The `run.sh` wrappers

All of them load their inputs from the files above, so that no identifier or secret is
typed, printed or committed, and set `TF_INPUT=0` so that missing input fails.

- `bootstrap/state/run.sh <tofu args>`: runs `tofu` in `bootstrap/state`. Its state
  is local (gitignored) and encrypted with the passphrase.
- `stacks/oci/run.sh <tofu args>`: runs `tofu` in `stacks/oci` against the remote
  state. It takes the S3 endpoint and key from the `bootstrap/state` outputs without
  printing them. The pipeline sets the same variables from the `production`
  environment instead.
- `bootstrap/micro-1/run.sh <tofu args>`: runs `tofu` in `bootstrap/micro-1`. It
  loads `micro-1.vars` (Cloudflare account id, zone id, hostname) and the API token
  from the `cloudflare-token` file. Its state is local and encrypted, like
  `bootstrap/state`.
- `bootstrap/arm-1/run.sh <tofu args>`: the same for `bootstrap/arm-1`, with
  `arm-1.vars`.

`bootstrap/state/github-env.sh` sets those environment secrets from the same sources;
see [secrets-and-rotation.md](secrets-and-rotation.md).

## `bootstrap/state`

Applied. Creates the state bucket (Standard tier, versioned, private), a user that
holds the S3 Customer Secret Key for that bucket only, the `github-ci` service user
that GitHub Actions impersonates, the confidential app for the token exchange, the
identity propagation trust, the IAM policies, the Oracle Vault secret store and the
`no-private-vault` quota.

```sh
bootstrap/state/run.sh init
bootstrap/state/run.sh plan
bootstrap/state/run.sh apply
```

Lessons from the apply, kept as comments in `bootstrap/state/main.tf`:

- Oracle refuses `can_use_customer_secret_keys` on service users, so the S3 key
  holder is a regular user without password or console access.
- The identity domain demands a primary email, so that user has a `.invalid`
  address (RFC 2606) that can never receive mail.
- Oracle adds extension schemas (and a recovery email) on its own:
  `ignore_changes = [schemas]` (plus `emails` on the S3 key holder) keeps plans
  stable.
- A default read of the trust omits `impersonation_service_users`;
  `attribute_sets = ["all"]` keeps it from planning as a change.

### Backups for authentik (`backup.tf`)

Applied from the laptop on 2026-12-13. For the database of `stacks/authentik`, all
on the laptop because the CI
user has no Object Storage or IAM rights:

- the compartment `authentik-backups`, a child of the root compartment, and the
  quota `authentik-backups-cap`: `set object-storage quota storage-bytes to
  8589934592 in compartment authentik-backups`, the form of Oracle's
  [Object Storage Quotas](https://docs.oracle.com/en-us/iaas/Content/Quotas/Concepts/resourcequotas_topic-Object_Storage_Quotas.htm)
  example. It applies in addition to the tenancy-wide 10 GiB of
  `always-free-cap-services`, so whoever holds the backup key can fill at most 8 GiB
  and cannot take the space the state bucket needs. `tofu destroy` leaves the
  compartment in Oracle (provider default `enable_delete = false`);
- the bucket `authentik-backups` in that compartment: Standard tier, no public
  access, object versioning on;
- three lifecycle rules: objects older than 30 days are deleted (they become previous
  versions); previous versions are deleted for good 7 days after they became
  previous; multipart uploads not committed after 2 days are aborted (target
  `multipart-uploads`, action `ABORT`; a failed base backup leaves parts that count
  as storage until then). Oracle requires a policy for them (`Allow service
  objectstorage-<region> to manage object-family in compartment id <compartment>`,
  with the individual permissions of Oracle's "Using Object Lifecycle Management",
  limited to this bucket by `target.bucket.name`; `OBJECT_VERSION_DELETE` is needed
  for the second rule, `OBJECT_DELETE` covers `AbortMultipartUpload`);
- the user `authentik-backup-s3`, built like `tofu-state-s3`, its Customer Secret
  Key, and a policy that lets it list, read, write and delete objects in this bucket
  only. It has neither `OBJECT_VERSION_DELETE` nor `BUCKET_UPDATE`;
- the Notifications topic `authentik-backups` with an email subscription to
  `TF_VAR_alarm_email` (sensitive, only in `bootstrap.vars`), and three Monitoring
  alarms on it, in the backup compartment:
  - **no writes for 1 hour**: `PutRequests[1h]{resourceDisplayName =
    "authentik-backups"}.groupBy(resourceDisplayName).absent(72h)`. WAL archiving
    has stopped. It fires when the metric has no data point for a whole hour, repeats
    every 12 hours and resets after the absence detection period of 72 hours, the
    maximum (Oracle Monitoring, "Customizing the Absence Detection Period").
  - **bucket above 6 GiB**: `StoredBytes[1h]{...}.max() > 6442450944`. StoredBytes
    is emitted every hour (Oracle, "Object Storage Metrics"); a one-hour window always
    holds the latest value, so the alarm does not flap. It sits below the
    compartment's 8 GiB quota, so it warns before writes fail.
  - **more than 1500 requests a day**: `AllRequests[1d]{...}.sum() > 1500`.
    AllRequests is "The total number of all HTTP requests made in a bucket", with the
    dimension `resourceDisplayName`
    ([Object Storage Metrics](https://docs.oracle.com/en-us/iaas/Content/Object/Reference/objectstoragemetrics.htm));
    `1d` is a valid alarm interval
    ([MQL reference](https://docs.oracle.com/en-us/iaas/Content/Monitoring/Reference/mql.htm)).
    1500 a day is about 45,000 a month, close to the 50,000 Object Storage requests
    a month of Always Free, which the state bucket shares. Nothing caps requests;
    beyond the allowance a Pay As You Go account is billed.

Why versioning: the backup key sits in a Secret on arm-1, so root there (the owner,
and the CI key) could delete every backup with it. In a bucket with versioning on, a
delete without a version ID only turns the latest version into a previous version
and adds a delete marker; removing a version needs `OBJECT_VERSION_DELETE`
([Object Versioning](https://docs.oracle.com/en-us/iaas/Content/Object/Tasks/usingversioning.htm):
"Uploading objects, overwriting existing objects, or deleting objects require the
regular permissions necessary for those operations. OBJECT_VERSION_DELETE is
required to delete object versions."). A deleted backup can be recovered for 7 days
([below](#recovering-deleted-backup-objects)). Barman Cloud 3.20.1 (in the plugin
sidecar) deletes with `delete_objects` by key only, never with a version ID, and
lists with `list_objects_v2` (`barman/cloud_providers/aws_s3.py`). In S3 semantics
its retention deletes therefore leave delete markers and previous versions, and its
listing sees only the latest versions, so a deleted backup does not reappear as
live. Versioning has no charge of its own: Oracle
charges "for all latest object versions and previous object versions (including
deleted versions) stored in the bucket", so previous versions are stored bytes like
any other (same page). Once on, versioning can only be suspended, not turned off
(provider `oci_objectstorage_bucket`, `versioning`). The lifecycle target
`previous-object-versions` is in the oci provider 9.16.0 docs
(`oci_objectstorage_object_lifecycle_policy`, `rules.target`).

Cost: Object Storage stays inside the 8 GiB compartment quota and the 10 GiB quota
of `always-free-cap-services`. Previous versions are stored bytes and are inside
those quotas too (an inference: the quota's description is "Total storage size in
bytes"). Compartments and quotas have no line item in Oracle's
[price list](https://www.oracle.com/cloud/price-list/), where Identity and Access
Management is priced per user only. Oracle does not state explicitly that compartments
are free; the owner approved the compartment on 2026-12-13 because compartments are
IAM objects with no billable SKU. The Always Free allowance also has a limit of 50,000 Object Storage API
requests a month (Always Free resources page); WAL archiving makes at most 288
uploads a day, about 8,600 a month, plus the daily base backup and one retention run
a day (`stacks/authentik` sets the interval to 24 hours; docs/authentik.md has the
estimate).
Oracle's Always Free resources page lists 500 million Monitoring ingestion and 1
billion retrieval data points and 1000 email notifications a month.

The apply on 2026-12-13 showed that Oracle accepts the lifecycle policy with the
bucket condition on the service permission, the compartment quota, and an alarm on
`AllRequests[1d]`; the owner confirmed the email subscription.

Not yet tested: that `PutRequests` carries the bucket's `resourceDisplayName`
dimension as the query expects; that the alarms fire and the absence alarm resets as
described. Oracle emits bucket metrics only once the bucket holds an object, so no
alarm can fire before the first backup. That the compartment quota applies on top of
the tenancy quota as described. That Oracle's S3
Compatibility API
behaves like the native API with versioning (a `DeleteObjects` without version IDs
makes delete markers; `ListObjectsV2`, which Barman Cloud uses, hides delete-marked
objects): Oracle's S3 pages say only that the API "supports version ids". That
`StoredBytes` includes previous versions.

#### Recovering deleted backup objects

For the owner, with the OCI CLI session as in
[secrets-and-rotation.md](secrets-and-rotation.md#reading-a-secret). Oracle: "Delete
the delete marker to make that deleted version become the latest object version"
([Object Versioning](https://docs.oracle.com/en-us/iaas/Content/Object/Tasks/usingversioning.htm)).
Possible until the lifecycle rule removes the previous version, 7 days after the
delete. Barman Cloud keeps each base backup under `authentik-db/base/<backup id>/`
and WAL under `authentik-db/wals/`; narrow the prefix to what was lost, or the next
retention run deletes the older backups again.

```sh
oci=~/.local/bin/oci
ns=$($oci os ns get --query data --raw-output)
prefix=authentik-db/
# what was deleted: one delete marker per deleted object
$oci os object list-object-versions --namespace "$ns" --bucket-name authentik-backups \
  --prefix "$prefix" --all \
  --query 'data[?"is-delete-marker"].[name, "version-id", "time-created"]' --output table
# undelete: remove every delete marker under the prefix
$oci os object list-object-versions --namespace "$ns" --bucket-name authentik-backups \
  --prefix "$prefix" --all --query 'data[?"is-delete-marker"]' |
  jq -r '.[] | [.name, ."version-id"] | @tsv' |
  while IFS=$'\t' read -r name version; do
    $oci os object delete --namespace "$ns" --bucket-name authentik-backups \
      --name "$name" --version-id "$version" --force </dev/null
  done
```

Commands: OCI CLI reference for
[`os object list-object-versions`](https://docs.oracle.com/en-us/iaas/tools/oci-cli/latest/oci_cli_docs/cmdref/os/object/list-object-versions.html)
and [`os object delete`](https://docs.oracle.com/en-us/iaas/tools/oci-cli/latest/oci_cli_docs/cmdref/os/object/delete.html).
Not yet tried. A version deleted by its version ID is gone for good, so pass only the
version IDs of delete markers.

## Importing `stacks/oci`

The existing resources are adopted once, from the laptop, before the pipeline plans
this stack. The import script with the OCIDs lives outside the repository and skips
addresses already in state, so a rerun is safe.

```sh
stacks/oci/run.sh init
~/.config/infrastructure/import-stack-oci.sh
stacks/oci/run.sh plan    # expected: "No changes"
```

Any "must be replaced" or "destroy" in that plan is a stop. Run on 2026-12-13:
10 imports, plan showed no changes.

## `bootstrap/micro-1`

Applied; the Digger backend runs and receives webhooks. `main.tf` (laptop,
through `bootstrap/micro-1/run.sh`) creates the Cloudflare tunnel and DNS record; its state stays local and
encrypted. `setup.sh` runs on the VM (`sudo ./setup.sh`): swap, Docker, then
`docker compose up -d` once the local `secrets.env` exists with mode 600. Later
changes to `compose.yml` reach the VM with `just micro1-deploy` (`vm-env.sh deploy`)
from a clean checkout at `origin/main`; the VM needs no clone of this repository
([tooling.md](tooling.md)). Deploy overwrites those files in the clone's directory on
the VM, so do not `git pull` that clone any more; removing it is the owner's call, by
hand. `vm-env.sh init`
(laptop) creates that file on the VM without showing a value: random secrets are
generated there, the tunnel token is piped over SSH, and the GitHub App values stay
empty until the App exists. `vm-env.sh copy-ui-password` puts the web UI password
into the clipboard. `vm-env.sh prepare-app`, `set-app` and `install-policy` create
the GitHub App and install the access policy; see
[Create the GitHub App](pipeline.md#create-the-github-app).

## `bootstrap/arm-1`

Applied from the laptop (2026-12-13), tested with stubs. It makes the one path
through which GitHub-hosted runners reach arm-1 without an inbound port: SSH now (k3s
install and upgrades by `stacks/k3s`; the install has run), the k3s API for
`stacks/platform` (has run).
Without the service token both hostnames answer 401. Login and sudo through the
tunnel worked from the laptop, and sshd logged the login as coming from 127.0.0.1.

- `main.tf` (laptop, through `bootstrap/arm-1/run.sh`): a second tunnel, `arm-1-ci`,
  with two routes, the SSH hostname to `ssh://localhost:22` and the Kubernetes API
  hostname to `tcp://localhost:6443` (nothing listens there until k3s runs), and a 404
  for everything else; a DNS record per hostname; the Access service token `arm-1-ci`
  (valid one year); one self-hosted Access application covering both hostnames whose
  only policy is a Service Auth policy that includes that token. No identity-provider
  login, no bypass. Both routes also make cloudflared on arm-1 check the Access token
  for that application (`origin_request.access`, `required = true`): if the
  application is ever removed or loosened, cloudflared still refuses the connection.
  cloudflared does this check before it hands a request to an `ssh://` or `tcp://`
  origin (cloudflared 2026.12.0, `proxy/proxy.go`). Its state stays local and
  encrypted.
- `vm-env.sh` (laptop, over the owner's own SSH session (`ARM1_SSH`, through Access); the owner's account
  needs `sudo` without a password): installs cloudflared on arm-1 as the systemd
  service `cloudflared-arm-1.service` and installs the CI key.
- `github-env.sh` (laptop): creates the CI key pair and sends the CI values to the
  `production` environment; see
  [secrets-and-rotation.md](secrets-and-rotation.md#arm-1-ci-access).
- `scripts/arm1-ssh.sh`: opens SSH through the tunnel; `stacks/k3s` runs it in the
  Digger job ([k3s.md](k3s.md)).
- `scripts/arm1-kube.sh`: opens the k3s API through the tunnel for a Digger job; ran
  for the `stacks/platform` plan and apply
  ([k3s.md](k3s.md#kubeconfig-for-later-stacks)).
- `authentik.tf` (laptop; applied on 2026-12-13): a third tunnel, `authentik`, for
  authentik's public login page, with one route, the authentik hostname to
  `http://authentik-server.authentik.svc.cluster.local:80`, and a 404 for everything
  else; its DNS record. No Access application: the page is public and authentik
  authenticates. cloudflared for this tunnel runs inside the cluster
  (`stacks/authentik`), so its token never reaches arm-1's disk outside Kubernetes.
- `vm-env.sh authentik-secrets`, `restore-secrets` and `check` (laptop;
  `authentik-secrets` and `check` ran on 2026-12-13, `restore-secrets` not yet): the
  Oracle Vault copies, the namespace `authentik`
  and its Secrets. See [Secrets for authentik](#secrets-for-authentik).
- `authentik.tf` and `vm-env.sh identity-secrets` for step 6 (laptop; not yet
  applied or run): a second route in the `authentik` tunnel, the OIDC demo hostname
  to `http://oidc-demo.oidc-demo.svc.cluster.local:9009`, its DNS record, and the
  Secrets and Vault copies of the Google client, the authentik API token and the
  demo. See [identity.md](identity.md).
- `authentik.tf` and `vm-env.sh turnstile-secrets` (laptop; not yet applied or run):
  the Cloudflare Turnstile widget for the authentik hostname (mode Managed) with two
  sensitive outputs, `authentik_turnstile_site_key` and
  `authentik_turnstile_secret_key`, which `turnstile-secrets` copies to the Vault and
  to Secret `authentik/authentik-turnstile`, read again on every run like the tunnel
  token. See [identity.md](identity.md#turnstile-before-login).
- `authentik.tf` and `vm-env.sh pgadmin-secrets` (laptop; not yet applied or run): a
  third route in the `authentik` tunnel, the pgAdmin hostname to
  `http://traefik.kube-system.svc.cluster.local:80`, its DNS record, and namespace
  `pgadmin` with its Secrets and Vault copies (login email and first-login password,
  hostname, the authentik API token). See [pgadmin.md](pgadmin.md).

`arm-1.vars` exports `TF_VAR_cloudflare_account_id`, `TF_VAR_cloudflare_zone_id`,
`TF_VAR_team_name` (the Zero Trust team name), `TF_VAR_ssh_hostname`,
`TF_VAR_kube_hostname`, `TF_VAR_auth_hostname` (authentik, in the same zone),
`TF_VAR_oidc_demo_hostname` (the OIDC demo of step 6, same zone; [identity.md](identity.md)),
`TF_VAR_pgadmin_hostname` (pgAdmin, same zone; [pgadmin.md](pgadmin.md)),
`TF_VAR_owner_ssh_hostname`, `TF_VAR_owner_email` and `TF_VAR_owner_idp_ids` (a JSON
list of the Access identity provider ids allowed for the owner's SSH: passkeys and
one-time PIN; [ssh-access.md](ssh-access.md)),
`ARM1_SSH` (the owner's `user@host` for arm-1) and optionally `ARM1_CI_USER`
(default `ubuntu`).

The SSH and Kubernetes API hostnames must be in a zone with Bot Fight Mode off: `cloudflared access` on a
GitHub runner meets the same 403 as the Digger CLI
([pipeline.md](pipeline.md#guards-in-order), end of the section).

Zero Trust Free plan: Access applications, Service Auth policies and service tokens are
free; the account needs a Zero Trust organisation. Cloudflare's docs: "Free customers
can use service tokens to authenticate automated systems." and "You do not need a paid
Cloudflare Access plan to publish an application via Cloudflare Tunnel." A service
token consumes no seat. Onboarding asks for payment details even on the Free plan,
"but you will not be charged".

### cloudflared on arm-1

The release binary, pinned by version and SHA-256 in `vm-env.sh` (the same version as
the micro-1 image), under `/opt/cloudflared/<version>/`, as a systemd service with
`--post-quantum`. It needs neither Docker nor host networking to reach `localhost:22`
and `:6443`, and keeps running when k3s takes over container workloads. An existing
`/usr/local/bin/cloudflared` or `/etc/cloudflared` is left as it is. Dependabot does
not update this pin. `--post-quantum` makes cloudflared use QUIC on outbound UDP
port 7844 with no HTTP/2 fallback: if outbound UDP is blocked, the tunnel stays down.

- The tunnel token is piped over SSH into `/etc/cloudflared-arm-1/token` (directory
  700, file 600, root). systemd passes it as a credential (`LoadCredential=`) and
  cloudflared reads it with `--token-file`: it is on no command line and not in the
  process environment.
- The service runs with a dynamic user, `NoNewPrivileges=yes`, no capabilities,
  `ProtectKernelTunables`, `ProtectKernelModules`, `ProtectKernelLogs`, address
  families `AF_INET AF_INET6 AF_UNIX AF_NETLINK` (netlink: Go reads the interface
  list through it) and `SystemCallFilter=@system-service`. It runs under these
  settings on arm-1, with the pinned, checksum-verified binary, over QUIC with
  `--post-quantum`, and its own Access check accepts the service token. If
  cloudflared fails to start after a change, `journalctl -u cloudflared-arm-1` names
  the setting.

### The CI login user

`ARM1_CI_USER` in `arm-1.vars` selects it; the owner decides.

- **`ubuntu` (default)**: no sshd change, because sshd on arm-1 has `AllowUsers
  ubuntu`. `vm-env.sh ci-user` only adds one line to `ubuntu`'s `authorized_keys`,
  after a copy (`authorized_keys.bak-<time>`). The owner's lines stay as they are, in
  their order. No user and no sudoers file is created; `ubuntu` already has `sudo`
  without a password.
- **Any other name, for example `ci-deploy`**: `ci-user` creates that user with no
  password (`*`, key login only) and `sudo` without a password
  (`/etc/sudoers.d/<user>`, checked with `visudo`). sshd refuses it until the owner
  adds, by hand, a drop-in under `/etc/ssh/sshd_config.d/` with
  `AllowUsers ubuntu ci-deploy@127.0.0.1 ci-deploy@::1` and reloads sshd. `ci-user`
  and `status` warn while `AllowUsers` does not name the user.

Either way the CI user is root on arm-1: k3s install and upgrades need root. Whoever
holds the CI key and the service token is root on arm-1.

The CI key line carries the options `from="127.0.0.1,::1",restrict` and ends with
the comment `arm-1-ci-tunnel-key`. The key works only from loopback, that is through the tunnel (cloudflared connects to
`localhost:22`), never from outside. `restrict` turns off port, agent and X11
forwarding and the PTY. The fixed comment `arm-1-ci-tunnel-key` marks the line:
`ci-user` replaces only that line, `remove-ci-key` removes only that line.

### Steps, in order

From the repository root on the laptop. Needs `arm-1.vars`, the token permissions
above, `XDG_RUNTIME_DIR` on tmpfs, and `cloudflared` on the laptop for the tunnel
check in `rotate-key`.

```sh
bootstrap/arm-1/run.sh init
bootstrap/arm-1/run.sh plan
bootstrap/arm-1/run.sh apply             # tunnel, DNS, service token, Access app
bootstrap/arm-1/vm-env.sh cloudflared    # service on arm-1, tunnel token over SSH
bootstrap/arm-1/github-env.sh push       # 6 values; confirm the host key fingerprint
bootstrap/arm-1/github-env.sh rotate-key # key pair, key line on arm-1, private key, check
bootstrap/arm-1/vm-env.sh status         # service, CI key, sshd user limits
```

`push` shows the fingerprint of arm-1's Ed25519 host key, read over the owner's SSH
session. Compare it with the VM console (`sudo ssh-keygen -lf
/etc/ssh/ssh_host_ed25519_key.pub` in the OCI console connection) before answering
`y`; that key is pinned for CI.

`vm-env.sh` subcommands can run again: `cloudflared` downloads only when the pinned
binary is missing and rewrites the token and unit; `ci-user` replaces the marked line.
`remove-ci-key` is a kill switch; see
[secrets-and-rotation.md](secrets-and-rotation.md#arm-1-ci-access).

### Secrets for authentik

`vm-env.sh authentik-secrets` runs on the laptop. It writes an Oracle Vault copy of
every value first, with the owner's own OCI CLI session, and then sends the values to
arm-1 over the owner's SSH session, like the other subcommands. On arm-1 they go to
`k3s kubectl` as base64 inside a manifest on stdin. To the OCI CLI they go as JSON on
stdin (`--from-json file:///dev/stdin`). They are never in an argument list, a file or
the output. `kubectl apply` runs server-side, so no `last-applied-configuration`
annotation copies the values. The namespace `authentik` is created here, before any
Secret; `stacks/authentik` uses it and never creates it.

| Secret                  | Key                                 | Vault secret name                       | Source                                     | On each run |
| ----------------------- | ----------------------------------- | --------------------------------------- | ------------------------------------------ | ----------- |
| `cloudflared-authentik` | `token`                             | `authentik-tunnel-token`                | `bootstrap/arm-1` `authentik_tunnel_token` | replaced    |
| `authentik-env`         | `AUTHENTIK_WEB__BASE_URL`           | `authentik-base-url`                    | `https://` and `TF_VAR_auth_hostname`      | replaced    |
| `backup-s3`             | `ACCESS_KEY_ID`                     | `authentik-backup-s3-access-key-id`     | `bootstrap/state` `backup_s3_*` outputs    | replaced    |
| `backup-s3`             | `ACCESS_SECRET_KEY`                 | `authentik-backup-s3-secret-access-key` | `bootstrap/state` `backup_s3_*` outputs    | replaced    |
| `backup-s3`             | `ENDPOINT_URL`                      | `authentik-backup-s3-endpoint`          | `bootstrap/state` `backup_s3_*` outputs    | replaced    |
| `backup-s3`             | `REGION`                            | `authentik-backup-s3-region`            | `bootstrap/state` `backup_s3_*` outputs    | replaced    |
| `authentik-secret-key`  | `AUTHENTIK_SECRET_KEY`              | `authentik-secret-key`                  | `openssl rand 60` on the laptop, once      | kept        |
| `authentik-db-owner`    | `password`                          | `authentik-db-owner-password`           | `openssl rand -base64 32` on the laptop    | kept        |
| `authentik-bootstrap`   | `AUTHENTIK_BOOTSTRAP_PASSWORD_HASH` | `authentik-bootstrap-password-hash`     | the owner's password, hashed on the laptop | kept        |
| none (Vault only)       |                                     | `authentik-admin-password`              | typed by the owner at the prompt           | kept        |

`authentik-db-owner` is of type `kubernetes.io/basic-auth`; its other key, `username`,
is always `authentik` and has no Vault copy. CloudNativePG sets the database owner's
password from it (`bootstrap.initdb.secret`), so the cluster makes no `-app` Secret of
its own.

Where each value is made, so that it passes through the fewest places:

- **Values from OpenTofu state** (tunnel token, backup key, endpoint, region) already
  sit in the laptop's encrypted local state. The script reads them on every run and
  adds a Vault version only when one changed.
- **The secret key and the database password** are made on the laptop the first time,
  in the script's memory, written to the Vault, then piped to arm-1. Later runs read
  them back from the Vault, so the Vault copy is the master and arm-1 only ever holds
  the same value. Made on arm-1, they would pass through the same three places, but
  the Vault copy would depend on reading them back from arm-1; made on the laptop, the
  Vault holds a value before arm-1 does.
- **The akadmin password and its hash**: while the Vault has no
  `authentik-admin-password`, the script asks for the password twice at a prompt that
  does not echo, and writes it to the Vault like the other values (JSON on stdin). On
  later runs it reads the password from the Vault and asks nothing. While the Vault
  has no `authentik-bootstrap-password-hash`, the password goes on stdin to `python3`
  on the laptop, which writes the hash in Django's format: `pbkdf2_sha256`, 1 000 000
  iterations, a 22-character salt from `[A-Za-z0-9]`. These are the defaults of Django
  5.2, which authentik 2026.11 uses; authentik refuses a bootstrap hash with other
  parameters ("Password hashes", authentik docs). The password never reaches arm-1,
  an argument list, the shell history, a file or OpenTofu; arm-1 gets only the hash.
  authentik applies the hash only before setup is done, and once akadmin has a
  usable password its initial-setup flow refuses everyone (policy
  `default-oobe-password-usable` in `blueprints/default/flow-oobe.yaml`). A Vault
  that already holds the hash but not the password (from an earlier version of the
  script) gets the password at the next run; type authentik's current one.

A "kept" Secret that already exists on arm-1 must hold its Vault value; if one
differs, the script stops before it writes anything to the Vault or to arm-1 and
names the Secret. It compares first (a `check-only` pass of the same script on
arm-1), then writes the Vault copies, then the Secrets.

The script labels namespace `authentik` for Pod Security Admission on every run:
`pod-security.kubernetes.io/enforce=baseline`, with `warn` and `audit` at
`restricted`
([Pod Security Admission](https://kubernetes.io/docs/concepts/security/pod-security-admission/)).
A pod that breaks the baseline profile is refused; one that breaks only the
restricted profile is admitted with a warning.
If the Deployment `cloudflared` exists, the script restarts it so that a new tunnel
token takes effect.

The OCI CLI is `~/.local/bin/oci` (or `OCI_CLI`), with `OCI_CLI_PROFILE=DEFAULT` and
`OCI_CLI_AUTH=security_token`. Its session from `oci session authenticate` lasts about
an hour; the script checks it first (`oci session validate --local`) and stops with a
hint when it has expired. The vault, its key and its compartment come from the
`bootstrap/state` outputs `vault_id`, `vault_key_id` and `vault_compartment_id`.

Two more subcommands use the Vault copies:

- `vm-env.sh restore-secrets`: after a rebuild of arm-1, writes the Secrets of
  `authentik-secrets` from their Vault copies only. It reads nothing from OpenTofu
  state and asks for no password. The Secrets of `identity-secrets`,
  `identity-sources-secrets`, `turnstile-secrets` and `pgadmin-secrets` come back by
  running those again (Enter at every prompt keeps the Vault copies).
- `vm-env.sh check`: compares each Secret value on arm-1 with its Vault copy by
  SHA-256 and prints one line per Vault name: `match`, `mismatch`, `no Vault copy` or
  `no working copy`. The akadmin password has no working copy: its line says whether
  it still matches the bootstrap hash in the Vault (PBKDF2, on the laptop); after a
  password change in authentik it differs, which is expected. It never prints a value
  or a hash; it exits 1 unless all nine Secret values match and the password has a
  Vault copy.

### Steps for authentik, in order

From the repository root on the laptop. First add `TF_VAR_alarm_email` to
`bootstrap.vars` and `TF_VAR_auth_hostname` to `arm-1.vars`.

```sh
bootstrap/state/run.sh plan -out=authentik.tfplan   # expected: 13 to add, 1 to change, 0 to destroy
bootstrap/state/run.sh apply authentik.tfplan
# confirm the subscription in the email from Oracle Notifications
bootstrap/arm-1/run.sh plan -out=authentik.tfplan   # expected: 3 to add, 0 to change, 0 to destroy
bootstrap/arm-1/run.sh apply authentik.tfplan
~/.local/bin/oci session authenticate               # profile DEFAULT; lasts about an hour
bootstrap/arm-1/vm-env.sh authentik-secrets         # asks for the akadmin password twice
bootstrap/arm-1/vm-env.sh check                     # nine "match", then the akadmin password line
bootstrap/arm-1/vm-env.sh status                    # lists the six Secret names
```

Plan files are encrypted and gitignored (`*.tfplan`). The one change in
`bootstrap/state` is `oci_identity_policy.github_ci`, updated in place: its secret
statements gain the `authentik-*` exclusion and `inspect secrets`. Any other change,
any "destroy" or "must be replaced" in either plan is a stop.

Run on 2026-12-13: `bootstrap/state` 13 added and 1 changed (`github_ci`), the email
subscription confirmed, `bootstrap/arm-1` 3 added, `authentik-secrets` created the
10 Vault secrets, applied the 6 Secrets and labelled the namespace, and `check`
printed all match.

## Laptop backup and a new laptop

The laptop may hold files, but nothing may exist only there.
`bootstrap/keepass.sh` copies every laptop-only file into one KeePassXC database
and restores the files on a new machine. The files are the eight files in
`~/.config/infrastructure/` listed [above](#files-in-configinfrastructure) and the
encrypted local state of the three bootstrap stacks:
`bootstrap/state/terraform.tfstate`, `bootstrap/micro-1/terraform.tfstate` and
`bootstrap/arm-1/terraform.tfstate`, in the main checkout (they are gitignored, so a
worktree has none). Each file is an attachment of its own entry in the group
`infrastructure`. The entry has the name of the file; the three state entries are
`bootstrap-state.tfstate`, `bootstrap-micro-1.tfstate` and
`bootstrap-arm-1.tfstate`. The `.tfstate.backup` files are not copied: nothing here
uses them.

- `INFRA_KDBX`: the path of the database. The default is
  `${INFRA_CONFIG_DIR:-$HOME/.config/infrastructure}/infrastructure.kdbx`. If the database is somewhere else, put
  `export INFRA_KDBX=/path/to/infrastructure.kdbx` in the shell profile. Without the
  file, the script stops with "set INFRA_KDBX to your .kdbx".
- `INFRA_KDBX_YUBIKEY`: optional, for example `2` or `2:<serial>`. Every
  `keepassxc-cli` call then gets `-y` for YubiKey challenge-response.
- The script reads the master password once, without echo, and gives it to each
  `keepassxc-cli` call on stdin. The password never goes into an argument list, the
  environment or the output.

| Recipe            | What it does                                                                                                                                                                        |
| ----------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `keepass-store`   | imports each file that differs from its copy (`attachment-import -f`) and prints `added`, `updated` or `unchanged`; a missing file is skipped; an empty file is skipped and exits 1 |
| `keepass-restore` | writes each missing file with mode 600; an identical file is `same`; it never overwrites a file (or symlink) that differs, and a failed export is reported; both exit 1             |
| `keepass-check`   | compares each file with its copy, byte for byte, without printing them: `match`, `differs`, `local only`, `kdbx only` or `missing`                                                  |

Steps:

1. Create the database once:
   `keepassxc-cli db-create -p "${INFRA_CONFIG_DIR:-$HOME/.config/infrastructure}/infrastructure.kdbx"`, or at the
   path in `INFRA_KDBX`. Optionally, add YubiKey challenge-response in the KeePassXC
   GUI and set `INFRA_KDBX_YUBIKEY`.
2. Run `just keepass-store` after every change to a file above. Also run it after
   every `just state apply`, `just micro1 apply` and `just arm1 apply`, because each
   apply changes the state.
3. Keep the `.kdbx` synced to a place off the laptop.
4. On a new machine: install the tools ([tooling.md](tooling.md#install)), clone the
   repository, put the `.kdbx` in place (or set `INFRA_KDBX`), then run
   `just keepass-restore` and `just keepass-check`. The check must show `match` for
   every file.

A store that is forgotten after an apply leaves a stale state in the backup.
`just keepass-check` shows this as `differs`. A copy that `store` replaced can be
recovered from the entry's history in the KeePassXC GUI.

Lock or close the KeePassXC GUI before a run, so that the GUI does not keep or save
an older copy of the database. Every `keepassxc-cli` call unlocks the database again:
up to 24 unlocks for `store` and up to 13 for `restore` or `check`. With a YubiKey,
each unlock may need a touch. Tested with a stub `keepassxc-cli`
only (`bootstrap/keepass.test.sh`); not yet run against the owner's database.
