# Secrets and rotation

No secret is in this repository. Every OpenTofu variable or output that carries a
secret or an account identifier is `sensitive = true`, because Digger posts plans as
public pull request comments.

How to reach authentik and its database, and how to read each of its secrets:
[authentik.md](authentik.md#access).

Secrets live in three kinds of places:

- the GitHub environment `production`: only what a Digger job needs before it can
  reach OCI;
- the Oracle Vault from `bootstrap/state`: a copy of every authentik value
  (not yet written; see [Oracle Vault](#oracle-vault));
- local OpenTofu state, the VMs and the owner's password manager: the rest, listed in
  [Secrets not in the Vault](#secrets-not-in-the-vault).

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

The host key is read over the owner's own SSH session, not through the
CI tunnel, and stored without its comment. `push` shows its fingerprint and sets nothing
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

Made on 2026-12-13 by `vm-env.sh authentik-secrets`; nothing in the cluster uses
them yet. The Secrets of the namespace `authentik`
([bootstrap.md](bootstrap.md#secrets-for-authentik)) never pass through GitHub or a
pipeline state: they are made on the laptop or come from the laptop's local OpenTofu
state, get an Oracle Vault copy, and reach the cluster over the owner's SSH session.
`stacks/authentik` names them only. CloudNativePG takes the database owner's password
from `authentik-db-owner`; the superuser Secret is disabled.

| Secret                  | Key                                 | Made by                                   | Vault secret name                       | Readers                     |
| ----------------------- | ----------------------------------- | ----------------------------------------- | --------------------------------------- | --------------------------- |
| `cloudflared-authentik` | `token`                             | Cloudflare, `bootstrap/arm-1` local state | `authentik-tunnel-token`                | cloudflared pod             |
| `authentik-env`         | `AUTHENTIK_WEB__BASE_URL`           | `arm-1.vars`                              | `authentik-base-url`                    | authentik server and worker |
| `backup-s3`             | `ACCESS_KEY_ID`                     | Oracle, `bootstrap/state` local state     | `authentik-backup-s3-access-key-id`     | Barman Cloud in the DB pod  |
| `backup-s3`             | `ACCESS_SECRET_KEY`                 | Oracle, `bootstrap/state` local state     | `authentik-backup-s3-secret-access-key` | Barman Cloud in the DB pod  |
| `backup-s3`             | `ENDPOINT_URL`                      | `bootstrap/state` local state             | `authentik-backup-s3-endpoint`          | Barman Cloud in the DB pod  |
| `backup-s3`             | `REGION`                            | `bootstrap/state` local state             | `authentik-backup-s3-region`            | Barman Cloud in the DB pod  |
| `authentik-secret-key`  | `AUTHENTIK_SECRET_KEY`              | `openssl rand 60` on the laptop           | `authentik-secret-key`                  | authentik server and worker |
| `authentik-db-owner`    | `password`                          | `openssl rand -base64 32` on the laptop   | `authentik-db-owner-password`           | authentik, CloudNativePG    |
| `authentik-bootstrap`   | `AUTHENTIK_BOOTSTRAP_PASSWORD_HASH` | hash of the owner's password, on laptop   | `authentik-bootstrap-password-hash`     | authentik, first start only |
| `authentik-turnstile`   | `site_key`                          | Cloudflare, `bootstrap/arm-1` local state | `authentik-turnstile-site-key`          | `stacks/identity` plan      |
| `authentik-turnstile`   | `secret_key`                        | Cloudflare, `bootstrap/arm-1` local state | `authentik-turnstile-secret-key`        | `stacks/identity` plan      |
| none (Vault only)       | akadmin password                    | the owner, at the `vm-env.sh` prompt      | `authentik-admin-password`              | the owner                   |

Anyone with root on arm-1 (the owner, and the CI key: see
[arm-1 CI access](#arm-1-ci-access)) can read the Secrets, and so can every Digger job
that gets the k3s kubeconfig, which is cluster admin ([platform.md](platform.md)): a
plan from a pull request's head, once the owner approves it, could read every working
copy in namespace `authentik`. CI cannot read the Vault copies; it can read every
working copy in namespace `authentik` (cluster-admin kubeconfig, root over SSH). The
owner's plan review is the barrier. Only the owner's OCI session reads the Vault copies
(see [Oracle Vault](#oracle-vault)).
The tunnel token and the backup key were in the laptop's encrypted local state before
they had a Vault copy; they stay there too.

The akadmin password itself is in the Vault (`authentik-admin-password`) and in the
owner's password manager, never on arm-1: the cluster holds only its hash.

`authentik-turnstile` is made by `vm-env.sh turnstile-secrets` (recipe
`just arm1-turnstile-secrets`), not by `authentik-secrets`; `stacks/identity` copies
both keys into its captcha stage ([identity.md](identity.md#turnstile-before-login)).
Not yet made.

pgAdmin's Secrets are in namespace `pgadmin`, made by `vm-env.sh pgadmin-secrets`
(recipe `just arm1-pgadmin-secrets`), with Vault names `authentik-pgadmin-*`; table
and rotation in [pgadmin.md](pgadmin.md#secrets). Not yet made.

### Rotation for authentik

Each recipe updates the Vault copy in the same step as the working copy:
`vm-env.sh authentik-secrets` adds a Vault version for every changed value before it
writes anything to arm-1. Afterwards `bootstrap/arm-1/vm-env.sh check` must print nine
`match` lines and a line for the akadmin password.

- **Backup S3 key, with two keys overlapping** (Oracle allows two Customer Secret Keys
  per user): `bootstrap/state/run.sh state rm
  oci_identity_domains_customer_secret_key.backup_s3` (the old key stays valid in
  Oracle), `bootstrap/state/run.sh plan -out=key.tfplan` (1 to add), apply it,
  `oci session authenticate`, `bootstrap/arm-1/vm-env.sh authentik-secrets` (new Vault
  versions of the key ID and secret, then `backup-s3`), check that WAL archiving
  continues (`ContinuousArchiving` condition of the Cluster), then delete the old key
  in the OCI Console (identity domain, user `authentik-backup-s3`, Customer secret
  keys). Barman Cloud reads the Secret for every command, so no restart is needed. Not
  yet performed.
- **Tunnel token**: `bootstrap/arm-1/run.sh plan -replace=cloudflare_zero_trust_tunnel_cloudflared.authentik
  -out=tunnel.tfplan`, apply it, then `vm-env.sh authentik-secrets`, which adds a
  Vault version and restarts cloudflared. The login page is down from the apply until
  the restart. Not yet performed.
- **Turnstile secret key**, only if it leaked: rotate it in the Cloudflare dashboard
  (Turnstile, the widget, **Rotate secret key**; old and new are both valid for two
  hours), `just arm1 plan -refresh-only -out=ts.tfplan` and `just arm1 apply
  ts.tfplan`, so the state holds the new secret (provider 5.30.0 reads the widget
  with Cloudflare's widget details call, whose answer includes `secret`, and stores
  that answer in state: `internal/services/turnstile_widget/resource.go`, `Read`),
  then `just arm1-turnstile-secrets` and apply `stacks/identity`, all within the two
  hours. `vm-env.sh check` compares the Secret with its Vault copy only, not with
  `bootstrap/arm-1` state and not with the captcha stage's `private_key` in authentik:
  after a rotation it says `match` before `turnstile-secrets` has run, so run it
  anyway. Not yet performed.
- **`AUTHENTIK_SECRET_KEY`: never rotated.** authentik signs sessions and other data
  with it; a new key logs everybody out and makes data signed with the old key
  unreadable. `vm-env.sh` never replaces it, on arm-1 or in the Vault.
- **Database owner password**, only if it leaked: add a Vault version of
  `authentik-db-owner-password` with a new value (see
  [Writing a new version](#writing-a-new-version), generated variant), then on arm-1
  `sudo k3s kubectl -n authentik delete secret authentik-db-owner`, then
  `vm-env.sh restore-secrets`, which creates it again from the Vault. The CloudNativePG
  instance manager sets the role's password whenever that Secret's resource version
  changes (`reconcileUser` in `internal/management/controller/instance_controller.go`,
  release-1.31). Then `sudo k3s kubectl -n authentik rollout restart deployment
  authentik-server authentik-worker`. authentik cannot reach the database between the
  password change and the restart. Not yet performed.
- **akadmin password**: change it in authentik (user interface, Settings, Change
  password), in the password manager, and in the Vault: a new version of
  `authentik-admin-password`, typed at the prompt as in
  [Writing a new version](#writing-a-new-version). `vm-env.sh check` then reports the
  password as different from the bootstrap hash, which is expected. The hash
  in `authentik-bootstrap` and its Vault copy then describe the first password only.
  Both stay: `stacks/authentik` requires the Secret, so authentik never starts
  without a bootstrap password and an open initial setup. authentik applies the hash
  only while the instance is not yet set up ("Only read on the first startup",
  authentik docs, "Automated install"; `authentik/core/setup/signals.py` skips it
  once setup is done), so an old hash never resets the password.

## Oracle Vault

The vault from `bootstrap/state`: a shared vault (`DEFAULT` type) with a
software-protected AES-256 master key, both free. The plan fails if either changes to
a paid type, and the quota `no-private-vault` forbids paid Virtual Private Vaults.
Applied. Since `vm-env.sh authentik-secrets` ran on 2026-12-13 it holds the ten
authentik secrets above.

- Values that must not be in any OpenTofu state are written from the laptop with the
  owner's OCI CLI session, as `vm-env.sh` does for authentik.
- Owner-entered secrets (for example OAuth client secrets) are created in the OCI
  Console and adopted with `tofu import` plus
  `lifecycle { ignore_changes = [secret_content] }`. Never write their value from
  OpenTofu.
- `micro-1` keeps its own local `secrets.env`.

### Free tier limits

Oracle's [Always Free resources](https://docs.oracle.com/en-us/iaas/Content/FreeTier/freetier_topic-Always_Free_Resources.htm)
page, section Vault: "All master encryption keys protected by software are free", "150
total Always Free secrets (across any number of vaults)" and "40 secret versions of
any given secret (including up to 20 in some form of active use and 20 pending
deletion)". Virtual private vaults are not included. Step 4 of milestone 2 adds 10
secrets, 10 of 150; with step 6, the GitHub and Apple sources, Turnstile and pgAdmin
the items of `bootstrap/arm-1/vm-env.sh` make 27 of 150. Each rotation adds one
version of the secrets it changes; a secret near 20 versions needs its old versions
scheduled for deletion first.

### Names

`<service>-<value>`, lowercase with hyphens: the service the value belongs to, then
what it is, close to the Secret and key it mirrors (`authentik-backup-s3-region` for
`backup-s3`/`REGION`). Each secret's description names its working copy, for example
`backup-s3/REGION in namespace authentik on arm-1, bootstrap/arm-1/vm-env.sh`. Names
and descriptions hold no values or identifiers.

### Who may read and write

- **The owner**, with the session of `oci session authenticate` on the laptop. The
  owner's user administers the tenancy, so creating, updating and reading secrets
  needs no new policy.
- **The CI user** (`github-ci` policy): `use vaults` and `use keys` on this vault and
  key, `inspect secrets` in this vault (names and metadata, no content), and
  `manage secrets` and `read secret-bundles` in this vault for every secret whose name
  does not start with `authentik-`
  (`target.secret.name != /authentik-*/`; the variable from
  [Vault policy reference](https://docs.oracle.com/en-us/iaas/Content/Identity/Reference/keypolicyreference.htm),
  the pattern syntax from
  [Policy Syntax](https://docs.oracle.com/en-us/iaas/Content/Identity/Concepts/policysyntax.htm)).
  So no Digger job can read, change or schedule the deletion of an authentik Vault
  copy; the working copies on arm-1 stay readable from CI (see
  [authentik on arm-1](#authentik-on-arm-1)). No pipeline reads the Vault yet. A request that carries no secret name fails the
  condition and is declined ("Variables Not Applicable to a Request Result in a
  Declined Request", same page); listing works through `inspect secrets`. Oracle
  accepted the statements with `!=` against the pattern (apply on 2026-12-13). Not yet
  tested: that it evaluates them as intended, and whether
  `CreateSecret` carries `target.secret.name` (if not, CI cannot create secrets until
  the policy grants it separately).

  Owner test, not yet run. It needs the CI identity, which exists only inside an
  approved `production` job after the `OCI login` step of
  `.github/workflows/digger_workflow.yml`. Use two dummy secrets, never a real
  authentik copy, so that a failed restriction leaks nothing into the public log:

  1. On the laptop, create `ci-policy-test` and `authentik-ci-policy-test` in the vault,
     each with the value `test` (as in [Writing a new version](#writing-a-new-version),
     with `create-base64`).
  2. On a throwaway branch, add a step after `OCI login` with
     `env: { OCI_TENANCY_OCID: ${{ secrets.OCI_TENANCY_OCID }} }`. It looks the vault
     up at run time and prints only exit codes and names:

     ```sh
     vault=$(oci kms management vault list --compartment-id "$OCI_TENANCY_OCID" --all \
       --query 'data[?"display-name"==`secret-store` && "lifecycle-state"==`ACTIVE`].id | [0]' \
       --raw-output 2>/dev/null)
     echo "vault lookup: exit $?"
     [[ -n $vault ]] || { echo "vault lookup: no vault; test void"; exit 1; }
     for n in ci-policy-test authentik-ci-policy-test; do
       oci secrets secret-bundle get-secret-bundle-by-name --vault-id "$vault" \
         --secret-name "$n" >/dev/null 2>&1
       echo "$n: exit $?"
     done
     ```

     Never put the vault's OCID in the workflow file or in any commit: the pull
     request's `refs/pull/<n>/head` keeps it after the branch is deleted. The lookup
     may itself be declined, because the CI user's `use vaults` carries a
     `target.vault.id` condition that a list request may not have; then the run prints
     `test void`. In that case give the step the OCID through a temporary secret of the
     `production` environment instead, and delete that secret after the run.
  3. Open a normal pull request, not a draft (`digger.yml` sets
     `allow_draft_prs: false`, so a draft gets no Digger job), approve its
     `production` run, and expect `ci-policy-test: exit 0` and a non-zero exit for
     `authentik-ci-policy-test` (Oracle answers `NotAuthorizedOrNotFound`). Never merge
     it: close it, delete the branch, and schedule both test secrets for deletion in
     the Console.

### Reading a secret

These commands print the secret to the terminal. Agents never run them.

```sh
export OCI_CLI_PROFILE=DEFAULT OCI_CLI_AUTH=security_token
~/.local/bin/oci session authenticate
vault=$(bootstrap/state/run.sh output -raw vault_id)
compartment=$(bootstrap/state/run.sh output -raw vault_compartment_id)
~/.local/bin/oci vault secret list --compartment-id "$compartment" --vault-id "$vault" --all \
  --query 'data[].["secret-name", "lifecycle-state"]' --output table
~/.local/bin/oci secrets secret-bundle get-secret-bundle-by-name --vault-id "$vault" \
  --secret-name authentik-secret-key --query 'data."secret-bundle-content".content' \
  --raw-output | base64 -d; echo
```

`get-secret-bundle-by-name` returns the version marked `CURRENT` unless `--stage`,
`--version-number` or `--secret-version-name` says otherwise. In the Console: the
vault `secret-store`, Secrets, the secret, its Versions list, then the Actions menu of
a version, "View Secret Contents", with "Show decoded Based64 digit"
([Getting a Secret's Contents](https://docs.oracle.com/en-us/iaas/Content/secret-management/Tasks/get-secrets-contents.htm)).

### Writing a new version

Updating the content creates a new version and makes it current. The value goes to
the CLI as JSON on stdin; `--from-json file:///dev/stdin` keeps it out of the argument
list and the shell history. Typed at a prompt that does not echo:

```sh
id=$(~/.local/bin/oci vault secret list --compartment-id "$compartment" --vault-id "$vault" \
  --name authentik-tunnel-token --lifecycle-state ACTIVE --query 'data[0].id' --raw-output)
IFS= read -rs v
printf '{"secretContentContent": "%s"}' "$(printf '%s' "$v" | base64 -w0)" |
  ~/.local/bin/oci vault secret update-base64 --secret-id "$id" --force \
    --from-json file:///dev/stdin >/dev/null
unset v
```

Generated, never shown:

```sh
printf '{"secretContentContent": "%s"}' "$(openssl rand -base64 32 | tr -d '\n' | base64 -w0)" |
  ~/.local/bin/oci vault secret update-base64 --secret-id "$id" --force \
    --from-json file:///dev/stdin >/dev/null
```

`vm-env.sh` writes the same way, with `create-base64` for a new secret. Commands and
options: OCI CLI reference for
[`vault secret create-base64`](https://docs.oracle.com/en-us/iaas/tools/oci-cli/latest/oci_cli_docs/cmdref/vault/secret/create-base64.html),
[`vault secret update-base64`](https://docs.oracle.com/en-us/iaas/tools/oci-cli/latest/oci_cli_docs/cmdref/vault/secret/update-base64.html),
[`vault secret list`](https://docs.oracle.com/en-us/iaas/tools/oci-cli/latest/oci_cli_docs/cmdref/vault/secret/list.html),
[`secrets secret-bundle get`](https://docs.oracle.com/en-us/iaas/tools/oci-cli/latest/oci_cli_docs/cmdref/secrets/secret-bundle/get.html),
[`get-secret-bundle-by-name`](https://docs.oracle.com/en-us/iaas/tools/oci-cli/latest/oci_cli_docs/cmdref/secrets/secret-bundle/get-secret-bundle-by-name.html)
and [`session validate`](https://docs.oracle.com/en-us/iaas/tools/oci-cli/latest/oci_cli_docs/cmdref/session/validate.html).
The request bodies were checked offline against a local stand-in server with OCI CLI
3.98.0: the content arrives in the body, not in the command line. First run against
the vault on 2026-12-13 (`authentik-secrets`, `check`).

### Secrets not in the Vault

Existing secrets stay where they are; none was moved. Eight secrets from milestone 1
and `bootstrap/arm-1` have no Vault copy:

1. `OCI_CLIENT_SECRET`: `production` environment, `bootstrap/state` local state.
2. `STATE_S3_SECRET_ACCESS_KEY`: `production` environment, `bootstrap/state` local
   state.
3. `STATE_PASSPHRASE`: `production` environment, the owner's password manager, the
   laptop.
4. `ARM1_ACCESS_CLIENT_SECRET`, the `arm-1-ci` service token: `production`
   environment, `bootstrap/arm-1` local state.
5. `ARM1_SSH_PRIVATE_KEY`, the CI SSH key: `production` environment only.
6. The micro-1 tunnel token: `bootstrap/micro-1` local state, micro-1's `secrets.env`.
7. The `arm-1-ci` tunnel token: `bootstrap/arm-1` local state,
   `/etc/cloudflared-arm-1/token` on arm-1.
8. micro-1's `secrets.env`, several values: the generated Digger secrets and the
   GitHub App's client secret, private key and webhook secret.

The `production` environment also holds 15 identifiers that are not secrets.

### Generated secrets

Every generated secret (webhook secret, bearer token, database passwords, state
passphrase) is at least 32 random bytes:

```sh
openssl rand -base64 32
```
