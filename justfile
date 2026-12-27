# Every command of this repository. `just --list` shows them by group; docs/tooling.md
# explains which need the laptop and the state passphrase. Recipes only call the
# scripts; arguments after the recipe name pass through unchanged.

set shell := ["bash", "-euo", "pipefail", "-c"]
set positional-arguments

tofu_dirs := "bootstrap/state bootstrap/micro-1 bootstrap/arm-1 stacks/oci stacks/k3s stacks/platform stacks/authentik stacks/identity stacks/pgadmin"
arm1_vars := "${INFRA_CONFIG_DIR:-$HOME/.config/infrastructure}/arm-1.vars"

# List the recipes
default:
    @just --list

# Oracle Cli Login with default profile and expected region
[group('laptop: oci-login')]
oci-login:
    oci session authenticate --config-file ~/.oci/config --profile-name DEFAULT --auth security_token --region eu-frankfurt-1

# --- checks: offline, no secrets; CI runs the same ---

# Every check CI runs: lint, self-tests, tofu validate, secret and IaC scans
[group('checks')]
check: lint test validate gitleaks iac-scan

# shellcheck, tofu fmt, markdownlint, workflow lint
[group('checks')]
lint: shellcheck fmt-check markdownlint workflow-lint

# Every *.test.sh self-test, the justfile test among them
[group('checks')]
test:
    #!/usr/bin/env bash
    set -euo pipefail
    status=0
    while IFS= read -r t; do
      echo "== $t"
      "./$t" || { echo "FAILED: $t"; status=1; }
    done < <(git ls-files '*.test.sh')
    exit "$status"

# The justfile self-test only
[group('checks')]
justfile-test:
    scripts/justfile.test.sh

# shellcheck on every tracked *.sh
[group('checks')]
shellcheck:
    git ls-files -z '*.sh' | xargs -0 shellcheck

# tofu fmt -check in every OpenTofu directory
[group('checks')]
fmt-check:
    for d in {{ tofu_dirs }}; do tofu -chdir="$d" fmt -check -recursive -diff; done

# tofu fmt (writes) in every OpenTofu directory
[group('checks')]
fmt:
    for d in {{ tofu_dirs }}; do tofu -chdir="$d" fmt -recursive; done

# tofu init -backend=false and validate in every OpenTofu directory (no state is read)
[group('checks')]
validate:
    for d in {{ tofu_dirs }}; do echo "== $d"; tofu -chdir="$d" init -backend=false -input=false >/dev/null; tofu -chdir="$d" validate; done

# markdownlint-cli2 on every Markdown file
[group('checks')]
markdownlint:
    markdownlint-cli2 "**/*.md"

# actionlint and zizmor (pedantic) on the workflows
[group('checks')]
workflow-lint:
    actionlint -color
    zizmor --persona pedantic .github/workflows

# gitleaks over the full git history, redacted
[group('checks')]
gitleaks:
    gitleaks git --redact --no-banner -v .

# checkov 3.4.14 on the OpenTofu code
[group('checks')]
iac-scan:
    uvx checkov@3.4.14 --directory . --framework terraform --quiet --compact

# --- state and stacks/oci: laptop only, need the state passphrase ---

# tofu in bootstrap/state, e.g. `just state plan`
[group('laptop: state')]
state *args:
    bootstrap/state/run.sh "$@"

# github-env.sh push: production environment secrets
[group('laptop: state')]
state-github-push:
    bootstrap/state/github-env.sh push

# github-env.sh rotate-s3 [-auto-approve]: new S3 key for the state bucket
[group('laptop: state')]
state-github-rotate-s3 *args:
    bootstrap/state/github-env.sh rotate-s3 "$@"

# github-env.sh rotate-oidc: new OIDC client secret
[group('laptop: state')]
state-github-rotate-oidc:
    bootstrap/state/github-env.sh rotate-oidc

# tofu in stacks/oci against the remote state, e.g. `just oci plan`
[group('laptop: state')]
oci *args:
    stacks/oci/run.sh "$@"

# --- SSH to both VMs: laptop only (docs/ssh-access.md) ---

