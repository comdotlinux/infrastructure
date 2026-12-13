# Secrets and rotation

No secret is in this repository. Every OpenTofu variable or output that carries a
secret or an account identifier is `sensitive = true`, because Digger posts plans as
public pull request comments.

Secrets live in two places:

- the GitHub environment `production`: only what a Digger job needs before it can
  reach OCI;
- the Oracle Vault from `bootstrap/state`: everything else.

## GitHub environment `production`

`.github/workflows/digger_workflow.yml` reads 13 entries. Three are real secrets.
The other ten are identifiers or plain settings, kept in the environment only so
that they never appear in the public repository or job log.

| Name                         | Kind       | Source                                                    |
| ---------------------------- | ---------- | --------------------------------------------------------- |
| `OCI_CLIENT_SECRET`          | secret     | `bootstrap/state` output `oidc_client_secret`             |
| `STATE_S3_SECRET_ACCESS_KEY` | secret     | `bootstrap/state` output `s3_secret_access_key`           |
| `STATE_PASSPHRASE`           | secret     | `~/.config/infrastructure/state-passphrase`               |
| `STATE_S3_ACCESS_KEY_ID`     | identifier | `bootstrap/state` output `s3_access_key_id`               |
| `OCI_CLIENT_ID`              | identifier | `bootstrap/state` output `oidc_client_id`                 |
| `STATE_S3_ENDPOINT`          | identifier | `bootstrap/state` output `s3_endpoint`                    |
| `OCI_DOMAIN_URL`             | identifier | `bootstrap.vars`: `TF_VAR_identity_domain_url`            |
| `OCI_TENANCY_OCID`           | identifier | `bootstrap.vars`: `TF_VAR_tenancy_ocid`                   |
| `OCI_REGION`                 | identifier | `bootstrap.vars`: `TF_VAR_region`                         |
| `STATE_BUCKET`               | identifier | `bootstrap.vars`: `TF_VAR_state_bucket_name`              |
| `ARM_AVAILABILITY_DOMAIN`    | identifier | `stack-oci.vars`: `TF_VAR_arm_availability_domain`        |
| `MICRO_AVAILABILITY_DOMAIN`  | identifier | `stack-oci.vars`: `TF_VAR_micro_availability_domain`      |
| `BUDGET_ALERT_EMAIL`         | identifier | `stack-oci.vars`: `TF_VAR_budget_alert_email`             |

The `.vars` files and the passphrase file live in `~/.config/infrastructure/`, outside
the repository (see [bootstrap.md](bootstrap.md)). There are no repository-level
secrets.

Only the state passphrase must be kept in the owner's password manager. It encrypts
the local `bootstrap/state` state, so nothing else can recover it. Every other value
can be read again or recreated from `bootstrap/state` with that passphrase.

## Setting the secrets: `bootstrap/state/github-env.sh`

A laptop script, started by the owner. It reads every value from the
`bootstrap/state` outputs (through `bootstrap/state/run.sh`) and from the files in
`${INFRA_CONFIG_DIR:-~/.config/infrastructure}`, and sets it with
`gh secret set <NAME> --env production --repo <owner/repo>`. Values go to `gh` on
stdin: never as an argument, never printed, never in a temporary file. The passphrase
is sent without its trailing newline. The script refuses to run unless `gh` is logged
in as the repository owner.

```sh
bootstrap/state/github-env.sh push                       # set all 13 entries
bootstrap/state/github-env.sh rotate-s3 [-auto-approve]  # new S3 key, then push
bootstrap/state/github-env.sh rotate-oidc                # new OIDC client secret, then push
```

`bootstrap/state/github-env.test.sh` runs in CI with stubs for `gh` and `run.sh`. It
checks that the script sets exactly the secrets the workflow reads.

Status: `push` ran on 2026-12-13 and set the 13 secrets in the `production`
environment. The `rotate-*` subcommands are tested with stubs only.

## When to rotate

On a suspected leak. There is no fixed schedule.

Every rotation cuts off the old value at once. No pipeline run may be in flight.

### S3 Customer Secret Key

`github-env.sh rotate-s3` runs
`run.sh apply -replace=oci_identity_domains_customer_secret_key.state_s3`. OpenTofu
shows the plan and asks for approval unless `-auto-approve` is given. The old key is
deleted at once, then `push` sets the new key. Not yet performed.

### OIDC client secret

The oci provider (9.16.0) cannot regenerate `client_secret` of
`oci_identity_domains_app`: the attribute is read-only and there is no regenerate
resource. Replacing the app would give a new client id as well and change the
trust's `oauth_clients`.

`github-env.sh rotate-oidc` therefore asks the owner to regenerate the secret in the
OCI Console (identity domain, Integrated applications, `github-oidc-exchange`, OAuth
configuration), waits for Enter, runs `run.sh apply -refresh-only` and then `push`.
The provider documents `client_secret` as returned by default, so the refresh should
read the new value. Not yet performed: the Console wording and the refresh reading
the new secret are unverified.

