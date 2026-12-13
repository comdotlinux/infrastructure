# Pipeline

Digger plans and applies the stacks under `stacks/` through pull requests. The
Digger backend runs on micro-1 (`bootstrap/micro-1`); GitHub Actions hosted runners
run `tofu plan` and `tofu apply`. Status: written, not yet run.

## Flow

1. The owner opens a pull request that changes a stack.
2. GitHub sends the webhook through the Cloudflare tunnel to the Digger backend on
   micro-1, which starts `.github/workflows/digger_workflow.yml` with
   `workflow_dispatch` on the pull request's head branch.
3. The `guard` job checks the request, then the `digger-job` waits for the owner's
   approval of the `production` environment.
4. The job logs in to OCI with the GitHub OIDC token
   (`scripts/oci-oidc-login.sh`), runs OpenTofu and comments the result on the pull
   request.

## Planning and applying through Digger

1. Open a pull request that changes a stack. Digger comments `digger plan` output.
2. Read the plan: no replacement or destruction of the VMs, no identifiers in clear.
3. Comment `digger apply`; the owner approves the `production` environment run.
4. Merge after a successful apply.

Digger settings (`digger.yml`): pull request locks, apply only when the pull request
is mergeable and not diverged, no apply after merge, no draft pull requests.

Plans run with `-concise`, so the public job log has no
"Refreshing state... [id=...]" line per resource. Known exception: the plan comment
shows the provider-computed `id` (an OCID) of each resource that the plan changes.

## Guards, in order

The repository is public, so anyone can open a pull request. Digger itself has no
fork check and no commenter permission check; these guards are ours:

1. **Guard job** (`scripts/digger-guard.sh`), checked out from the default branch,
   in its own job with read-only permissions, no environment and no secret; the
   Digger job needs it. It reads the Digger job spec from the event file and fails
   unless the job was requested by the repository owner (`$GITHUB_REPOSITORY_OWNER`),
   the pull request's head repository is this repository, and the spec's commit and
   branch are the pull request's current head SHA and head branch. Missing fields or
   API errors also fail. The workflow file itself is read from the pull request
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
   subject is `repo:<owner>/<repo>:environment:production` and whose audience is
   `oci-token-exchange`, and the session token lasts one hour.

Also: `ci.yml` runs on `pull_request` without secrets, so fork pull requests get lint
and a secret scan only.

## Micro-1 tunnel

The tunnel forwards only `/github/webhook` and the `/repos/` and `/orgs/` API paths
the Digger CLI calls. The GitHub App setup paths are routed only while
`enable_github_app_setup = true`: set it while creating and installing the GitHub
App, then back to `false`. Everything else answers 403 at Cloudflare, not 404: the
Digger CLI treats a 404 on the policy path as "no policy" and allows the job.

## Not yet tested live

- No Digger job has run: the guard job, spec masking, OIDC login and plan comment
  have only run offline (`scripts/digger-guard.test.sh`) or not at all.
- The OIDC token exchange and S3 access to the state bucket from a runner.
- The OPA access policy on the backend; micro-1 is not yet applied.
- The guard test with dummy secrets (a fork pull request and an outside commenter).
  Its result will be recorded here.
- The least-privilege OCI access of the CI service user (applied, not exercised): it
  can read and update the resources of `stacks/oci` and cannot create or delete
  them; it can manage secrets only in the one vault, with its one key; it cannot
  hold API keys, auth tokens or passwords.
