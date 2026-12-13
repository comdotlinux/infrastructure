# Repository hardening

GitHub settings of this repository, configured outside the code. Read with read-only
`gh api` calls on 2026-12-13. Changes to these settings are the owner's decision.

## Access

- The only collaborator is the owner.
- `CODEOWNERS` assigns every path to the owner.

## Default branch

Ruleset `protect-main` on the default branch, active, with no bypass actors:

- changes only through a pull request, with review threads resolved; no approving
  review is required, because the sole owner cannot approve their own pull request;
- no force push, no deletion, linear history;
- 7 required status checks from `ci.yml`, up to date with the base branch:
  `Secret scan`, `Shell scripts`, `Workflow lint`, `IaC misconfiguration scan` and
  `OpenTofu fmt and validate` for `bootstrap/state`, `bootstrap/micro-1` and
  `stacks/oci`.

The `Markdown lint` job is not a required check.

## Merging

- Squash merge only.
- Branches are deleted on merge.

## GitHub Actions

- The default workflow token is read-only and cannot approve pull requests.
- Workflows from fork pull requests need approval for all external contributors.
- Actions must be pinned to a full commit SHA.

## Environment `production`

- The owner is a required reviewer for every job.
- Administrators cannot bypass the protection rules.
- It holds every pipeline secret; see
  [secrets-and-rotation.md](secrets-and-rotation.md).

## Security features

- Secret scanning with push protection.
- Dependabot alerts and Dependabot security updates.
- Private vulnerability reporting (see `SECURITY.md`).
- CodeQL default setup for GitHub Actions workflows.

## Known gaps

- `allowed_actions` is `all`: any action may run, as long as it is pinned by SHA.
- Forking cannot be disabled on a public repository owned by a user.
- No ruleset limits branch creation; only the owner has write access.
- `production` has no deployment branch limit, because Digger runs jobs on pull
  request branches.
- Secret scanning for non-provider patterns and validity checks are off.
