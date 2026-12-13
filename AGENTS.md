# Working rules for coding agents

This repository is public. Read `README.md` first for the architecture and status.

## GitHub account

- Always work as `comdotlinux`. At the start of every session run
  `/usr/bin/gh auth switch -u comdotlinux`, and confirm with `/usr/bin/gh auth status`
  before any `gh` command that creates or changes something. Call `gh` by absolute
  path.
- Commits use the repository-local identity (`git config user.name` /
  `user.email`); never change global git config.
- No attribution lines, no session links in commits, pull requests or comments.

## No secrets, no identifiers

- Never commit passwords, tokens, keys, kubeconfigs, state files, plan files,
  `.tfvars` with real values, `secrets.env` or `.env` files. `.gitignore` covers
  them; check `git status` before every commit.
- Keep account identifiers out of tracked files: no OCIDs, no VM IPs, no personal
  email, no real hostnames, no tenancy region. Use variables and placeholders such as
  `auth.example.org`.
- Every OpenTofu variable or output that carries an identifier or secret is
  `sensitive = true`: Digger posts plan output as public pull request comments.
  Known exception: the provider-computed `id` (OCID) of each resource that a plan
  changes appears in the plan comment. `-concise` keeps refresh lines out of the log.
- Every generated secret is at least 32 random bytes (`openssl rand -base64 32`).
- Never read secrets on the workstation: `~/.oci/config`, key files, `.env` files,
  kubeconfigs, tokens.

## Cost

The project must never cost money.

- Before creating any Oracle resource, confirm it is Always Free and inside the
  quotas. If unsure, ask the owner.
- Never delete or loosen the quota policies `always-free-cap`,
  `always-free-cap-services`, `no-private-vault` or the budget `always-free-guard`
  without asking.
- Oracle Vault: only `vault_type = "DEFAULT"` and keys with
  `protection_mode = "SOFTWARE"`. Never a Virtual Private Vault or HSM keys.
- No new block volumes and nothing above the "Balanced" performance level. Keep
  Object Storage under 10 GB in the Standard tier.

## Changes

- Every infrastructure change goes through a pull request: Digger plans it and the
  owner approves the `production` environment run before apply.
- `bootstrap/` is applied from the owner's laptop only, never by the pipeline.
- The one-time `tofu import` into `stacks/oci` also runs from the owner's laptop,
  through `stacks/oci/run.sh` (see README). Agents cannot run it: it needs the
  state passphrase.
- A plan that replaces or destroys either VM is a stop: report it, do not apply.
- Never open port 6443 or any other inbound port on your own; ingress goes through
  Cloudflare tunnels. Show the owner any security list or firewall change first.
- No file deletion, no hostname changes, no sshd config edits.
- Shell scripts: `#!/usr/bin/env bash`, must pass `shellcheck`.
- OpenTofu: `tofu fmt -recursive`; `tofu validate` must pass in every stack.
- Pin versions; pin third-party GitHub Actions to full commit SHAs.
- PostgreSQL: use major version 19 wherever possible, otherwise the newest major below it.
- Check current docs before writing code against a provider, chart or action.

## Documentation

Keep `README.md` and its Mermaid diagram up to date whenever the architecture
changes, in the same pull request as the change. Mark what is planned versus built;
never describe something as working before it has run.

## Layout

```
stacks/oci/        pipeline: VMs, network, quotas, budget (milestone 1)
stacks/k3s/        planned: k3s on arm-1
stacks/platform/   planned: cert-manager, CloudNativePG, Barman plugin, cloudflared
stacks/authentik/  planned: database, backups, authentik
stacks/identity/   planned: authentik sources, groups, apps, bindings
bootstrap/state/   laptop: state bucket, S3 key user, OIDC trust, Vault secret store
bootstrap/micro-1/ laptop + VM: tunnel, DNS, Digger backend
scripts/           guard and OCI login used by the Digger workflow
```

## Planning and applying through Digger

1. Open a pull request that changes a stack. Digger comments `digger plan` output.
2. Read the plan: no replacement or destruction of the VMs, no identifiers in clear.
3. Comment `digger apply`; the owner approves the `production` environment run.
4. Merge after a successful apply.

Secrets: only the OIDC client id and secret, the S3 key and the state passphrase
live in the GitHub `production` environment. Everything else goes into the Oracle
Vault from `bootstrap/state`. Owner-entered secrets are created in the OCI Console
and adopted with `tofu import` plus `lifecycle { ignore_changes = [secret_content] }`;
never write their value from OpenTofu.

Rotation of long-lived secrets (S3 Customer Secret Key, OIDC client secret, state
passphrase): create the new value, update the `production` environment secret, run a
plan, then revoke the old value.
