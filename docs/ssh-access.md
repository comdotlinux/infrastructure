# Owner SSH through Cloudflare Access

Status: applied; owner SSH through Access was tested on both VMs on 2026-12-14. The
pull request "Close public port 22" removed the public port 22 rule from the security
list in `stacks/oci`; applied on 2026-12-14, then checked: TCP 22 is filtered from
outside on both VMs and SSH through the tunnel works. Everything
else here is laptop-only: Cloudflare is managed in `bootstrap/arm-1` and
`bootstrap/micro-1`, which the pipeline never runs.

## How it works

```text
laptop ssh --ProxyCommand cloudflared access ssh--> Cloudflare Access (passkey or email PIN, owner only)
  --> tunnel arm-1-ci       --> cloudflared on arm-1 (systemd)  --> sshd localhost:22
  --> tunnel micro-1-digger --> cloudflared on micro-1 (Docker) --> sshd host.docker.internal:22
```

- **arm-1**: a new hostname (`TF_VAR_owner_ssh_hostname`, for example
  `ssh-arm1.example.org`) on the existing `arm-1-ci` tunnel, routed to
  `ssh://localhost:22`, with its own DNS record and its own Access application
  `arm-1 owner SSH`. The CI hostname and its Service Auth application stay as they
  are: the CI application answers 401 instead of a login page and keeps one-hour
  sessions, and either application can be revoked without the other.
- **micro-1**: a new hostname (`TF_VAR_ssh_hostname`, for example
  `ssh-micro1.example.org`) on the existing `micro-1-digger` tunnel, with the
  application `micro-1 owner SSH`. cloudflared runs in a container, where `localhost`
  is the container, so the route goes to `ssh://host.docker.internal:22`; the
  `extra_hosts: host.docker.internal:host-gateway` line in `compose.yml` makes that
  name the gateway address of Docker's default bridge `docker0` (usually
  `172.17.0.1`), which is the host. sshd sees the login from the container's address
  on the Compose network (a `172.x` address).
