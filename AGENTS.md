# Working rules for coding agents

This repository is public. Read `README.md` first for the architecture, status and
layout.
The rules below always apply. Read the files under "Details" before working on their topic.

## GitHub account

- Always work as `comdotlinux`. The active `gh` account is global to the machine, and
  another terminal can run `gh auth switch` at any time. On 2026-12-14 a merge ran as
  the wrong account and was refused. So check the account every time, not once per
  session.
- Run `/usr/bin/gh auth status --active` immediately before every `gh` command that
  creates or changes something (PR create, merge or comment, variable set, workflow run)
  and before every `git push`, in the same shell command. Stop if the active account is
  not `comdotlinux`, then run `/usr/bin/gh auth switch -u comdotlinux`. Example:
  `/usr/bin/gh auth status --active 2>&1 | grep -q 'account comdotlinux ' && /usr/bin/gh pr merge <n>`.
  Call `gh` by absolute path.
- Commits use the repository-local identity (`git config user.name` /
  `user.email`); never change global git config.
- No attribution lines, no session links in commits, pull requests or comments.

## No secrets, no identifiers

- Never commit passwords, tokens, keys, kubeconfigs, state files, plan files,
  `.tfvars` with real values, `secrets.env` or `.env` files. `.gitignore` covers
  them; check `git status` before every commit.
- Keep account identifiers out of tracked files: no OCIDs, no VM IPs, no personal
  email, no real hostnames. Use variables and placeholders such as
  `auth.example.org`. The Oracle region name is allowed: it does not identify the
  account.
- Every OpenTofu variable or output that carries an identifier or secret is
  `sensitive = true`: Digger posts plan output as public pull request comments.
  Known exception: the provider-computed `id` (OCID) of each resource that a plan
  changes appears in the plan comment. `-concise` on plan and apply keeps refresh lines out of the log.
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
- `bootstrap/` and the one-time import into `stacks/oci` run from the owner's laptop
  only, never by the pipeline. Agents cannot run them: they need the state passphrase.
- A plan that replaces or destroys either VM is a stop: report it, do not apply.
- Never open port 6443 or any other inbound port on your own; ingress goes through
  Cloudflare tunnels. Show the owner any security list or firewall change first.
- No file deletion, no hostname changes, no sshd config edits.
- Shell scripts: `#!/usr/bin/env bash`, must pass `shellcheck`.
- New commands: a `justfile` recipe for every command; logic (conditions, loops,
  secrets, SSH) goes into a tested script that the recipe calls, never into the recipe
  ([tooling.md](docs/tooling.md#rule-for-new-commands)). Replaced scripts move to
  `legacy/`, never deleted.
- OpenTofu: `tofu fmt -recursive`; `tofu validate` must pass in every stack.
- Pin versions; pin third-party GitHub Actions to full commit SHAs.
- PostgreSQL: use major version 19 wherever possible, otherwise the newest major below it.
- Check current docs before writing code against a provider, chart or action.

## Documentation

- Keep `README.md` and its Mermaid diagram up to date whenever the architecture
  changes, in the same pull request as the change. Mark what is planned versus
  built; never describe something as working before it has run.
- Details belong in `docs/<topic>.md`, linked from this file in one line. Markdown
  must pass `markdownlint-cli2` (CI job `Markdown lint`).

## Details

- [Pipeline](docs/pipeline.md): Digger flow, guards, what is untested; workflows, `scripts/`.
- [Bootstrap](docs/bootstrap.md): laptop-only steps, `run.sh`, import; `bootstrap/`.
- [Secrets and rotation](docs/secrets-and-rotation.md): pipeline secrets, `github-env.sh`.
- [Repository hardening](docs/repository-hardening.md): GitHub settings and known gaps.
- [k3s](docs/k3s.md): `stacks/k3s`, k3s config, arm-1 firewall rules, kubeconfig, upgrades.
- [Tooling](docs/tooling.md): `mise.toml`, `justfile`, `just --list`; which recipes are laptop-only.
- [Platform](docs/platform.md): `stacks/platform`, operators, versions, `arm1-kube.sh` API access.
- [SSH access](docs/ssh-access.md): owner SSH to both VMs via Cloudflare Access, `just ssh-config`, break-glass.
- [VM updates](docs/vm-updates.md): daily unattended Ubuntu updates and night reboots on both VMs, `just vm-auto-updates`.
- [authentik](docs/authentik.md): `stacks/authentik`, backups, access runbook (authentik, PostgreSQL), secrets inventory.
- [Identity](docs/identity.md): step 6, Google sign-in and OIDC demo; `stacks/identity`, owner runbook (Google console, `identity-iac` role, API token), `vm-env.sh identity-secrets`.
- [pgAdmin](docs/pgadmin.md): `stacks/pgadmin`, forward auth via Traefik and the embedded outpost, header trust, database opt-in, owner runbook (`pgadmin-iac` role, `vm-env.sh pgadmin-secrets`, PostgreSQL roles).
