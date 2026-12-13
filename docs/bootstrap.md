# Bootstrap from the laptop

`bootstrap/` is applied from the owner's laptop only, never by the pipeline: Digger
cannot deploy the backend it runs on, nor the state bucket and OIDC trust it needs.
Agents cannot run these steps: they need the state passphrase.

## Files in `~/.config/infrastructure/`

Outside the repository; `INFRA_CONFIG_DIR` overrides the directory. Names and
purpose only:

| File                  | Purpose                                                                  |
| --------------------- | ------------------------------------------------------------------------ |
| `bootstrap.vars`      | exports tenancy, region, identity domain URL, repository and bucket name |
| `state-passphrase`    | state encryption passphrase, mode 600, also in the password manager      |
| `stack-oci.vars`      | exports the availability domains and the budget alert email              |
| `import-stack-oci.sh` | one-time `tofu import` of the existing resources, with their OCIDs       |
| `micro-1.vars`        | exports the Cloudflare account id, zone id, hostname and `MICRO1_SSH`    |
| `cloudflare-token`    | Cloudflare API token (Tunnel Edit, DNS Edit on the zone), mode 600       |

## The `run.sh` wrappers

All three load their inputs from the files above, so that no identifier or secret is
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
`docker compose up -d` once the local `secrets.env` exists with mode 600. `vm-env.sh init`
(laptop) creates that file on the VM without showing a value: random secrets are
generated there, the tunnel token is piped over SSH, and the GitHub App values stay
empty until the App exists. `vm-env.sh copy-ui-password` puts the web UI password
into the clipboard. `vm-env.sh prepare-app`, `set-app` and `install-policy` create
the GitHub App and install the access policy; see
[Create the GitHub App](pipeline.md#create-the-github-app).