- **Access**: each application has one policy, `allow`, that includes only
  `TF_VAR_owner_email`. Sessions last 24 hours. The owner logs in with a
  passkey, with the email one-time PIN as fallback: `allowed_idps` holds the ids in
  `TF_VAR_owner_idp_ids` (passkeys first, one-time PIN second), so no other identity
  provider of the account can sign in to these applications. With two ids Cloudflare
  shows a chooser page; `auto_redirect_to_identity` is only set when the list has
  exactly one id (the provider requires that). Never add a third-party IdP (Google,
  Apple, OIDC): the `email` include trusts the email address the IdP asserts, so the
  IdP's account security becomes the lock on SSH. Each route also sets
  `origin_request.access.required` with the application's `aud`, so cloudflared on
  the VM refuses a connection without a valid token for that application even if the
  application is removed or loosened (as for CI, [bootstrap.md](bootstrap.md#bootstraparm-1)).
- **SSH itself is unchanged**: the smartcard key in ssh-agent, the same users, the
  same `authorized_keys`. Cloudflare's short-lived SSH certificates are not used. On
  arm-1 the login arrives from `127.0.0.1` as `ubuntu`; `AllowUsers ubuntu` already
  allows it.
- **The scripts**: every laptop script reaches a VM with `ssh "$ARM1_SSH"` or
  `ssh "$MICRO1_SSH"`. Pointing those variables at the `*-access` Host aliases below
  moves all of them to the tunnel without a code change; pointing them back at the
  public address undoes it. `scripts/arm1-ssh.sh` (CI, `stacks/k3s`) already goes
  through the CI tunnel and is not affected.

Cost: Access applications, tunnels and DNS records are part of the Zero Trust Free
plan; the owner uses one user seat ("A user consumes a seat when they perform an
authentication event", Cloudflare seat management). The Free plan's limit of 50
custom applications (Cloudflare account limits) leaves room: this adds two, for four
in total. The Free plan's seat count (50 users) is from Cloudflare's plan page and was
not re-checked for this change.

## Owner runbook

In order. Steps 1 to 4 change nothing on the VMs' SSH; until step 7 nothing depends on
the tunnel.

1. **Passkeys and one-time PIN login.** Zero Trust > Integrations > Identity
   providers: if "One-time PIN" or "Passkeys" is not listed, select "Add new identity
   provider" and add it. Cloudflare: "OTP is no longer added automatically". No API
   token change is needed for this. Then list the ids:

   ```sh
   cf zero-trust identity-providers list 2>/dev/null | sed -n '/^\[/,$p' | jq -r '.[] | select(.type=="onetimepin" or .type=="passkeys") | "\(.type) \(.id)"'
   ```

   Without that CLI, use an API token with Account, Access: Organizations, Identity
   Providers, and Groups, Read (a separate, short-lived token is enough; the
   bootstrap token does not need it) and
   `curl -fsS -H "Authorization: Bearer $token" https://api.cloudflare.com/client/v4/accounts/<account id>/access/identity_providers`.
2. **Variables** (outside the repository). Both `.vars` files get the same line,
   passkeys first, one-time PIN second:

   ```sh
   export TF_VAR_owner_idp_ids='["<passkeys id>","<onetimepin id>"]'
   ```

   - `arm-1.vars`: `export TF_VAR_owner_ssh_hostname=<ssh hostname for arm-1>` and
     `export TF_VAR_owner_email=<owner email>`.
   - `micro-1.vars`: `export TF_VAR_ssh_hostname=<ssh hostname for micro-1>`,
     `export TF_VAR_owner_email=<owner email>` and
     `export TF_VAR_team_name=<Zero Trust team name>` (the same as in `arm-1.vars`).

   Both hostnames in the zone of `TF_VAR_cloudflare_zone_id`.
3. **Cloudflare API token** (`cloudflare-token`): `bootstrap/micro-1` now also needs
   Account, Access: Apps and Policies, Edit. Both directories read the same token
   file, and `bootstrap/arm-1` has needed that permission since it was applied, so
   no change is expected; if the micro-1 plan fails with an authorisation error, add
   it. No new permission otherwise.
4. **Apply** (each plan should only add resources and update the tunnel config in
   place; any destroy or replace is a stop):

   ```sh
   just arm1 plan -out=arm1.tfplan     # 3 to add, 1 to change
   just arm1 apply arm1.tfplan
   just micro1 plan -out=micro1.tfplan # 3 to add, 1 to change
   just micro1 apply micro1.tfplan
   ```

5. **micro-1 container**: after this pull request is merged, from a clean checkout at
   `origin/main`: `just micro1-deploy`. It recreates the cloudflared container with
   the `extra_hosts` line. Until then the micro-1 SSH route answers with an error.
6. **cloudflared on the laptop**: install it (a package or the release binary) and
   check `cloudflared --version`.
7. **ssh config**: `just ssh-config` prints two Host blocks, `arm-1-access` and
   `micro-1-access`, from the vars files. Copy them into `~/.ssh/config` by hand.
8. **Test** (the first run opens the browser for the passkey or PIN; the first connection asks
   to trust a host key under the new name: compare it with the VM's
   `sudo ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub`; with port 22 closed, run
   it over a session that is already open or through the other path):

   ```sh
   ssh arm-1-access 'hostname; echo "$SSH_CONNECTION"'   # from 127.0.0.1
   ssh micro-1-access 'hostname; echo "$SSH_CONNECTION"' # from a 172.x Compose address
   ```

   If micro-1 refuses: `sudo sshd -T | grep -iE '^(listenaddress|allowusers)'` on
   micro-1 over port 22; sshd must listen on the `docker0` gateway address (default:
   all addresses) and allow the user from any source.
9. **Switch the scripts**: in `arm-1.vars` set `ARM1_SSH=<user>@arm-1-access`, in
   `micro-1.vars` `MICRO1_SSH=<user>@micro-1-access`. Check with `just arm1-status`
   for arm-1; for micro-1 the next `just micro1-deploy` uses it.

You may name the Host aliases freely; `ARM1_SSH` and `MICRO1_SSH` must point at the
alias you chose.

Port 22 was closed by the pull request "Close public port 22" (the plan's step 7,
part B), applied and checked on 2026-12-14.

## First login of the day

Run `cloudflared access login https://<ssh hostname>` before `ssh`. Without it, the
first `ssh` of a session can time out during the banner exchange while the browser
login runs. With the 24-hour session cached, `ssh` then connects at once.

## Break-glass

For when the tunnel or Access is down now that port 22 is closed. Needs the owner's OCI
CLI session (`~/.local/bin/oci session authenticate`, profile `DEFAULT`) and
`bootstrap.vars`; no state passphrase.

```sh
just break-glass-open    # port 22 from this laptop's public IPv4 /32, both VMs
ssh <user>@<public IP of the VM>
just break-glass-close   # remove it again
```

`scripts/break-glass-ssh.sh` finds the security list through the VMs' subnet `public`
(exactly one AVAILABLE subnet of that name with exactly one security list, which must
carry the name from `stacks/oci/main.tf`), not by the list's name: the tenancy had a
second, unmanaged VCN whose security list had the same name (a leftover with port 22
open; deleted on 2026-12-14). It reads the address from `https://1.1.1.1/cdn-cgi/trace` over IPv4,
refuses while Cloudflare WARP is on (the trace must say `warp=off`; through WARP the
address would be Cloudflare's) and bypasses any proxy (`--noproxy '*'`), prints the
exact rule it adds or removes and the rule counts, and asks before it
writes (`--yes` skips the question). It adds one rule, TCP 22 from `<ip>/32`, with the
description `break-glass-ssh (scripts/break-glass-ssh.sh)`, and `close` removes only
rules with that description; the rules of `stacks/oci` have none. It writes the whole
list back with `--if-match` on the etag it read, so a change in between fails instead
of being lost. A second `open` from the same address, or a `close` with nothing to
remove, changes nothing. Tested with stubs only (`scripts/break-glass-ssh.test.sh`);
not yet run against Oracle.

Interaction with OpenTofu: the security list is one resource in `stacks/oci` with its
rules inline, so OpenTofu sees a break-glass rule as drift. The next plan of
`stacks/oci` shows it removed, and an apply removes it. That is the intended end state
(a temporary hole should not outlive the emergency), but the plan is posted as a
public pull request comment and would show the address. So: run
`just break-glass-close` before opening any pull request that changes `stacks/oci`.
Digger plans `stacks/oci` only when a pull request changes it; there is no scheduled
drift check.

A second net in the pipeline: for jobs in `stacks/oci` (spec `.job.projectDir`), the Digger job runs
`scripts/break-glass-guard.sh` after the OCI login and before Digger. It reads every
security list with the name from `stacks/oci/main.tf`, so also any unmanaged list of
the same name (none since the leftover VCN was deleted on 2026-12-14; one signed GET to the OCI API with the job's session; the runner has no
OCI CLI; the CI user's `read virtual-network-family` covers it) and fails the job if
any ingress rule carries the break-glass description, before any plan is made. Its
output names only that description and a count, never an address or OCID. The
workflow takes the script from the default branch, so the guard works only once it is
merged to `main`; until then an `oci` job fails with "not on the default branch". Tested
with stubs only (`scripts/break-glass-guard.test.sh`, request signature checked with
openssl); not yet run against Oracle. Alternatives not taken: `ignore_changes` on the rules would also hide
the closing of port 22 and every later rule change from review; a separate network
security group would need VNIC changes and create rights that the CI user does not
have.