### State passphrase

A described procedure, not yet performed. It follows OpenTofu's key rollover with a
`fallback` block (OpenTofu 1.13 state encryption docs, "Key and method rollover"):
OpenTofu tries the fallback when the new method cannot read the state, and always
writes with the new method.

1. Generate the new passphrase with `openssl rand -base64 32` and store it in the
   password manager next to the old one.
2. In a pull request, add a second key provider and method under new names, keep the
   old ones under their current names (encrypted data refers to them by name), and
   make the old method the fallback, in `bootstrap/state/versions.tf` and
   `stacks/oci/versions.tf`:

   ```hcl
   key_provider "pbkdf2" "next" {
     passphrase = var.state_passphrase_next
   }
   method "aes_gcm" "next" {
     keys = key_provider.pbkdf2.next
   }
   state {
     method   = method.aes_gcm.next
     enforced = true
     fallback {
       method = method.aes_gcm.main
     }
   }
   ```

   The same goes for the `plan` block. `run.sh` and `stacks/oci/run.sh` must supply
   both passphrases while the rollover lasts.
3. From the laptop, run `apply -refresh-only` in `bootstrap/state` and `stacks/oci`.
   Both states are written again with the new passphrase.
4. Write the new passphrase to `state-passphrase`, run `github-env.sh push`.
5. In a second pull request, remove the old key provider, method and fallback. A plan
   that still reads the state proves the rollover.

## arm-1 CI access

