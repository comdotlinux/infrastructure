# infrastructure

Personal infrastructure on the Oracle Cloud **Always Free** tier, declared in
[OpenTofu](https://opentofu.org) and applied through pull requests with
[Digger](https://github.com/diggerhq/digger). The goal: an
[authentik](https://goauthentik.io) identity provider on single-node k3s, with its
PostgreSQL database run by CloudNativePG, and nothing of it ever costing money.

> **Status: work in progress.** Milestone 1 (the pipeline) is being built. The
> table below says what exists and what is still a plan. Nothing listed as
> "planned" works yet.

| Part | Status |
|---|---|
| Repository, CI lint and secret scan (`ci.yml`) | built |
| Digger workflow, guard job, spec masking, OPA access policy, OIDC login script | written, not yet run |
| `bootstrap/state`: state bucket, S3 key user, OIDC trust | applied; token exchange and S3 access not yet tested |
| `bootstrap/state`: Oracle Vault secret store, vault quota | applied; holds no secrets yet |
| `bootstrap/micro-1`: tunnel, DNS, Digger backend on Docker Compose | written, not yet applied |
| `stacks/oci`: existing VMs, network, quotas, budget | imported into the remote state from the laptop; plan shows no changes. Not yet planned through the pipeline |
| k3s, CloudNativePG, authentik, Google sign-in (milestone 2) | planned |

## Architecture

```mermaid
flowchart LR
  dev([Owner]) -->|pull request, comment| gh[GitHub repo]
  gh -->|webhook| cf1[Cloudflare tunnel]
  subgraph oci[Oracle Cloud Always Free]
    subgraph micro[micro-1: E2.1.Micro, 1 GB]
      cfd1[cloudflared] --> digger[Digger backend]
      digger --> pg1[(postgres)]
    end
    subgraph arm[arm-1: A1.Flex, 4 OCPU, 24 GB]
      k3s[k3s] --> traefik[Traefik]
      traefik --> ak[authentik]
      ak --> cnpg[(CloudNativePG<br/>PostgreSQL 19)]
      traefik --> apps[apps behind<br/>authentik outpost]
      cfd2[cloudflared]
    end
    os[(Object Storage<br/>state + backups)]
    iam[IAM identity domain<br/>OIDC trust]
    vault[(Oracle Vault<br/>secrets, empty)]
  end
  cf1 --> cfd1
  digger -->|workflow_dispatch| gha[GitHub Actions<br/>hosted runner]
  gha -->|OIDC token exchange| iam
  gha -->|tofu plan / apply| oci
  gha -->|state| os
  gha -->|read secrets| vault
  cnpg -->|Barman backups| os
  user([Visitors]) --> cf2[Cloudflare tunnel] --> cfd2 --> traefik
```

- **micro-1** runs the Digger backend (Docker Compose: `digger_backend`, PostgreSQL
  19, `cloudflared`; images pinned by digest). It only receives GitHub webhooks, keeps
  locks and starts jobs. Its tunnel forwards only `/github/webhook` and the `/repos/`
  and `/orgs/` API paths the Digger CLI calls; the GitHub App setup paths are routed
  only while `enable_github_app_setup = true` (set it while creating and installing
  the GitHub App, then back to `false`). Everything else answers 403 at Cloudflare (not 404: the Digger CLI treats a 404 on the policy path as "no policy" and allows the job).
- **GitHub Actions** hosted runners run `tofu plan` and `tofu apply`. They never run
  inside the cluster, because OpenTofu is what builds the cluster.
- **arm-1** will run k3s, CloudNativePG and authentik (milestone 2, planned).
- **Ingress** uses Cloudflare tunnels: `cloudflared` connects outbound, so no inbound
  port other than SSH is open on either VM. Both tunnels run with `--post-quantum`.
- **State** lives in an Object Storage bucket through its S3-compatible API,
  encrypted by OpenTofu (`pbkdf2` + `aes_gcm`, enforced) before it leaves the runner.

## Layout

```
.github/workflows/ci.yml              lint, validate, gitleaks; no secrets
.github/workflows/digger_workflow.yml Digger jobs: guard, OCI login, plan/apply
digger.yml                            Digger projects
scripts/digger-guard.sh               owner-only, no forks, PR head only (+ offline self-test)
scripts/digger-mask.sh                masks the Digger job token and backend hostname
scripts/oci-oidc-login.sh             GitHub OIDC token -> OCI session token
bootstrap/state/                      laptop only: state bucket, S3 key, OIDC trust
bootstrap/micro-1/                    laptop + VM: tunnel, DNS, Digger backend
stacks/oci/                           pipeline: VMs, network, quotas, budget
```

`bootstrap/` is applied once from the owner's laptop and is never run by the
pipeline: Digger cannot deploy the backend it runs on.

## Importing `stacks/oci` from the laptop

The existing resources are adopted once, from the owner's laptop, before the pipeline
plans this stack. `stacks/oci/run.sh` wraps `tofu` like `bootstrap/state/run.sh`: it
reads `bootstrap.vars`, the state passphrase and `stack-oci.vars` (availability
domains, budget alert email) from `~/.config/infrastructure`, and takes the S3
endpoint and key from the `bootstrap/state` outputs without printing them. The import
script with the OCIDs lives outside the repository and skips addresses already in
state, so a rerun is safe.

```sh
stacks/oci/run.sh init
~/.config/infrastructure/import-stack-oci.sh
stacks/oci/run.sh plan    # expected: "No changes"
```

Any "must be replaced" or "destroy" in that plan is a stop. Run on 2026-12-13: 10 imports, plan showed no changes.

## Why it costs nothing

Oracle's Always Free allowance covers 4 Ampere OCPUs with 24 GB, two E2.1.Micro
VMs, 200 GB of block storage and 10 GB of Object Storage per tier. The account is Pay
As You Go, so the guards below keep usage inside that allowance:

- **Quota policies** (`stacks/oci/main.tf`): `always-free-cap` zeroes all compute
  cores and then allows exactly the free A1 and E2.1.Micro shapes and 200 GB of block
  storage. `always-free-cap-services` zeroes paid services (databases, load
  balancers beyond the free one, file storage, analytics and more) and caps Object
  Storage at 20 GB. OCI refuses any create request that would exceed a quota.
- **Budget** `always-free-guard`: a budget of 1 with an alert at 1 % of actual spend
  (about one cent) and a forecast alert at 100 %.
- **Rules for changes**: no new block volumes, Object Storage kept under 10 GB in the
  Standard tier, quotas and budget never loosened without the owner's approval.

## How the pipeline is guarded

The repository is public, so anyone can open a pull request. Digger itself has no
fork check and no commenter permission check; these guards are ours:

1. **GitHub Environment `production`** holds every secret and requires the owner's
   approval for each job. No repository-level secrets exist.
2. **Guard job** (`scripts/digger-guard.sh`), checked out from the default branch,
   in its own job with read-only permissions, no environment and no secret; the
   Digger job needs it. It reads the Digger job spec from the event file and fails
   unless the job was requested by the repository owner (`$GITHUB_REPOSITORY_OWNER`),
   the pull request's head repository is this repository, and the spec's commit and
   branch are the pull request's current head SHA and head branch. Missing fields or
   API errors also fail. The workflow file itself is read from the pull request
   branch; only accounts with write access can create or change branches here, and
   merged branches are deleted automatically.
3. **Spec masking** (`scripts/digger-mask.sh`): the spec carries the Digger job token
   and backend hostname, and GitHub prints each step's `env:` in the public log. The
   first step that reads the spec registers both as masks.
4. **OPA access policy** on the Digger backend
   (`bootstrap/micro-1/access-policy.rego`): only the owner's GitHub login may plan
   or apply. Install it on micro-1 with `sudo ./install-policy.sh <organisation>`
   after installing the GitHub App: the App installation creates a Digger
   organisation named `dggr-def-<8 hex>`, and the CLI allows everything when that
   organisation has no policy. The script header shows how to find the name.
5. **OIDC trust** in OCI: the token exchange only accepts GitHub tokens whose
   subject is `repo:<owner>/<repo>:environment:production` and whose audience is
   `oci-token-exchange`, and the session token lasts one hour.
6. **Digger settings**: pull request locks, apply only when the pull request is
   mergeable and not diverged.
7. **`ci.yml`** runs on `pull_request` without secrets, so fork pull requests get
   lint and a secret scan only.

The test of these guards with dummy secrets (a fork pull request and an outside
commenter) has not been run yet; its result will be recorded here.

## Repository security

Built (in this repository, checked on every pull request):

- **`ci.yml`**: gitleaks over the full history, `tofu fmt` and `tofu validate` per
  directory, shellcheck plus an offline self-test of the fork guard, actionlint,
  zizmor (GitHub Actions static analysis, pedantic) and checkov (IaC
  misconfiguration scan). Deliberate checkov exceptions carry an inline reason.
- **Workflows**: empty or read-only top-level permissions with per-job minimums,
  `persist-credentials: false` on every checkout, third-party actions pinned to full
  commit SHAs, downloaded tools pinned by SHA-256, no `pull_request_target`.
- **Dependabot** (`.github/dependabot.yml`): weekly updates for GitHub Actions,
  OpenTofu providers in every stack and bootstrap directory, and the Compose images,
  minor and patch grouped, with a 7-day cooldown.
- **`CODEOWNERS`** and **`SECURITY.md`** (private vulnerability reporting).
- **Plan output**: `tofu plan` runs with `-concise`, so the public job log has no
  "Refreshing state... [id=...]" line per resource. Exception: the plan comment shows
  the provider-computed `id` (an OCID) of each resource that the plan changes.
- **Accepted risk, cost guards**: the pipeline's credentials can update the quota
  policies and the budget (not delete them). The barrier is the owner's plan review
  and approval click on the `production` environment.
- **Least-privilege OCI access** (applied, not yet exercised): the CI service user can
  read and update the resources of `stacks/oci` and cannot create or delete them;
  it can manage secrets only in the one vault, with its one key; it cannot hold API keys, auth tokens or passwords. The state key holder can only
  read and write objects in the state bucket and cannot delete old state versions.

GitHub repository settings (branch protection, the `production` environment,
private vulnerability reporting) are configured outside this repository.

## Secrets

None are in this repository. Every OpenTofu variable or output that carries one is
`sensitive`, because Digger posts plans as public comments.

- **GitHub `production` environment**: only the three secrets needed before a job
  can reach OCI: the OIDC client id and secret, the state bucket S3 key, and the
  state encryption passphrase. They reach OpenTofu as `TF_VAR_*` and `AWS_*`
  variables.
- **Oracle Vault** (`bootstrap/state`, applied, empty): every other
  secret. A shared vault (`DEFAULT` type) with a software-protected AES-256 master
  key, both free; the plan fails if either is changed to a paid type. A quota
  (`no-private-vault`) forbids paid Virtual Private Vaults. The CI service user may
  read and manage secrets in this vault only, with this key only.
- **Owner-entered secrets** (for example OAuth client secrets) are created in the OCI
  Console and adopted with `tofu import` plus `lifecycle { ignore_changes =
  [secret_content] }`, so OpenTofu never overwrites them. Secrets generated during a
  run are written by OpenTofu.
- `micro-1` keeps its own local `secrets.env`.

Every generated secret (webhook secret, bearer token, database passwords, state
passphrase) is at least 32 random bytes:

```sh
openssl rand -base64 32
```

## License

No license yet; all rights reserved.
