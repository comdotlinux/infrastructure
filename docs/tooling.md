# Tooling: mise and just

`mise.toml` pins every tool the repository's commands use, at exact versions;
`mise.lock` holds each tool's download URL and SHA-256 for `linux-x64`, and
`.mise/locks/` the npm dependency graph of `markdownlint-cli2`. The `justfile` names
every command. Recipes only call the existing scripts: each script keeps working when
called by its path, as CI, Digger and the other docs do.

## Rule for new commands

- Every command the owner types is a recipe in the `justfile`.
- A recipe may hold short glue of at most three lines with no branching, for example
  `tofu fmt -check -recursive`.
- Anything with logic goes into a script with its own `*.test.sh`, and the recipe only
  calls it. Logic means a condition, a loop, a secret, SSH, or a check before writing.
  Reasons:
  - `shellcheck` cannot lint recipe bodies.
  - The tests stub commands such as `ssh`, `oci` and `git` per case, which needs a
    script.
  - CI and Digger call scripts directly, without `just`.
- `scripts/justfile.test.sh` checks that every recipe parses and that every script a
  recipe calls exists and is executable.
- No script is deleted. A script that is replaced moves with `git mv` to
  `legacy/<same path>`, with a line in `legacy/README.md` that says why and what
  replaced it.

## Install

1. Install mise (<https://mise.jdx.dev/getting-started.html>) and trust the
   checkout once: `mise trust`.
2. `mise install --locked`: installs exactly what `mise.lock` records and fails if a
   tool or platform is missing from it, instead of resolving a version.
3. `just --list` shows the recipes by group. Arguments after a recipe name pass
   through unchanged, for example `just state plan -out=state.tfplan`.

After changing a version in `mise.toml`, run `mise lock --platform linux-x64` and
commit `mise.toml`, `mise.lock` and `.mise/locks/` together. Where `ci.yml` pins the
same tool (OpenTofu, gitleaks, actionlint, zizmor), the versions are identical;
`markdownlint-cli2` is the version that the pinned `markdownlint-cli2-action` bundles.

## Groups

- **checks**: offline, no secrets, safe anywhere. `just check` runs what CI runs:
  `lint` (shellcheck, `tofu fmt -check`, markdownlint, actionlint, zizmor), `test`
  (every `*.test.sh`), `validate` (`tofu init -backend=false` and `tofu validate` in
  every OpenTofu directory; no state is read), `gitleaks` and `iac-scan` (checkov
  through `uvx`). Not in `just`: CI's offline check of relative Markdown links, which
  stays inline in `ci.yml`.
- **laptop: state**, **laptop: micro-1**, **laptop: arm-1**, **laptop: ssh**: the
  owner's commands from [bootstrap.md](bootstrap.md) and
  [ssh-access.md](ssh-access.md). They read `~/.config/infrastructure/` (or
  `INFRA_CONFIG_DIR`). Every recipe that runs `tofu` through a `run.sh` wrapper needs
  the state passphrase; the `vm-env.sh` recipes need SSH to the VM, the `arm1-*`
  Vault recipes an OCI CLI session, the `*-github-*` recipes `gh`. Agents never run
  them.

`micro1-deploy` (`bootstrap/micro-1/vm-env.sh deploy`) replaces the clone of this
repository on micro-1. It refuses unless the local checkout is clean and its `HEAD`
is `origin/main` after a fetch, and while none of the three files below is marked
skip-worktree or assume-unchanged. It then sends `compose.yml`, `install-policy.sh` and
`access-policy.rego` as they are in that commit (`git archive`, not the working tree)
over SSH into `~/infrastructure/bootstrap/micro-1/` on the VM and pulls the images.
The restart, `docker compose --env-file secrets.env up -d --wait` (fails unless every
container runs and postgres is healthy), runs as a systemd job on the VM
(`micro1-deploy-<time>`): it can replace the cloudflared container that carries the
SSH session, so it must survive the drop. The laptop asks for the result until the
job is done (60 tries), then lists the services. `secrets.env` on the
VM is never read or changed. The backend publishes no port, so there is no HTTP
check. With deploy, the VM needs no clone: the other files of the clone are unused,
and removing them is the owner's call, by hand. Tested with stubs only; not yet run
against micro-1.

`authentik-recovery-key` prints a one-time login link: a secret.

## CI

The `justfile` job in `ci.yml` installs mise with `jdx/mise-action` (pinned by
commit SHA, mise version and the SHA-256 of the mise binary pinned; it adds
`--locked` to `mise install` because `mise.lock` exists), then runs
`just test`. That includes `scripts/justfile.test.sh`: the justfile parses and is
formatted (`just --fmt --check --unstable`), every recipe dry-runs, every script it
names is a tracked executable, and the subcommands of each `vm-env.sh` and
`github-env.sh` match the recipes in both directions. The other CI jobs are
unchanged and do not use mise.