# Print the ssh_config Host blocks for arm-1 and micro-1 through Cloudflare Access (writes nothing)
[group('laptop: ssh')]
ssh-config:
    scripts/ssh-config.sh

# Break-glass: open port 22 for this laptop's public IPv4 /32 on both VMs (asks first; --yes skips)
[group('laptop: ssh')]
break-glass-open *args:
    scripts/break-glass-ssh.sh open "$@"

# Break-glass: remove every break-glass port 22 rule again (asks first; --yes skips)
[group('laptop: ssh')]
break-glass-close *args:
    scripts/break-glass-ssh.sh close "$@"

# --- laptop-only files to and from KeePassXC (docs/bootstrap.md) ---

# Import every laptop-only file into $INFRA_KDBX; run after every change and every bootstrap apply
[group('laptop: keepass')]
keepass-store:
    bootstrap/keepass.sh store

# Export the files from $INFRA_KDBX on a new machine (mode 600; never overwrites a file that differs)
[group('laptop: keepass')]
keepass-restore:
    bootstrap/keepass.sh restore

# Compare each local file with its copy in $INFRA_KDBX: match, differs, local only, kdbx only
[group('laptop: keepass')]
keepass-check:
    bootstrap/keepass.sh check

# --- micro-1: laptop only ---

# tofu in bootstrap/micro-1 (tunnel, DNS), e.g. `just micro1 plan`
[group('laptop: micro-1')]
micro1 *args:
    bootstrap/micro-1/run.sh "$@"

# Copy compose.yml and the policy files to micro-1 (clean checkout at origin/main only), up -d, health check
[group('laptop: micro-1')]
micro1-deploy:
    bootstrap/micro-1/vm-env.sh deploy

# Create secrets.env on micro-1 (never overwrites)
[group('laptop: micro-1')]
micro1-init:
    bootstrap/micro-1/vm-env.sh init

# Web UI password to the clipboard
[group('laptop: micro-1')]
micro1-copy-ui-password:
    bootstrap/micro-1/vm-env.sh copy-ui-password

# Clear GITHUB_ORG and restart the backend
[group('laptop: micro-1')]
micro1-prepare-app:
    bootstrap/micro-1/vm-env.sh prepare-app

# GitHub App values from the copied setup page
[group('laptop: micro-1')]
micro1-set-app:
    bootstrap/micro-1/vm-env.sh set-app

# Install the access policy for the App's organisation
[group('laptop: micro-1')]
micro1-install-policy:
    bootstrap/micro-1/vm-env.sh install-policy

# DIGGER_HOSTNAME from micro-1.vars, restart
[group('laptop: micro-1')]
micro1-set-hostname:
    bootstrap/micro-1/vm-env.sh set-hostname

# --- arm-1: laptop only ---

# tofu in bootstrap/arm-1 (tunnels, DNS, Access), e.g. `just arm1 plan`
[group('laptop: arm-1')]
arm1 *args:
    bootstrap/arm-1/run.sh "$@"

# Install or update the cloudflared service on arm-1
[group('laptop: arm-1')]
arm1-cloudflared:
    bootstrap/arm-1/vm-env.sh cloudflared

# Add or replace the CI key line
[group('laptop: arm-1')]
arm1-ci-user:
    bootstrap/arm-1/vm-env.sh ci-user

# Kill switch: remove the CI key line
[group('laptop: arm-1')]
arm1-remove-ci-key:
    bootstrap/arm-1/vm-env.sh remove-ci-key

# Vault copies, then namespace authentik and its Secrets (needs an OCI CLI session)
[group('laptop: arm-1')]
arm1-authentik-secrets:
    bootstrap/arm-1/vm-env.sh authentik-secrets

# Step 6: asks for the Google client and the authentik API token; Vault copies, then Secrets (needs an OCI CLI session)
[group('laptop: arm-1')]
arm1-identity-secrets:
    bootstrap/arm-1/vm-env.sh identity-secrets

# GitHub and Apple sign-in: asks for the GitHub OAuth app, the Apple IDs and the .p8 path; Vault copies, then Secrets (needs an OCI CLI session)
[group('laptop: arm-1')]
arm1-identity-sources-secrets:
    bootstrap/arm-1/vm-env.sh identity-sources-secrets