Set on 2026-12-13: `github-env.sh push` and `rotate-key` ran, and the `production`
environment holds these seven entries, for the path from a CI job to arm-1 through
the `arm-1-ci` tunnel ([bootstrap.md](bootstrap.md#bootstraparm-1)).
`digger_workflow.yml` reads them in the Digger step for `stacks/k3s`, which runs
`scripts/arm1-ssh.sh` ([pipeline.md](pipeline.md#projects)); that path worked on the
first `stacks/k3s` apply. For `stacks/platform`, `scripts/arm1-kube.sh` reads them in
its own step to open the k3s API ([platform.md](platform.md)); that path worked on the
first `stacks/platform` apply.

| Name                        | Kind       | Source                                                   |
| --------------------------- | ---------- | -------------------------------------------------------- |
| `ARM1_SSH_PRIVATE_KEY`      | secret     | `github-env.sh rotate-key`; not kept anywhere else       |
| `ARM1_ACCESS_CLIENT_SECRET` | secret     | `bootstrap/arm-1` output `ci_client_secret`              |
| `ARM1_ACCESS_CLIENT_ID`     | identifier | `bootstrap/arm-1` output `ci_client_id`                  |
| `ARM1_SSH_HOSTNAME`         | identifier | `arm-1.vars`: `TF_VAR_ssh_hostname`                      |
| `ARM1_KUBE_HOSTNAME`        | identifier | `arm-1.vars`: `TF_VAR_kube_hostname`                     |
| `ARM1_SSH_USER`             | identifier | `arm-1.vars`: `ARM1_CI_USER`, default `ubuntu`           |
| `ARM1_SSH_HOST_KEY`         | identifier | arm-1's `/etc/ssh/ssh_host_ed25519_key.pub`, pinned      |

The host key is read over the owner's own SSH session on port 22, not through the
tunnel, and stored without its comment. `push` shows its fingerprint and sets nothing
until the owner confirms that it matches the VM console. A step passes the service
token to cloudflared as `TUNNEL_SERVICE_TOKEN_ID` and `TUNNEL_SERVICE_TOKEN_SECRET`;
`scripts/arm1-ssh.sh` exports it to `ssh` (and so to cloudflared) only, and takes the
private key out of the environment before it starts any other program.

The CI private key exists only in the `production` environment. `rotate-key` creates
the pair in a new directory under `$XDG_RUNTIME_DIR` (tmpfs, mode 700; it refuses any
other file system), sends the private key to GitHub and runs the tunnel check with it,
then removes it with `shred -u`. Only the public key stays, in
`~/.config/infrastructure/arm-1-ci-ed25519.pub`. GitHub does not show a secret again:
**a lost private key means `rotate-key`**.

`bootstrap/arm-1/github-env.sh` follows the rules of `bootstrap/state/github-env.sh`
(stdin only, owner check). The two self-tests split the workflow's secrets: the
`bootstrap/state` test requires that its `push` sets exactly the non-`ARM1_*` ones,
the `bootstrap/arm-1` test that `push` and `rotate-key` set exactly the `ARM1_*` ones.

```sh
bootstrap/arm-1/github-env.sh push          # 6 entries, after the host key check
bootstrap/arm-1/github-env.sh rotate-key    # first key or a new one: VM, GitHub, check
bootstrap/arm-1/github-env.sh rotate-token  # new service token, then push
```

### Rotation

- **CI key pair**: `rotate-key` renames the old public key to
  `arm-1-ci-ed25519.pub.old-<time>`, runs `vm-env.sh ci-user`, which replaces the
  marked key line on arm-1 (the old key stops working at once), sets
  `ARM1_SSH_PRIVATE_KEY`, and checks SSH through the tunnel when `cloudflared` is on
  the laptop's PATH. If `rotate-key` fails after the key line was replaced on arm-1, CI
  is cut off until `rotate-key` runs again; the owner's own login is not affected.
- **Service token**: valid for one year from its creation (`duration = "8760h"`);
  rotate before it expires. `rotate-token` plans only the token and the policy that
  names it (`-replace` of the token, `-target` of the policy) into a plan file on
  tmpfs, asks before it applies exactly that file, then runs `push`. The new token is
  created before the old one is deleted, but the old one stops working before `push`
  ends.

No CI job that uses arm-1 may be in flight during either rotation.

### Kill switches

Either one cuts CI off from arm-1; open sessions run until they end.

1. **Revoke the service token** `arm-1-ci` in the Zero Trust dashboard. Access then
   refuses every connection to both hostnames, and cloudflared on arm-1 refuses any
   request without a valid Access token. To restore it:
   `bootstrap/arm-1/run.sh apply` (the plan should show a new token), then
   `github-env.sh push`. Not yet tried.
2. **Remove the CI key**: `bootstrap/arm-1/vm-env.sh remove-ci-key` removes the line
   marked `arm-1-ci-tunnel-key` from the CI user's `authorized_keys`, after a copy
   (`authorized_keys.bak-<time>`); every other line stays. To restore it:
   `vm-env.sh ci-user` (same public key) or `rotate-key` (new key).

## authentik on arm-1

Written, not yet applied. The Secrets of the namespace `authentik`
([bootstrap.md](bootstrap.md#secrets-for-authentik)) never pass through GitHub or a
pipeline state: they are made on the laptop or on arm-1 and reach the cluster over the
owner's SSH session. `stacks/authentik` names them only. The database passwords are
generated by CloudNativePG inside the cluster; the superuser Secret is disabled.

| Secret                  | Made by                                   | Readers                     |
| ----------------------- | ----------------------------------------- | --------------------------- |
| `cloudflared-authentik` | Cloudflare, `bootstrap/arm-1` local state | cloudflared pod             |
| `backup-s3`             | Oracle, `bootstrap/state` local state     | Barman Cloud in the DB pod  |
| `authentik-secret-key`  | `openssl rand 60` on arm-1                | authentik server and worker |
| `authentik-bootstrap`   | hash of the owner's password, on arm-1    | authentik, first start only |
| `<cluster>-app`         | CloudNativePG                             | authentik, operator         |

Anyone with root on arm-1 (the owner, and the CI key: see
[arm-1 CI access](#arm-1-ci-access)) can read them.

### Rotation for authentik

- **Backup S3 key, with two keys overlapping** (Oracle allows two Customer Secret Keys
  per user): `bootstrap/state/run.sh state rm
  oci_identity_domains_customer_secret_key.backup_s3` (the old key stays valid in
  Oracle), `bootstrap/state/run.sh plan -out=key.tfplan` (1 to add), apply it,
  `bootstrap/arm-1/vm-env.sh authentik-secrets`, check that WAL archiving continues
  (`ContinuousArchiving` condition of the Cluster), then delete the old key in the
  OCI Console (identity domain, user `authentik-backup-s3`, Customer secret keys).
  Barman Cloud reads the Secret for every command, so no restart is needed. Not yet
  performed.
- **Tunnel token**: `bootstrap/arm-1/run.sh plan -replace=cloudflare_zero_trust_tunnel_cloudflared.authentik
  -out=tunnel.tfplan`, apply it, then `vm-env.sh authentik-secrets`, which restarts
  cloudflared. The login page is down from the apply until the restart. Not yet
  performed.
- **`AUTHENTIK_SECRET_KEY`: never rotated.** authentik signs sessions and other data
  with it; a new key logs everybody out and makes data signed with the old key
  unreadable. `vm-env.sh` keeps the existing Secret.
- **akadmin password**: change it in authentik. The hash in `authentik-bootstrap` is
  read on the first start only; the owner may delete that Secret afterwards
  (`stacks/authentik` references it as optional).

## Oracle Vault

Every other secret goes into the Oracle Vault from `bootstrap/state` (applied, still
empty): a shared vault (`DEFAULT` type) with a software-protected AES-256 master key,
both free. The plan fails if either changes to a paid type, and the quota
`no-private-vault` forbids paid Virtual Private Vaults. The CI service user may read
and manage secrets in this vault only, with this key only.

- Owner-entered secrets (for example OAuth client secrets) are created in the OCI
  Console and adopted with `tofu import` plus
  `lifecycle { ignore_changes = [secret_content] }`. Never write their value from
  OpenTofu.
- Secrets generated during a run are written by OpenTofu.
- `micro-1` keeps its own local `secrets.env`.

Every generated secret (webhook secret, bearer token, database passwords, state
passphrase) is at least 32 random bytes:

```sh
openssl rand -base64 32
```
