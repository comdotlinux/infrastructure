# Pipeline

Digger plans and applies the stacks under `stacks/` through pull requests. The
Digger backend runs on micro-1 (`bootstrap/micro-1`); GitHub Actions hosted runners
run `tofu plan` and `tofu apply`. Status: a pull request was planned and applied
through Digger on 2026-12-13, with no changes. What has run and what has not:
[Tested live](#tested-live).

## Flow

1. The owner opens a pull request that changes a stack.
2. GitHub sends the webhook through the Cloudflare tunnel to the Digger backend on
   micro-1, which starts `.github/workflows/digger_workflow.yml` with
   `workflow_dispatch` on the pull request's head branch.
3. The `guard` job checks the request, then the `digger-job` waits for the owner's
   approval of the `production` environment.
4. The job logs in to OCI with the GitHub OIDC token
   (`scripts/oci-oidc-login.sh`), runs OpenTofu and comments the result on the pull
   request. For jobs in `stacks/oci` it first refuses while a break-glass SSH rule is on the
   security list (`scripts/break-glass-guard.sh`,
   [ssh-access.md](ssh-access.md#break-glass)).

## Planning and applying through Digger

1. Open a pull request that changes a stack. Digger comments `digger plan` output.
2. Read the plan: no replacement or destruction of the VMs, no identifiers in clear.
3. Comment `digger apply`; the owner approves the `production` environment run.
4. Merge after a successful apply.

Digger settings (`digger.yml`): pull request locks, apply only when the pull request
is mergeable and not diverged, no apply after merge, no draft pull requests.

### Dependabot pull requests

Dependabot updates the image and OCI chart pins in `stacks/*/images.yaml` (tag and
digest together), which `main.tf` reads. It cannot read pins in HCL locals.

1. The first Digger run on such a pull request fails in the guard job: Dependabot
   requested it, not the owner. That is intended.
2. Read the release notes, then comment `digger plan` as the owner and go on with
   step 2 above.

- Handle one pull request per stack at a time. Digger locks a stack for the first open
  pull request that changes it, also when the guard then refuses the run; the others
  for that stack, yours included, wait until it is merged or closed, or until you
  comment `digger unlock` on it.
- The authentik chart and server image come in one pull request. If only one of them
  moves, the plan fails (precondition in `stacks/authentik/main.tf`); wait for the
  other.
- The 7-day cooldown works for Docker Hub images only. ghcr.io and quay.io give
  Dependabot no publication date, so those updates come at the next weekly run.
- PostgreSQL: new majors are ignored. A rebuilt image under the same tag also gives a
  pull request; applying it restarts the database.
- Not covered, update by hand: the two CloudNativePG charts, k3s, and cloudflared on
  the arm-1 host and in `digger_workflow.yml`.

Checked on 2026-12-27 with the Dependabot CLI 1.99.0 on a local copy; not yet run on
GitHub.

## Projects

`digger.yml` has six projects, each with its own state key in the same bucket and the
same state and plan encryption:

- `oci` (`stacks/oci`): VMs, network, quotas, budget. Planned and applied.
- `k3s` (`stacks/k3s`): k3s on arm-1 over SSH through the `arm-1-ci` tunnel
  ([k3s.md](k3s.md)). Planned and applied through Digger on a pull request.
- `platform` (`stacks/platform`): cert-manager, the CloudNativePG operator and the
  Barman Cloud Plugin, with Helm over the k3s API ([platform.md](platform.md)).
  `depends_on: [k3s]`. Planned and applied through Digger on a pull request.
- `authentik` (`stacks/authentik`): authentik, its PostgreSQL cluster, backups and
  public tunnel, with Helm and the kubernetes provider over the k3s API
  ([authentik.md](authentik.md)). `depends_on: [platform]`. Planned and applied through
  Digger on pull requests (#30, #32).
- `identity` (`stacks/identity`): the Google source, the footer link and the OIDC demo
  application in authentik (authentik provider, public hostname, token from a Secret),
  the demo's Deployment, Service and network policies over the k3s API
  ([identity.md](identity.md)). `depends_on: [authentik]`. Not yet planned.
- `pgadmin` (`stacks/pgadmin`): pgAdmin 4 behind authentik's embedded outpost through
  Traefik forward auth; authentik provider, token from a Secret, Deployment, routes
  and network policies over the k3s API ([pgadmin.md](pgadmin.md)).
  `depends_on: [authentik]`. Not yet planned.

Before the Digger step, the job installs `cloudflared` (release binary pinned by
version and SHA-256, the same version as on arm-1) into `$RUNNER_TEMP/bin`, copies
`scripts/arm1-ssh.sh` from the default branch's checkout (`.trusted`) next to it, and
puts that directory on `PATH`. A step `Project directory` reads the job's
`.job.projectDir` (the project's `dir` in `digger.yml`) from the event file, drops a
leading `./` and a trailing `/`, and gives it to the later steps as
`steps.project.outputs.dir`; it fails if the spec has none or the value is not a plain `stacks/<name>` or `bootstrap/<name>` path. The break-glass guard runs when the directory is `stacks/oci` or the project is named `oci`. The steps below key on
that directory, not on the project name.

Secret scoping: only a `stacks/k3s` job's Digger step gets `TF_VAR_kube_hostname` and
the values `arm1-ssh.sh` reads, from the `ARM1_*` secrets, with the service token
under cloudflared's names `TUNNEL_SERVICE_TOKEN_ID` and `TUNNEL_SERVICE_TOKEN_SECRET`.
For every other directory each of these variables is an empty string (an expression
`dir == 'stacks/k3s' && secret || ''` per variable), so the SSH private key and the
Access service token never reach a `stacks/oci` job. For `stacks/platform`,
`stacks/authentik`, `stacks/identity` and `stacks/pgadmin` only, a
step before Digger runs `scripts/arm1-kube.sh` from `.trusted`: the k3s API on
`127.0.0.1:6443` through the tunnel and `KUBE_CONFIG_PATH` for the helm and
kubernetes providers
([k3s.md](k3s.md#kubeconfig-for-later-stacks)).
After the Digger step, `k3s install log` prints from `$RUNNER_TEMP/k3s-install.log`,
if a k3s install ran, only the lines with the fixed prefixes of the install script
and the k3s installer, never ssh or cloudflared messages. The job times out after 30
minutes, counted from the approval; the plan and apply comments
carry nothing from the install but one fixed line on failure
([k3s.md](k3s.md#what-is-public)).

Plans and applies run with `-concise`, so the public job log has no
"Refreshing state... [id=...]" line per resource. Known exception: the plan comment
shows the provider-computed `id` (an OCID) of each resource that the plan changes.
The first apply ran without `-concise` and its log printed `Refreshing state` lines
with resource OCIDs; the logs of that run were deleted and `-concise` was added to
apply afterwards (`TF_CLI_ARGS_apply`). The `stacks/k3s` apply then ran with
`-concise`: its log held no `Refreshing state` lines, no OCIDs and no hostnames.

## Guards, in order

The repository is public, so anyone can open a pull request. Digger itself has no
fork check and no commenter permission check; these guards are ours:

1. **Guard job** (`scripts/digger-guard.sh`), checked out from the default branch,
   in its own job with read-only permissions, no environment and no secret; the
   Digger job needs it. It fails unless the run was started by the Digger App's bot
   (repository variable `DIGGER_APP_BOT`, `<slug>[bot]`; an empty variable fails) or
   by the owner. It reads the Digger job spec from the event file and fails
   unless the job was requested by the repository owner (`$GITHUB_REPOSITORY_OWNER`),
   the pull request's head repository is this repository, and the spec's commit and
   branch are the pull request's current head SHA and head branch. Missing fields or
   API errors also fail. For an allowed job it writes a summary onto the run page
   (command, effect, project, pull request, commit, requester): read it before
   approving, because GitHub's approval dialog shows none of this. Only an exact
   `digger plan` is described as read-only. The workflow file itself is read from the pull request
   branch; only accounts with write access can create or change branches here, and
   merged branches are deleted automatically.
2. **GitHub environment `production`** holds every secret and requires the owner's
   approval for each job. No repository-level secrets exist.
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
   subject is `<subject prefix>:environment:production` and whose audience is
   `oci-token-exchange`, and the session token lasts one hour. The prefix is the
   repository's `sub_claim_prefix` (variable `github_oidc_subject_prefix`); with
   GitHub's immutable subjects it carries the owner and repository ids.
6. **Approval timeout**: GitHub keeps a run waiting for approval for up to 30 days,
   but the guard job checked the pull request head only when the run started.
   - **Watcher** (job `approval-watcher` in `digger_workflow.yml`,
     `scripts/approval-watcher.sh` from the default branch): starts after the guard,
     next to `digger-job`, with only `actions: write` and `contents: read`, no
     environment and no secrets. Every 60 seconds it reads
     `GET /repos/{owner}/{repo}/actions/runs/{run_id}/pending_deployments` ("Get all
     deployment environments for a workflow run that are waiting for protection
     rules to pass. Anyone with read access to the repository can use this
     endpoint."). Once the list is empty (approved, rejected, or the job skipped)
     it exits; an empty first answer is checked once more a minute later, in case
     GitHub had not yet registered the approval. If the approval is still pending 60 minutes after the watcher
     started, it cancels the run and prints `cancelled run <id>, waiting <n> min`. An
     API error cancels nothing; it asks again on the next tick, and if the state is
     still unknown after the hour the job fails without cancelling. The hour counts
     from the watcher's start: each run attempt has its own watcher, and in that
     attempt the guard has just re-checked the pull request head.
   - While the watcher runs, the run should list as `in_progress`, not `waiting`
     (not observed yet), so the scheduled net below sees it only once the watcher
     has ended. The watcher ends within about two minutes of the approval. Digger's commit statuses come from `digger-job`,
     not from the watcher. A cancelled run shows as cancelled, and `digger-job`
     never starts. A failed watcher marks the run failed even if `digger-job`
     succeeded. The workflow has no `concurrency` group, so the watcher holds
     nothing back. `timeout-minutes: 70` on the watcher covers the hour;
     `timeout-minutes: 30` on `digger-job` counts only from its approval.
   - Cost: none. GitHub's billing page lists "Standard GitHub-hosted runners in
     public repositories" as usage that "remains free".
   - Digger dispatches the workflow on the pull request's branch, so a pull request
     opened before the watcher reached `main` runs the old workflow, without a
     watcher, until it is rebased or merged with `main`.
   - "Re-run failed jobs" on a cancelled run re-runs `digger-job` but not the
     watcher, which succeeded; the scheduled workflow below still covers that run.
   - **Scheduled second net** (`.github/workflows/approval-timeout.yml`,
     `scripts/approval-timeout.sh`): every 15 minutes it cancels Digger runs in
     status `waiting` created more than 60 minutes ago. It re-reads each run just
     before the cancel and skips it unless it is still `waiting`; a small window
     remains in which a run approved at that moment is cancelled. GitHub has not
     fired its schedule once so far; started by hand it works. GitHub disables
     scheduled workflows in a public repository after 60 days without repository
     activity.
   - Either way the run is cancelled; a token cannot reject a review. After a
     cancel, comment `digger plan` or `digger apply` again. A cancelled run may
     leave the pull request's Digger lock held (not observed yet); to release it,
     comment `digger unlock` on that pull request or close it.
   - Watcher: run on 2026-12-13. A run left without approval was cancelled after
     60 minutes; in approved runs the watcher job ended with success. Also tested
     with stubs (`scripts/approval-watcher.test.sh`).

The backend hostname must be in a Cloudflare zone with **Bot Fight Mode off**. With
it on, Cloudflare answers the Digger CLI on the GitHub runner with 403 before the
request reaches the tunnel, and the free plan has no exception per hostname. To move
the hostname: change the zone id and hostname in `micro-1.vars`, apply
`bootstrap/micro-1`, run `vm-env.sh set-hostname`, then change the webhook and
callback URLs in the GitHub App's settings.

Also: `ci.yml` runs on `pull_request` without secrets, so fork pull requests get lint
and a secret scan only.

## Micro-1 tunnel

The tunnel forwards only `/github/webhook` and the `/repos/` and `/orgs/` API paths
the Digger CLI calls. The GitHub App setup paths are routed only while
`enable_github_app_setup = true`: set it while creating and installing the GitHub
App, then back to `false`. Everything else answers 403 at Cloudflare, not 404: the
Digger CLI treats a 404 on the policy path as "no policy" and allows the job.

## Create the GitHub App

Run on 2026-12-13. About five minutes, from the laptop, in the repository root,
once the backend runs on micro-1. Replace `digger.example.org` with the real hostname.

1. Route the setup paths through the tunnel:
   `bootstrap/micro-1/run.sh apply -var enable_github_app_setup=true`
2. `bootstrap/micro-1/vm-env.sh prepare-app` empties `GITHUB_ORG` on the VM and
   restarts the backend. Digger sends the App manifest to
   `github.com/organizations/<GITHUB_ORG>/settings/apps/new`, a 404 for a personal
   account; a `secrets.env` written by an older `vm-env.sh init` holds the owner's
   login there.
3. `bootstrap/micro-1/vm-env.sh copy-ui-password`, open
   `https://digger.example.org/github/setup`, log in as `admin` with the password
   from the clipboard.
4. Press **Setup**. GitHub shows "Create GitHub App" for the owner's account, private
   (only installable on this account). Check the permissions and events below, then
   create it. GitHub returns to `/github/exchange-code`: "Github app created
   successfully!". Keep this tab open until step 5 prints `done`: its one-time code
   cannot be exchanged again.
5. Select the whole page (Ctrl+A), copy it (Ctrl+C), then run
   `bootstrap/micro-1/vm-env.sh set-app`. It reads the clipboard, refuses unless all
   five values (`gh-app-id`, `gh-app-client-id`, `gh-app-client-secret`,
   `gh-app-key-file Base64 encoded`, `gh-webhook-secret`) are there, sends them to the
   VM on stdin, writes them into `secrets.env` (mode 600; the previous file stays as
   `secrets.env.bak-<time>`), restarts the backend and clears the clipboard. GitHub's
   webhook secret replaces the one `vm-env.sh init` generated. It prints the App id,
   the install link and the `gh variable set` command for step 8. The restart must
   come before step 6: the install callback checks GitHub's OAuth code with the App's
   client id and secret, and the webhooks need the new secret and private key.
6. Open the install link, `https://github.com/apps/<slug>/installations/new`. Choose
   the owner's account, **Only select repositories**, this repository only, then
   install and authorize. GitHub returns to `/github/callback`, which creates the
   Digger organisation `dggr-def-<8 hex>`.
7. `bootstrap/micro-1/vm-env.sh install-policy` finds that organisation on the VM
   (it fails unless exactly one organisation is linked to an installation) and runs
   `sudo ./install-policy.sh <organisation>` there. It prints the name: not secret,
   but keep it out of the repository.
8. `gh variable set DIGGER_APP_BOT --body '<slug>[bot]'`, as printed in step 5. Until
   it is set, the guard job refuses every Digger run.
9. Close the setup paths again: `bootstrap/micro-1/run.sh apply`
10. Check: in the App's settings, **Advanced**, the recent webhook deliveries (the
    `installation` event) show 200, and
    `curl -s -o /dev/null -w '%{http_code}\n' https://digger.example.org/github/setup`
    prints 403.

What the App manifest requests (Digger v0.6.157,
`backend/controllers/github_setup.go`); the setup page shows it in an editable text
box before step 4:

- Repository permissions: actions, checks, contents, issues, pull requests,
  repository hooks (webhooks), statuses and workflows **write**; administration
  **read**.
- Organisation permission: members **read** (no effect on a personal account).
- Events: check run, create, delete, issue comment, issues, status, pull request,
  pull request review, pull request review comment, pull request review thread,
  push.
- OAuth on install (`request_oauth_on_install`) and setup on update; webhook
  `https://digger.example.org/github/webhook`, callback `/github/callback`, redirect
  `/github/exchange-code`.

## Tested live

Run on 2026-12-13:

- The GitHub App procedure above: App created and installed, webhooks reach the
  Digger backend through the tunnel, setup paths closed again (403).
- Guard test, before any secret was in the `production` environment:
  - The owner's comment on the owner's pull request passes the guard and waits for
    approval.
  - A comment by a user without write access is refused by the guard (requester
    check); the Digger job is skipped.
  - That user's comment on a fork pull request is refused.
  - The owner's comment on a fork pull request is refused (fork check).
- Finding: the Digger backend starts the workflow for anyone, outsiders and forks
  included; Digger cannot enforce owner-only. Only the guard job and the
  `production` approval stop such runs. An outsider's comment can also take the
  pull request lock; `digger unlock` by the owner releases it.
- `github-env.sh push`: 13 secrets in the `production` environment.
- OIDC login from the workflow to OCI. The repository uses GitHub's immutable OIDC
  subject format, and the OCI trust rule matches that subject.
- OPA access policy installed on the backend (it needs `import rego.v1`); the owner
  is allowed.
- `digger plan` on a pull request: plan comment posted, no changes. The plan log
  has no OCIDs and no IPs, and the job token is masked.
- `digger apply` on that pull request after the owner's approval: "Apply complete!
  Resources: 0 added, 0 changed, 0 destroyed." The pull request was then merged.
- Finding: the backend hostname must be in a zone with Bot Fight Mode off (see
  above).
- `stacks/k3s` planned and applied through Digger on a pull request, which was then
  merged ([k3s.md](k3s.md#tested)). `scripts/arm1-ssh.sh` reached arm-1 from the
  GitHub-hosted runner through the tunnel. The apply log held no OCIDs, no hostnames
  and no `Refreshing state` lines, so `-concise` on apply and the install-log filter
  have run on a real apply.
- The guard's run summary was shown on the run page.
- The approval timeout, started by hand: it cancelled a run that had waited 87
  minutes and left a 10-minute-old one alone. Runs held for approval list as
  `waiting`, and the workflow token can cancel them.
- Finding: Digger dispatches the workflow on the pull request's branch, so the
  workflow file comes from the pull request head. Scripts that run with secrets come
  from the trusted checkout of the default branch; stack files come from the pull
  request head.
- The approval watcher: a run left without approval was cancelled after 60 minutes;
  in approved runs the watcher job ended with success.
- `stacks/platform` planned and applied through Digger, with `scripts/arm1-kube.sh`
  opening the k3s API; its first plan failed closed on the kubeconfig layout check
  until the layout was corrected ([platform.md](platform.md#tested)). The logs held
  no OCID, hostname, key material or kubeconfig field.

Not yet tested live:

- The OPA access policy refusing a non-owner: the guard stops them first.
- The approval timeout's schedule: no scheduled run in about 5 hours after the
  merge. Unknown: whether a cancelled run leaves the Digger lock held.
- `github-env.sh rotate-*`.
- `stacks/k3s`: an upgrade by version bump and workloads in the cluster
  ([k3s.md](k3s.md#not-yet-tested)).
- `stacks/platform`: a chart upgrade, a database cluster, backups
  ([platform.md](platform.md#not-yet-tested)).
- The least-privilege OCI access of the CI service user beyond plan and apply: that
  it cannot create or delete the resources of `stacks/oci`, manage secrets outside
  the one vault or named `authentik-*`, or hold API keys, auth tokens or passwords.