# Turnstile before login: the widget's site key and secret from bootstrap/arm-1 state; Vault copies, then the Secret (needs an OCI CLI session)
[group('laptop: arm-1')]
arm1-turnstile-secrets:
    bootstrap/arm-1/vm-env.sh turnstile-secrets

# pgAdmin: asks for its authentik API token; Vault copies, then namespace pgadmin and its Secrets (needs an OCI CLI session)
[group('laptop: arm-1')]
arm1-pgadmin-secrets:
    bootstrap/arm-1/vm-env.sh pgadmin-secrets

# authentik Secrets from the Vault only, after a rebuild (needs an OCI CLI session)
[group('laptop: arm-1')]
arm1-restore-secrets:
    bootstrap/arm-1/vm-env.sh restore-secrets

# authentik and step 6 Secrets against their Vault copies, by hash (needs an OCI CLI session)
[group('laptop: arm-1')]
arm1-check:
    bootstrap/arm-1/vm-env.sh check

# Service, CI key, sshd user limits, authentik Secret names
[group('laptop: arm-1')]
arm1-status:
    bootstrap/arm-1/vm-env.sh status

# github-env.sh push: hostnames, user, host key, token
[group('laptop: arm-1')]
arm1-github-push:
    bootstrap/arm-1/github-env.sh push

# github-env.sh rotate-key: new CI key pair on the VM and in GitHub
[group('laptop: arm-1')]
arm1-github-rotate-key:
    bootstrap/arm-1/github-env.sh rotate-key

# github-env.sh rotate-token: new service token, push
[group('laptop: arm-1')]
arm1-github-rotate-token:
    bootstrap/arm-1/github-env.sh rotate-token

# k3s kubectl on arm-1 over the owner's SSH session, e.g. `just arm1-kubectl -n authentik get pods`
[group('laptop: arm-1')]
arm1-kubectl *args:
    source "{{ arm1_vars }}"; ssh "$ARM1_SSH" sudo k3s kubectl "$(printf '%q ' "$@")"

# Copy arm-1's k3s kubeconfig (cluster admin) to ~/.kube/arm-1.yaml again, mode 600; a failed copy keeps the old file (docs/k3s.md)
[group('laptop: arm-1')]
arm1-kubeconfig:
    scripts/arm1-kubeconfig.sh fetch

# kubectl or Lens: copy ~/.kube/arm-1.yaml if missing, then SSH tunnel to 127.0.0.1:6443 until Ctrl-C; exits if 6443 is taken
[group('laptop: arm-1')]
arm1-kube-tunnel:
    scripts/arm1-kubeconfig.sh tunnel

# authentik on http://127.0.0.1:19000 through SSH and a port-forward (first login, docs/authentik.md)
[group('laptop: arm-1')]
authentik-port-forward:
    source "{{ arm1_vars }}"; ssh -L 19000:127.0.0.1:19000 "$ARM1_SSH" sudo k3s kubectl -n authentik port-forward service/authentik-server 19000:80

# Restore test: create authentik-db-restore-test from the latest backup (docs/authentik.md)
[group('laptop: arm-1')]
restore-test-start:
    scripts/restore-test.sh start

# Restore test: wait for Ready, read-only checks, PASS or FAIL
[group('laptop: arm-1')]
restore-test-check:
    scripts/restore-test.sh check

# Restore test: the test cluster and its pods
[group('laptop: arm-1')]
restore-test-status:
    scripts/restore-test.sh status

# Restore test: list the test resources; delete them only with --yes
[group('laptop: arm-1')]
restore-test-clean *args:
    scripts/restore-test.sh clean "$@"

# PRINTS A SECRET LINK: authentik recovery key for a user, valid for <minutes>
[group('laptop: arm-1')]
authentik-recovery-key minutes="10" user="akadmin":
    source "{{ arm1_vars }}"; ssh "$ARM1_SSH" sudo k3s kubectl -n authentik exec deployment/authentik-worker -c worker -- ak create_recovery_key "$(printf '%q' "$1")" "$(printf '%q' "$2")"
