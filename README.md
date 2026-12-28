# infrastructure

Personal infrastructure on the Oracle Cloud **Always Free** tier, declared in
[OpenTofu](https://opentofu.org) and applied through pull requests with
[Digger](https://github.com/diggerhq/digger). The goal: an
[authentik](https://goauthentik.io) identity provider on single-node k3s, with its
PostgreSQL database run by CloudNativePG, and nothing of it ever costing money.

> **Status: work in progress.** Milestone 1 (the pipeline) has run: a pull request
> was planned and applied through Digger with no changes (2026-12-13). Milestone 2
> up to step 5: authentik answers on its public hostname through the tunnel
> (2026-12-14); Google sign-in (step 6) is built but not yet applied. The table below says what
> has run and what is still a plan. Nothing listed as "planned" works yet.

| Part                                                                           | Status                                                                                                                                           |
| ------------------------------------------------------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------ |
| Repository, CI lint and secret scan (`ci.yml`)                                 | built                                                                                                                                            |
| Digger workflow, guard job, spec masking, OPA access policy, OIDC login script | run: plan and apply on a pull request; guard refused outsiders and forks. Not yet seen: OPA policy refusing a non-owner                          |
| Approval timeout: watcher job cancels a run whose approval waits 60 minutes    | run: a run left unapproved was cancelled after 60 minutes; approved runs ended it with success. Scheduled net: its schedule has not fired        |
| `bootstrap/state`: state bucket, S3 key user, OIDC trust                       | applied; OIDC login and state access used by pipeline plan and apply                                                                             |
| `bootstrap/state`: Oracle Vault secret store, vault quota                      | applied; holds no secrets yet                                                                                                                    |
| `bootstrap/state/github-env.sh`: sets and rotates the pipeline secrets         | `push` run: `production` holds 13 secrets. `rotate-*` not yet run                                                                                |
| `bootstrap/micro-1`: tunnel, DNS, Digger backend on Docker Compose             | applied; backend receives webhooks through the tunnel                                                                                            |
| `bootstrap/arm-1`: CI tunnel to arm-1 (SSH, k3s API), Access service token     | applied from the laptop; SSH through the tunnel used from the laptop and a GitHub runner                                                         |
| authentik bootstrap: bucket, S3 key, alarms, tunnel, Secrets, Vault copies     | applied from the laptop on 2026-12-13: 13 + 3 resources, 10 Vault secrets, 6 Secrets; `check` all match                                          |
| `stacks/oci`: existing VMs, network, quotas, budget                            | imported from the laptop; planned and applied through the pipeline, no changes                                                                   |
| `stacks/k3s`: k3s on arm-1 over the CI tunnel, firewall rules for pods         | planned and applied through the pipeline: k3s v1.37.3+k3s1, node Ready; upgrade not yet run                                                      |
| `stacks/k3s`: containerd AppArmor profile (v2.3.8 rendering) on arm-1          | planned and applied through the pipeline (2026-12-14): profile loaded in enforce mode; CloudNativePG postgres starts with it                     |
| `stacks/platform`: cert-manager, CloudNativePG operator, Barman Cloud Plugin   | planned and applied through the pipeline (3 releases); all pods Running, plugin certificates Ready; upgrade not yet run                          |
| `stacks/authentik`: PostgreSQL 18, backups, authentik, public tunnel           | applied (2026-12-14): database healthy, two backups completed, first login done; tunnel on (#32), outside checks passed                          |
| SSH via Cloudflare Access for the owner, both VMs; break-glass recipes         | in use since 2026-12-14; public port 22 closed (applied 2026-12-14, filtered from outside) ([docs/ssh-access.md](docs/ssh-access.md))            |
| Restore test of the authentik database                                         | run from the laptop (2026-12-14): latest backup restored into a test cluster, `check` PASS, test cluster removed                                 |
| Sign-in buttons only (Apple, GitHub, Google), admin login, apps (step 6)       | in progress: laptop part (tested with stubs) and `stacks/identity` built, neither run ([docs/identity.md](docs/identity.md))                     |
| Cloudflare Turnstile before the login buttons and the admin login              | planned: widget, `turnstile-secrets` (stubs only) and captcha stage built, none run ([docs/identity.md](docs/identity.md))                       |
| pgAdmin 4 for the CloudNativePG databases, behind authentik via Traefik        | built, not applied: `stacks/pgadmin`, tunnel route, `pgadmin-secrets` (stubs only); none run ([docs/pgadmin.md](docs/pgadmin.md))                |

## Architecture

```mermaid
flowchart LR
  dev([Owner]) -->|pull request, comment| gh[GitHub repo]
  gh -->|webhook| cf1[Cloudflare tunnel]
  subgraph oci[Oracle Cloud Always Free]
    subgraph micro[micro-1: E2.1.Micro, 1 GB]
      cfd1[cloudflared] --> digger[Digger backend]
      sshd1
      digger --> pg1[(postgres)]
    end
    subgraph arm[arm-1: A1.Flex, 4 OCPU, 24 GB]
      k3s[k3s<br/>stacks/k3s: applied] --> traefik[Traefik<br/>ClusterIP]
      cfd2[cloudflared authentik<br/>applied, post-quantum<br/>to Cloudflare's edge] --> ak[authentik<br/>stacks/authentik: applied]
      ak --> cnpg[(CloudNativePG<br/>PostgreSQL 18<br/>applied)]
      traefik --> apps[apps, OIDC with authentik<br/>planned]
      cfd2 -.->|pgAdmin route, built, not applied| traefik
      traefik -.->|forward auth, embedded outpost| ak
      traefik -.-> pga[pgAdmin 4<br/>stacks/pgadmin: built, not applied]
      pga -.->|5432, TLS| cnpg
      demo[OIDC demo app, Google, GitHub, Apple sources,<br/>buttons-only login, admin-login flow,<br/>Turnstile captcha stage<br/>stacks/identity: built, not applied]
      cfd2 -.->|OIDC demo route| demo
      cfd3[cloudflared arm-1-ci<br/>applied] --> sshd[sshd :22<br/>CI key, loopback only]
      cfd3 -.->|k3s API: helm, applied| k3s
      k3s --> plat[cert-manager, CNPG operator,<br/>Barman plugin<br/>stacks/platform: applied]
      sshd -.->|install-k3s.sh| k3s
    end
    os[(Object Storage<br/>state + backups)]
    iam[IAM identity domain<br/>OIDC trust]
    vault[(Oracle Vault<br/>secrets: authentik copies,<br/>applied)]
  end
  cf1 --> cfd1
  digger -->|workflow_dispatch| gha[GitHub Actions<br/>hosted runner]
  gha -->|OIDC token exchange| iam
  gha -->|tofu plan / apply| oci
  gha -->|state| os
  gha -->|read secrets| vault
  gha -.->|authentik API, stacks/identity and stacks/pgadmin:<br/>built, not applied| cf2
  cnpg -.->|Barman backups, applied| os
  user([Visitors]) --> cf2[Cloudflare tunnel] --> cfd2
  user -.->|login page loads the widget<br/>planned| ts[Cloudflare Turnstile<br/>widget: bootstrap/arm-1, planned]
  ak -.->|siteverify, planned| ts
  gha -.->|SSH, k3s API: Access service token| cf3[Cloudflare tunnel + Access] -.-> cfd3
  dev -.->|SSH: Access passkey or email PIN<br/>in use| cf4[Cloudflare tunnels + Access] -.-> cfd3
  cf4 -.-> cfd1
  cfd1 -.->|owner SSH| sshd1[sshd :22]
```

- **micro-1** runs the Digger backend (Docker Compose: `digger_backend`, PostgreSQL
  19, `cloudflared`; images pinned by multi-arch index digest). It only receives GitHub webhooks, keeps
  locks and starts jobs. Its tunnel forwards only the paths Digger needs
  ([docs/pipeline.md](docs/pipeline.md#micro-1-tunnel)).
- **GitHub Actions** hosted runners run `tofu plan` and `tofu apply`. They never run
  inside the cluster, because OpenTofu is what builds the cluster.
- **arm-1** runs k3s. `stacks/authentik` adds authentik on a CloudNativePG
  PostgreSQL 18 cluster with backups to Object Storage, published through its own
  tunnel by cloudflared inside the cluster ([docs/authentik.md](docs/authentik.md);
  applied through the pipeline; tunnel off until checked).
  GitHub runners reach its SSH through a second tunnel, `arm-1-ci`, that Cloudflare
  Access opens only for one service token; the k3s API path is for
  `stacks/platform`
  ([docs/bootstrap.md](docs/bootstrap.md#bootstraparm-1); applied).
  `stacks/k3s` installs and upgrades k3s over that SSH path: a pinned release,
  checked by SHA-256, Traefik as a ClusterIP service, no ServiceLB, and three
  firewall rules for the pod network ([docs/k3s.md](docs/k3s.md); applied through
  the pipeline).
  It also writes containerd's default AppArmor profile as containerd v2.3.8 renders
  it, because the one k3s v1.37.3+k3s1 loads stops processes in one container from
  signalling each other on arm-1's kernel
  ([docs/k3s.md](docs/k3s.md#apparmor-profile-for-containers); applied through the pipeline).
  `stacks/platform` installs cert-manager, the CloudNativePG operator and its Barman
  Cloud Plugin with Helm, over the k3s API through the same tunnel
  ([docs/platform.md](docs/platform.md); applied through the pipeline).
- **Ingress** uses Cloudflare tunnels: `cloudflared` connects outbound, so no inbound
  TCP port is open on either VM (port 22 closed on 2026-12-14). Every tunnel runs
  with `--post-quantum`.
- **Owner SSH** (in use since 2026-12-14; port 22 closed the same day): a hostname per VM on the
  existing tunnels, each behind its own Access application that lets only the
  owner's email in (passkeys, one-time PIN as fallback). The laptop uses `cloudflared access ssh` as
  ProxyCommand; `just ssh-config` prints the Host blocks. Break-glass: `just
  break-glass-open` adds port 22 for the laptop's IP to the security list,
  `just break-glass-close` removes it ([docs/ssh-access.md](docs/ssh-access.md)).
- **State** lives in an Object Storage bucket through its S3-compatible API,
  encrypted by OpenTofu (`pbkdf2` + `aes_gcm`, enforced) before it leaves the runner.

## Layout

```text
.github/workflows/ci.yml              lint, validate, gitleaks; no secrets
.github/workflows/digger_workflow.yml Digger jobs: guard, approval watcher, OCI login, cloudflared, plan/apply
.github/workflows/approval-timeout.yml every 15 min: cancels Digger runs waiting over 60 min (second net)
digger.yml                            Digger projects
mise.toml, mise.lock                  pinned tools (just, OpenTofu, linters) with checksums
justfile                              every command as a recipe: `just --list` (docs/tooling.md)
docs/                                 operator details, linked from AGENTS.md
scripts/approval-timeout.sh           cancels Digger runs waiting over 60 min (+ self-test)
scripts/approval-watcher.sh           cancels its own run if the approval waits 60 min (+ self-test)
scripts/digger-guard.sh               App bot or owner run, owner-only, no forks, PR head only (+ self-test)
scripts/digger-mask.sh                masks the Digger job token and backend hostname
scripts/oci-oidc-login.sh             GitHub OIDC token -> OCI session token
scripts/arm1-ssh.sh                   SSH to arm-1 through tunnel and Access (+ self-test); used by stacks/k3s
scripts/ssh-config.sh                 prints the owner's ssh_config Host blocks for both VMs (+ self-test)
scripts/break-glass-ssh.sh            break-glass: port 22 for the laptop's IP, open and close (+ self-test)
scripts/break-glass-guard.sh          Digger job, oci project: refuses while a break-glass rule exists (+ self-test)
scripts/arm1-kube.sh                  k3s API through tunnel and Access for a Digger job (+ self-test); used by stacks/platform
bootstrap/state/                      laptop: state bucket, S3 key user, OIDC trust, Vault secret store, authentik backup bucket and alarms
bootstrap/state/github-env.sh         laptop: sets and rotates the production environment secrets
bootstrap/micro-1/                    laptop + VM: tunnel, DNS, Digger backend
bootstrap/arm-1/                      laptop + VM: CI tunnel, Access service token, CI key on arm-1, authentik tunnel, Turnstile widget, pgAdmin route and Secrets
stacks/oci/                           pipeline: VMs, network, quotas, budget (milestone 1)
stacks/k3s/                           pipeline: k3s on arm-1 over SSH, containerd AppArmor profile (+ self-tests)
stacks/platform/                      pipeline: cert-manager, CloudNativePG operator, Barman plugin (applied)
stacks/authentik/                     pipeline: PostgreSQL 18 (CloudNativePG), backups, authentik, cloudflared (applied)
stacks/identity/                      pipeline: Google, GitHub and Apple sources (the only login buttons), admin-login flow, Turnstile before both logins, login title and look (brand CSS), footer link (corner ribbon), OIDC demo app and its Deployment (built, not applied)
stacks/pgadmin/                       pipeline: pgAdmin 4 behind authentik forward auth (Traefik, embedded outpost), database CA copies, network policies (built, not applied)
```

`bootstrap/` is applied once from the owner's laptop and is never run by the
pipeline: Digger cannot deploy the backend it runs on. Steps, wrappers and the
import of `stacks/oci`: [docs/bootstrap.md](docs/bootstrap.md).

## Why it costs nothing

Oracle's Always Free allowance covers 4 Ampere OCPUs with 24 GB, two E2.1.Micro
VMs, 200 GB of block storage and 10 GB of Object Storage per tier. The account is Pay
As You Go, so the guards below keep usage inside that allowance:

- **Quota policies** (`stacks/oci/main.tf`): `always-free-cap` zeroes all compute
  cores and then allows exactly the free A1 and E2.1.Micro shapes and 200 GB of block
  storage. `always-free-cap-services` zeroes paid services (databases, load
  balancers beyond the free one, file storage, analytics and more) and caps Object
  Storage at 10 GiB. OCI refuses any create request that would exceed a quota.
- **Budget** `always-free-guard`: a budget of 1 with an alert at 1 % of actual spend
  (about one cent) and a forecast alert at 100 %.
- **Rules for changes**: no new block volumes, Object Storage kept under 10 GB in the
  Standard tier, quotas and budget never loosened without the owner's approval.

Cost check on 2026-12-14 (read-only, usage API and budget): total cost 0.00 from
December 2024 to 13 December 2026; budget `always-free-guard` actual 0, forecast 0.
Pay As You Go means anything above Always Free is billed; the quota policies are what
block extra capacity. Headroom: the A1 VM uses 4 OCPU and 24 GB, which is 2,976 of
the 3,000 free OCPU-hours in a 31-day month, so there is none left for compute. Boot
volumes use 94 of 200 GB. The backup bucket `authentik-backups` holds about 24 MB.

## How the pipeline is guarded

The repository is public, so anyone can open a pull request. Digger itself has no
fork check and no commenter permission check. Our guards, in order: a guard job from
the default branch (started by the Digger App's bot, owner only, no forks, pull
request head only), the `production`
environment with the owner's approval, masking of the Digger job spec, an OPA access
policy on the Digger backend, and an OIDC trust in OCI bound to this repository and
environment. Details, test results and what is not yet tested:
[docs/pipeline.md](docs/pipeline.md).

## Repository security

Built (in this repository, checked on every pull request):

- **`ci.yml`**: gitleaks over the full history, `tofu fmt` and `tofu validate` per
  directory, shellcheck plus offline self-tests of the fork guard, the approval
  timeout and watcher, the laptop helpers, the k3s install script and the k3s API
  helper, actionlint,
  zizmor (GitHub Actions static analysis, pedantic) and checkov (IaC
  misconfiguration scan). Deliberate checkov exceptions carry an inline reason.
- **Workflows**: empty or read-only top-level permissions with per-job minimums,
  `persist-credentials: false` on every checkout, third-party actions pinned to full
  commit SHAs, downloaded tools pinned by SHA-256, no `pull_request_target`.
- **Dependabot** (`.github/dependabot.yml`): weekly updates for GitHub Actions,
  OpenTofu providers in every stack and bootstrap directory, and the Compose images,
  minor and patch grouped, with a 7-day cooldown; and for the images and OCI charts
  in `stacks/*/images.yaml` ([docs/pipeline.md](docs/pipeline.md#dependabot-pull-requests)).
- **`CODEOWNERS`** and **`SECURITY.md`** (private vulnerability reporting).
- **`docs/`**: Markdown lint (`markdownlint-cli2`) and a check that relative links
  resolve.
- **Plan output**: `tofu plan` runs with `-concise`, so the public job log has no
  "Refreshing state... [id=...]" line per resource. Exception: the plan comment shows
  the provider-computed `id` (an OCID) of each resource that the plan changes.
- **Accepted risk, cost guards**: the pipeline's credentials can update the quota
  policies and the budget (not delete them). The barrier is the owner's plan review
  and approval click on the `production` environment.
- **Least-privilege OCI access** (applied; used by plan and apply, limits not yet
  tested): the CI service user can
  read and update the resources of `stacks/oci` and cannot create or delete them;
  it can manage secrets only in the one vault, with its one key, and none named
  `authentik-*`; it cannot hold API
  keys, auth tokens or passwords. The state key holder can only
  read and write objects in the state bucket and cannot delete old state versions.

GitHub repository settings (ruleset, the `production` environment, security
features) are configured outside this repository:
[docs/repository-hardening.md](docs/repository-hardening.md).

## Secrets

None are in this repository. Every OpenTofu variable or output that carries one is
`sensitive`, because Digger posts plans as public comments.

- **GitHub `production` environment**: the 13 values a Digger job needs before it
  can reach OCI (three real secrets, the rest identifiers kept out of public logs),
  set by `bootstrap/state/github-env.sh`. Seven more for CI access to arm-1, read by
  the Digger job for `stacks/k3s` (`bootstrap/arm-1/github-env.sh`, run).
- **Oracle Vault** (`bootstrap/state`, applied): a free shared vault with a
  software-protected key. `bootstrap/arm-1/vm-env.sh authentik-secrets` writes a copy
  of every authentik value there with the owner's OCI session before it sends the
  value to arm-1 (run on 2026-12-13: ten secrets). The CI user's policy excludes
  `authentik-*` secrets (Oracle accepted it; its effect is not yet tested); CI can
  still read the working
  copies on arm-1 through the cluster-admin kubeconfig.
- `micro-1` keeps its own local `secrets.env`.

Each entry, its source and how to rotate it:
[docs/secrets-and-rotation.md](docs/secrets-and-rotation.md).

## License

MIT; see [LICENSE](LICENSE).
