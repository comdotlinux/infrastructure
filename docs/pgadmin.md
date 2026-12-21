# pgAdmin

**Status: built, not applied. Nothing of it has run.** `stacks/pgadmin` passes
`tofu validate`; it has not been planned or applied. The laptop part
(`vm-env.sh pgadmin-secrets`) is tested with stubs only (`vm-env.test.sh`). The tunnel
route and DNS record in `bootstrap/arm-1` are not applied. See
[Not yet tested](#not-yet-tested).

## What it is

One shared pgAdmin 4 (9.20, arm64) in namespace `pgadmin` on arm-1: the web UI for
every CloudNativePG cluster in k3s. `authentik-db` is the first database it serves.

- Reachable only through the `authentik` Cloudflare tunnel, then Traefik, then an
  authentik forward-auth check. No inbound port, no Cloudflare Access application.
- Only members of the authentik group `pgadmin-users` get through. pgAdmin has no
  login of its own: it takes the user from the header `X-authentik-email`.
- Authentication uses authentik's embedded outpost, which runs inside the
  `authentik-server` pods. No separate outpost workload, no outpost token.
- A database is reachable only after its own stack admits pgAdmin with an ingress
  rule (opt-in per database).
- Members add their own servers in pgAdmin with their own PostgreSQL roles. No
  database credential is in a Kubernetes Secret or in OpenTofu.
- State (accounts, server definitions, sessions) is on a 1Gi `local-path` PVC and
  survives pod restarts. It has no backup. A saved database password lasts one pgAdmin
  session only ([Saved passwords](#saved-passwords)).

One pgAdmin per database was rejected: each would cost up to 1Gi of memory, a PVC, a
hostname, a tunnel route and an authentik application, while one pgAdmin lists every
database as a server.

## Request path

```text
browser -> Cloudflare -> authentik tunnel -> cloudflared (namespace authentik)
  -> Traefik, Service traefik.kube-system port 80, entryPoint web
     PathPrefix(`/outpost.goauthentik.io/`), priority 100, IngressRoute pgadmin-outpost (ns authentik)
       -> Middleware pgadmin-outpost-proto -> Service authentik-server port 80 (pod 9000)
     PathPrefix(`/`), priority 10, IngressRoute pgadmin (ns pgadmin)
       -> Middleware pgadmin-proto -> Middleware pgadmin-authentik (forwardAuth)
            asks http://authentik-server.authentik.svc.cluster.local:80/outpost.goauthentik.io/auth/traefik
            200: request goes on with the X-authentik-* headers from authentik's answer
            otherwise: authentik's answer (302 to sign-in) goes back to the browser
       -> Service pgadmin port 8080 (ns pgadmin)
pgAdmin -> port 5432 of a CloudNativePG pod (TLS), for example authentik-db-rw.authentik.svc
```

A browser without an authentik session for `pgadmin.example.org` gets a 302 to
`/outpost.goauthentik.io/start?rd=https://pgadmin.example.org/...`. That path goes to
authentik, which sends the browser to the sign-in on `auth.example.org` (Turnstile,
then the login buttons), then back to the outpost callback on the pgAdmin hostname,
which sets the session cookie. The provider's mode is `forward_single`: the cookie is
for the pgAdmin hostname only.

## What it creates

`stacks/pgadmin` (Digger project `pgadmin`, `depends_on: [authentik]`):

| Resource                                 | Namespace   | Purpose                                                                  |
| ---------------------------------------- | ----------- | ------------------------------------------------------------------------ |
| `authentik_provider_proxy.pgadmin`       | authentik   | proxy provider `pgadmin`, mode `forward_single`, default flows           |
| `authentik_application.pgadmin`          | authentik   | application `pgAdmin`, slug `pgadmin`                                    |
| `authentik_group.pgadmin_users`          | authentik   | group `pgadmin-users`; members are added by hand                         |
| `authentik_policy_binding.pgadmin_users` | authentik   | the group bound to the application, order 0                              |
| `authentik_outpost.embedded` (imported)  | authentik   | the embedded outpost; its provider list becomes `[pgadmin]`              |
| Secret `pgadmin-db-ca`                   | `pgadmin`   | one `<namespace>-<cluster>.crt` per listed database; never `ca.key`      |
| PVC `pgadmin`                            | `pgadmin`   | 1Gi `local-path` at `/var/lib/pgadmin`                                   |
| Deployment `pgadmin`                     | `pgadmin`   | one replica, `strategy: Recreate`                                        |
| Service `pgadmin`                        | `pgadmin`   | ClusterIP, port 8080                                                     |
| Middleware `pgadmin-proto`               | `pgadmin`   | sets `X-Forwarded-Proto: https`                                          |
| Middleware `pgadmin-authentik`           | `pgadmin`   | forwardAuth to the embedded outpost                                      |
| IngressRoute `pgadmin`                   | `pgadmin`   | `` PathPrefix(`/`) ``, priority 10, to Service `pgadmin`                 |
| Middleware `pgadmin-outpost-proto`       | `authentik` | sets `X-Forwarded-Proto: https`                                          |
| IngressRoute `pgadmin-outpost`           | `authentik` | `` PathPrefix(`/outpost.goauthentik.io/`) ``, priority 100, to authentik |
| NetworkPolicy `default-deny-ingress`     | `pgadmin`   | no ingress to any pod of the namespace                                   |
| NetworkPolicy `pgadmin-from-traefik`     | `pgadmin`   | TCP 8080 from the Traefik pods only                                      |
| NetworkPolicy `pgadmin-egress`           | `pgadmin`   | DNS, and TCP 5432 to CloudNativePG pods; nothing else                    |

The PVC is a `kubernetes_manifest`, not `kubernetes_persistent_volume_claim_v1`:
`local-path` binds a volume only when a pod uses it, and the latter resource would wait
for `Bound` and hang. The Deployment and the route `pgadmin` wait for the group
binding: without a binding, every authentik user may use an application. Both
IngressRoutes wait for the outpost.

Not created here: namespace `pgadmin` and its three Secrets, made on the laptop by
`vm-env.sh pgadmin-secrets` ([Secrets](#secrets)). The namespace enforces Pod Security
`restricted`.

`stacks/authentik` gets two added rules ([authentik.md](authentik.md#network-policies)):
a `from` entry in `authentik-server-from-cloudflared` (Traefik pods in `kube-system`,
TCP 9000), so Traefik reaches the embedded outpost, and a `from` entry in
`authentik-db-ingress` (the pgAdmin pod, TCP 5432), the opt-in of `authentik-db`.

`bootstrap/arm-1/authentik.tf` gets a route in the `authentik` tunnel, the pgAdmin
hostname to `http://traefik.kube-system.svc.cluster.local:80`, before the 404, and a
proxied CNAME for the hostname.

## pgAdmin settings

The image is pinned by the digest of its multi-arch index
(`local.pgadmin_image` in `stacks/pgadmin/main.tf`).

Every `PGADMIN_CONFIG_*` value is written verbatim as Python into `config_distro.py`
by the image's entrypoint (`pkg/docker/entrypoint.sh`); only `true` and `false` are
turned into `True` and `False`. A string therefore needs its own quotes inside the
value (`'X-authentik-email'`), and a list is written as a Python list. The entrypoint
writes that file only when it does not exist yet, so the root file system stays
writable. Each new pod is a new container, so a changed value takes effect with the
next rollout.

| Variable                                           | Value                      | Why                                                                                                              |
| -------------------------------------------------- | -------------------------- | ---------------------------------------------------------------------------------------------------------------- |
| `PGADMIN_DEFAULT_EMAIL`                            | Secret `pgadmin-bootstrap` | required by the entrypoint to create the configuration database; see [The default account](#the-default-account) |
| `PGADMIN_DEFAULT_PASSWORD`                         | Secret `pgadmin-bootstrap` | required by the entrypoint; nobody can sign in with it                                                           |
| `PGADMIN_LISTEN_PORT`                              | `8080`                     | port 80 needs root; the pod runs as uid 5050                                                                     |
| `PGADMIN_DISABLE_POSTFIX`                          | `true`                     | no mail server in the pod                                                                                        |
| `PGADMIN_CONFIG_SERVER_MODE`                       | `True`                     | multi-user server mode                                                                                           |
| `PGADMIN_CONFIG_AUTHENTICATION_SOURCES`            | `['webserver']`            | the user comes from the web server (here a header); no pgAdmin login form                                        |
| `PGADMIN_CONFIG_WEBSERVER_AUTO_CREATE_USER`        | `True`                     | a member's first visit creates their pgAdmin account                                                             |
| `PGADMIN_CONFIG_WEBSERVER_REMOTE_USER`             | `'X-authentik-email'`      | the header that names the user                                                                                   |
| `PGADMIN_CONFIG_WEBSERVER_REMOTE_USER_FROM_HEADER` | `True`                     | read the user from that request header, not from the WSGI environment                                            |
| `PGADMIN_CONFIG_WEBSERVER_TRUSTED_PROXIES`         | `['10.42.0.0/16']`         | the header counts only from a peer in the pod network                                                            |
| `PGADMIN_CONFIG_MASTER_PASSWORD_REQUIRED`          | `False`                    | no master password prompt; a saved password lasts one session ([Saved passwords](#saved-passwords))              |
| `PGADMIN_CONFIG_UPGRADE_CHECK_ENABLED`             | `False`                    | no internet egress, so the check could only fail                                                                 |

The pod: uid, gid and `fsGroup` 5050 (the image's user `pgadmin`; started non-root,
the entrypoint ignores `PUID` and `PGID`), `runAsNonRoot`, seccomp `RuntimeDefault`,
no privilege escalation, every capability dropped, no read-only root file system (the
entrypoint writes `config_distro.py`), `automountServiceAccountToken: false`. Probes
on `/misc/ping`, port 8080: startup every 2 s up to 60 times, readiness every 5 s,
liveness every 30 s. Requests 50m CPU and 256Mi memory, limit 1Gi memory. Mounts: the
PVC at `/var/lib/pgadmin`, Secret `pgadmin-db-ca` read-only at `/pgadmin-ca`, an
`emptyDir` at `/tmp`. `strategy: Recreate`, because the volume is `ReadWriteOnce`.

pgAdmin keeps its configuration database, sessions and `SECRET_KEY` on the PVC
(`SECRET_KEY` is generated on the first start and stored in the `keys` table), so
accounts, server definitions and sessions survive a pod restart. Saved database
passwords do not outlast the session ([Saved passwords](#saved-passwords)).

The pgAdmin account is keyed by the authentik email. A member's authentik email must
stay stable and unique: a changed address gives a new, empty pgAdmin account.

### The default account

The entrypoint needs `PGADMIN_DEFAULT_EMAIL` and `PGADMIN_DEFAULT_PASSWORD` to create
the configuration database on the first start, and makes an internal account from
them. Nobody can sign in with it: only the webserver source is on, and pgAdmin refuses
a user whose source is not the webserver (`web/pgadmin/authenticate/webserver.py`,
9.20). Every account made through authentik, the owner's included, is a separate
account with the ordinary user role, so no pgAdmin Administrator is reachable. The
entrypoint reads the email only while the configuration database is missing:
changing `TF_VAR_owner_email` later changes nothing inside pgAdmin, although
`vm-env.sh check` still reports `match`.

## Header trust

pgAdmin believes whoever sends `X-authentik-email` from a trusted peer. That makes the
header the weak point of this design, so it is guarded three ways:

1. Only Traefik copies the header into the request. The forwardAuth Middleware lists
   12 headers in `authResponseHeaders` (authentik's list for Traefik:
   `X-authentik-username`, `-groups`, `-entitlements`, `-email`, `-name`, `-uid`,
   `-jwt`, `-meta-jwks`, `-meta-outpost`, `-meta-provider`, `-meta-app`,
   `-meta-version`). Traefik deletes each listed header from the client's request
   before it copies it from authentik's answer (`pkg/middlewares/auth/forward.go`,
   branch v3.6), so a client cannot send its own `X-authentik-email`.
2. The NetworkPolicy `pgadmin-from-traefik` admits only the Traefik pods
   (`app.kubernetes.io/name=traefik` in `kube-system`) on TCP 8080, behind
   `default-deny-ingress`. This is the primary control.
3. `WEBSERVER_TRUSTED_PROXIES` is the pod network `10.42.0.0/16`. pgAdmin checks the
   raw peer address (`web/pgadmin/authenticate/webserver.py`, tag `REL-9_20`). Traefik
   has no fixed pod address, so the whole pod network is trusted: the check refuses
   peers outside the cluster, and the NetworkPolicy narrows the pod network down to
   Traefik and the node itself (below).

The node itself is the gap. Kubernetes always allows traffic from the node to its
pods, whatever the NetworkPolicies say, and such traffic likely leaves with an address
inside the pod network (the bridge address; not verified). So any process on arm-1
can connect to the pod and present any `X-authentik-email`, and is then signed in as
that user (auto-created if new). Accepted: host access is the boundary. Whoever runs
a process on arm-1, or holds the cluster-admin kubeconfig (every Digger job of a stack
with the Kubernetes API step), is already cluster admin and can read the databases
anyway. pgAdmin's `WEBSERVER_SHARED_SECRET` would close the gap, but the secret would
then sit in a Middleware manifest, which the public plan shows.

`trustForwardHeader: true` passes the `X-Forwarded-*` headers of the request to
authentik, including a client's own `X-Forwarded-Host`. Harmless while pgAdmin is the
embedded outpost's only provider; check it again when a second forward-auth
application is added.

The alternative without header trust is the outpost in `proxy` mode, with Traefik out
of the path. It is out of scope ([Out of scope](#out-of-scope)).

## Traefik routes match on path only

The IngressRoutes have no `Host()` rule. The `kubernetes_manifest` resource copies the
manifest into its computed `object` attribute and drops the sensitive mark
(hashicorp/terraform-provider-kubernetes issue #1728, open; provider 3.6.0). A
hostname read from a Secret into a manifest would therefore print in the public plan
comment. The pgAdmin hostname appears only in Secret `pgadmin-hostname` and in the
provider's `external_host`, both sensitive in the plan.

This is safe today because Traefik has no other routes and the tunnel sends Traefik
only the pgAdmin hostname. The route `pgadmin` (`` PathPrefix(`/`) ``) catches everything
that reaches Traefik. Consequence: the next application routed through Traefik needs
another way to carry its hostname that keeps it out of the public plan, for example a
Helm release with sensitive values, or a manifest not managed by OpenTofu. Any
further hostname that the tunnel sends to Traefik would inherit pgAdmin's forward auth
for every path no other route matches, and the outpost path too. A second Traefik
application therefore means adding `Host()` rules to these two routes as well, and a
later rule without `Host()` and with a longer match beats priority 10.

Each route sits in the namespace of its Service and uses Middlewares of its own
namespace: `allowCrossNamespace` stays false. The forwardAuth address is a URL, not a
Traefik Service reference, so it may point into namespace `authentik`.

## `X-Forwarded-Proto`

Traefik on arm-1 has no `forwardedHeaders` setting on entryPoint `web` (Deployment
args, read 2026-12-19), so it does not trust `X-Forwarded-Proto` from cloudflared and
would send `http`: entryPoint `web` is plain HTTP inside the node. authentik builds
the sign-in redirect from that header, and an `rd=http://...` would break the
redirect. Every request came through Cloudflare over HTTPS, so each route sets the
header to `https` with a `headers.customRequestHeaders` Middleware. There are two
(`pgadmin-proto`, `pgadmin-outpost-proto`) because a route may use only a Middleware
of its own namespace. On the route `pgadmin`, `pgadmin-proto` runs before the
forwardAuth, so authentik sees `https`. No change to `stacks/k3s`.

## The embedded outpost

`stacks/pgadmin` imports authentik's embedded outpost (`import` block; the id comes
from data source `authentik_outpost` by the name `authentik Embedded Outpost`, so no
UUID is committed) and sets `protocol_providers = [pgadmin]`, `type = "proxy"`.
`config` stays unset, so authentik keeps its own (its `authentik_host` is the public
authentik URL). `ignore_changes = [service_connection]`: the outpost has no
integration today, and a `Local Kubernetes Cluster` connection exists but is not
attached.

- **The provider list belongs to this stack.** `protocol_providers` is the outpost's
  whole list. A later proxy provider in another stack must be added to this list, or
  the import moves to that stack. Never manage the outpost in two stacks.
- **Before destroying the stack**, remove the outpost from state with a `removed`
  block (`destroy = false`). A destroy would delete the embedded outpost; authentik
  recreates it at start, without providers.
- **After an authentik restart or upgrade**, check in the admin interface,
  **Applications**, **Outposts**, that the embedded outpost still lists `pgadmin` and
  is healthy, and that a new Digger plan for `stacks/pgadmin` is empty. Whether
  authentik resets the embedded outpost on restart is not verified. If the plan
  drifts, stop and decide between `ignore_changes` on the list and a dedicated outpost
  with a typed token.

A dedicated outpost was dropped because a non-superuser API caller cannot create a
token for the outpost's service user: authentik saves the token for the caller
(`authentik/core/api/tokens.py`, `perform_create`).

## Network policies and the database opt-in

k3s enforces NetworkPolicy with its embedded controller. In namespace `pgadmin`:

- `default-deny-ingress`: no ingress to any pod.
- `pgadmin-from-traefik`: the pgAdmin pod accepts TCP 8080 from the Traefik pods only.
- `pgadmin-egress`: the pgAdmin pod may connect to DNS (UDP and TCP 53 to the
  `k8s-app=kube-dns` pods in `kube-system`) and to TCP 5432 of every pod that has the
  label `cnpg.io/cluster`, in any namespace. Nothing else: no internet, so pgAdmin's
  own update check is turned off (`UPGRADE_CHECK_ENABLED`).

The egress rule reaches every CloudNativePG pod. The gate is each database's ingress
policy: a database is closed to pgAdmin until its stack adds a rule for the pgAdmin
pod. The rule in `authentik-db-ingress` is scoped to `namespaceSelector pgadmin` plus
`podSelector app.kubernetes.io/name=pgadmin`, so another pod in namespace `pgadmin`
still cannot connect.

Every database stack must have `default-deny-ingress` in its namespace, as
`stacks/authentik` has. Without it, the database is open to pgAdmin and to every
other pod.

## Secrets

`vm-env.sh pgadmin-secrets` (recipe `just arm1-pgadmin-secrets`) works like
`identity-secrets` ([identity.md](identity.md#secrets)): Vault copy first, with the
owner's OCI CLI session, then the Secret on arm-1 over the owner's SSH session, values
only on stdin. It asks for the API token at a prompt that does not echo; Enter keeps
the Vault copy. It checks `TF_VAR_pgadmin_hostname` as a hostname and
`TF_VAR_owner_email` as an email address and stops before writing anything if either
is wrong (values not shown). It creates namespace `pgadmin` with Pod Security
`restricted` enforced. Before writing, it compares the kept values on arm-1 with their
Vault copies and stops if one differs.

| Secret                            | Key                         | Vault secret name                    | Source                                        | On each run           |
| --------------------------------- | --------------------------- | ------------------------------------ | --------------------------------------------- | --------------------- |
| `pgadmin/pgadmin-bootstrap`       | `PGADMIN_DEFAULT_EMAIL`     | `authentik-pgadmin-default-email`    | `TF_VAR_owner_email` in `arm-1.vars`          | replaced              |
| `pgadmin/pgadmin-bootstrap`       | `PGADMIN_DEFAULT_PASSWORD`  | `authentik-pgadmin-default-password` | `openssl rand -base64 32` on the laptop       | kept                  |
| `pgadmin/pgadmin-hostname`        | `hostname`                  | `authentik-pgadmin-hostname`         | `TF_VAR_pgadmin_hostname`, without `https://` | replaced              |
| `pgadmin/pgadmin-authentik-token` | `token`                     | `authentik-pgadmin-api-token`        | typed, authentik token of `ci-pgadmin`        | replaced; Enter keeps |
| `pgadmin/pgadmin-db-ca`           | `<namespace>-<cluster>.crt` | none: copied by `stacks/pgadmin`     | each listed database's `<cluster>-ca`         | the stack's apply     |

Who reads them: the Deployment reads `pgadmin-bootstrap` and mounts `pgadmin-db-ca`;
the plan of `stacks/pgadmin` reads `pgadmin-hostname` (for `external_host`),
`pgadmin-authentik-token` (the authentik provider) and `authentik/authentik-env` (the
authentik URL). The data sources fail the plan while the Secrets are missing.

The CA data source reads the whole `<cluster>-ca` Secret of each listed database, so
`ca.key` is in the encrypted state of `stacks/pgadmin`, although only `ca.crt` is
copied to namespace `pgadmin`. CloudNativePG uses one CA for server and client
certificates, so whoever holds the state and its passphrase could issue a database
client certificate. The pipeline already has cluster admin and reads the Secret
anyway; the added exposure is the state at rest. Kubernetes provider 3.6.0 has no
ephemeral Secret read that would avoid it.

The Vault names start with `authentik-` because the pipeline's Vault policy excludes
only names matching `authentik-*` (`bootstrap/state/main.tf`); another prefix would
let the CI user read them ([secrets-and-rotation.md](secrets-and-rotation.md#who-may-read-and-write)).
Four new Vault secrets, 27 of the 150 free ones. `vm-env.sh check` compares the four
with their Vault copies; before the first run it prints
`not yet made (pgadmin-secrets)` for each, which is not an error.

The token sits in Secret `pgadmin/pgadmin-authentik-token`. Every Digger job with the
cluster-admin kubeconfig can read it, as for the Secrets of namespace `authentik`.

## Owner runbook

In this order.

1. **authentik role, service account and token** (admin interface, as `akadmin`):
   1. **Directory**, **Roles**, **Create**: name `pgadmin-iac`.
   2. Open the role, **Assigned global permissions**, **Assign permission**, and add
      exactly these:

      | Permission                                       | For                                              |
      | ------------------------------------------------ | ------------------------------------------------ |
      | `authentik_providers_proxy.add_proxyprovider`    | the proxy provider `pgadmin`                     |
      | `authentik_providers_proxy.change_proxyprovider` | the proxy provider `pgadmin`                     |
      | `authentik_providers_proxy.delete_proxyprovider` | the proxy provider `pgadmin`                     |
      | `authentik_providers_proxy.view_proxyprovider`   | the proxy provider `pgadmin`                     |
      | `authentik_core.add_application`                 | the application `pgAdmin`                        |
      | `authentik_core.change_application`              | the application `pgAdmin`                        |
      | `authentik_core.delete_application`              | the application `pgAdmin`                        |
      | `authentik_core.view_application`                | the application `pgAdmin`                        |
      | `authentik_core.add_group`                       | `pgadmin-users`                                  |
      | `authentik_core.change_group`                    | `pgadmin-users`                                  |
      | `authentik_core.delete_group`                    | `pgadmin-users`                                  |
      | `authentik_core.view_group`                      | `pgadmin-users`                                  |
      | `authentik_policies.add_policybinding`           | the group's binding to the application           |
      | `authentik_policies.change_policybinding`        | the group's binding to the application           |
      | `authentik_policies.delete_policybinding`        | the group's binding to the application           |
      | `authentik_policies.view_policybinding`          | the group's binding to the application           |
      | `authentik_outposts.view_outpost`                | the embedded outpost look-up and import          |
      | `authentik_outposts.change_outpost`              | the embedded outpost's provider list             |
      | `authentik_flows.view_flow`                      | the authorization and invalidation flow look-ups |

      Not granted: any token, user or role permission, `add_outpost`,
      `delete_outpost`, any flow change, and "Can access admin interface". A missing
      permission shows as HTTP 403 in the plan; add that one permission, never
      superuser.
   3. **Directory**, **Users**, **Create Service account**: username `ci-pgadmin`,
      **Create group** off. Delete the generated app password afterwards under
      **Directory**, **Tokens and App passwords**.
   4. Open the user `ci-pgadmin`, tab **Roles**, **Add to existing role**:
      `pgadmin-iac`.
   5. **Directory**, **Tokens and App passwords**, **Create**: identifier
      `ci-pgadmin-api`, user `ci-pgadmin`, intent **API**, expiring on, **Expires on**
      365 days from today. Copy the key. It goes into `just arm1-pgadmin-secrets` and
      nowhere else.
2. **`arm-1.vars`**: add `export TF_VAR_pgadmin_hostname=pgadmin.example.org` (the real
   hostname, same zone as the authentik hostname). `TF_VAR_owner_email` is already
   there.
3. **Secrets**, before the pull request is marked ready: the stack's data sources need
   the Secrets, or the Digger plan fails.

   ```sh
   just oci-login                            # profile DEFAULT; lasts about an hour
   just arm1-pgadmin-secrets                 # paste the key of ci-pgadmin-api
   ```

4. Optional: `just arm1-check`. The four `authentik-pgadmin-*` lines must say `match`.
5. **Pull request**: mark it ready, read Digger's plans, then approve the `production`
   run. Expected, derived from the code:
   - `stacks/authentik`: 0 to add, 2 to change, 0 to destroy. The two changes are the
     added `from` rules in `authentik-server-from-cloudflared` and
     `authentik-db-ingress`, in place.
   - `stacks/pgadmin`: 1 to import, 16 to add, 1 to change, 0 to destroy. The import
     is the embedded outpost, and its only changed attribute is `protocol_providers`.

   Any replacement or destroy is a stop. Also check the plan comment for the pgAdmin
   and the authentik hostname: if the provider reformats the outpost's `config`, the
   diff could print `authentik_host`. The import line shows the outpost's UUID, an
   authentik id, not an OCID.
6. **Bootstrap**, after the apply is green, from the laptop:

   ```sh
   just arm1 plan -out=pgadmin.tfplan        # expected: 1 to add, 1 to change, 0 to destroy
   just arm1 apply pgadmin.tfplan
   ```

   The plan adds `cloudflare_dns_record.pgadmin` and changes
   `cloudflare_zero_trust_tunnel_cloudflared_config.authentik` in place (one more
   ingress rule before the 404). Any other change is a stop.
7. **Members**: admin interface, **Directory**, **Groups**, `pgadmin-users`, add the
   users. Each member's authentik email becomes their pgAdmin account.
8. **PostgreSQL roles** per member: see [PostgreSQL roles](#postgresql-roles).

## PostgreSQL roles

Tested by the owner on 2026-12-19 in `authentik-db`. Only the superuser `postgres` can
create roles, and only over the local socket in the primary pod: open psql as in
[authentik.md](authentik.md#postgresql) (`ssh ... kubectl exec ... psql authentik`).
The role `authentik`, the database owner, has no `CREATEROLE`.

Per member, read-only:

```sql
CREATE ROLE pgadmin_<member>_ro LOGIN;
GRANT pg_read_all_data TO pgadmin_<member>_ro;
\password pgadmin_<member>_ro
```

And, for read-write (no DDL):

```sql
CREATE ROLE pgadmin_<member> LOGIN;
GRANT pg_read_all_data, pg_write_all_data TO pgadmin_<member>;
\password pgadmin_<member>
```

`\password` asks twice and sends only the hash to the server. The passwords go to the
Oracle Vault or to the owner's password manager.

Security meaning: in the `authentik` database even a read-only role reads password
hashes, tokens and sessions, and a read-write role can change them. Each member with
a role there is effectively an authentik admin.

## Adding a server in pgAdmin

Each member, once signed in: **Object**, **Register**, **Server**.

| Field                                 | Value                                                |
| ------------------------------------- | ---------------------------------------------------- |
| Host name                             | `<cluster>-rw.<namespace>.svc.cluster.local`         |
| Port                                  | `5432`                                               |
| Maintenance database                  | the database, for example `authentik`                |
| Username                              | the member's role, for example `pgadmin_<member>_ro` |
| SSL mode (tab **Parameters**)         | `verify-full`                                        |
| Root certificate (tab **Parameters**) | `/pgadmin-ca/<namespace>-<cluster>.crt`              |

For `authentik-db`: host `authentik-db-rw.authentik.svc.cluster.local`, root
certificate `/pgadmin-ca/authentik-authentik-db.crt`.

### Saved passwords

A member who ticks **Save password** stores it in pgAdmin's database on the PVC,
encrypted with a key that pgAdmin generates at each sign-in and keeps in the session
(`session['pass_enc_key']`), not with `SECRET_KEY`. That is pgAdmin 9.20's behaviour
with the webserver source and `MASTER_PASSWORD_REQUIRED` off
(`web/pgadmin/authenticate/webserver.py`, `web/pgadmin/utils/master_password.py`). A
saved password therefore works only within that pgAdmin session: after sign-out or
session expiry it no longer decrypts, and the member types it again. Server
definitions stay.

Open owner decision: `MASTER_PASSWORD_REQUIRED = True` makes saved passwords last
across sessions, at the price of a master password prompt in every session. Not
decided; the stack has it off.

## Adding a database

1. `stacks/pgadmin/main.tf`, `local.databases`: add `{ namespace = "<namespace>",
   cluster = "<cluster>" }`. The stack copies that cluster's `ca.crt` into
   `pgadmin-db-ca`; it appears at `/pgadmin-ca/<namespace>-<cluster>.crt`.
2. In the database's own stack, add an ingress rule for pgAdmin to its database
   policy, as in `authentik-db-ingress`: `namespaceSelector
   kubernetes.io/metadata.name=pgadmin` plus `podSelector
   app.kubernetes.io/name=pgadmin`, TCP 5432.
3. Make sure that namespace has `default-deny-ingress`.
4. Create the PostgreSQL roles per member in that database, as above.

A PostgreSQL that is not a CloudNativePG cluster in k3s (no `cnpg.io/cluster` label)
needs its own egress rule in `pgadmin-egress`.

## Adding a member

1. Add the user to the authentik group `pgadmin-users`. The first visit creates their
   pgAdmin account.
2. Create their PostgreSQL roles in each database they need
   ([PostgreSQL roles](#postgresql-roles)) and hand over the password.

Every member of `pgadmin-users` sees the same pgAdmin; what a member can do in a
database is set by their PostgreSQL role.

## Image updates

Dependabot does not update image pins in HCL. The owner checks for a new pgAdmin
release by hand, as for cloudflared: on a new release, resolve the digest of the
multi-arch index (not of the arm64 image), put tag and digest into
`local.pgadmin_image` in a pull request, and read the release notes for changes to
the webserver authentication settings. pgAdmin's CVE history is why the image is
pinned by digest and reachable only after authentik sign-in.

## Rotation

- **API token** (`ci-pgadmin-api`, 365 days): authentik rotates an expired API token
  by itself, so after 365 days the key in the Secret stops working and plans of
  `stacks/pgadmin` fail with 403. Copy the new key (or create a new token as in the
  runbook), then `just arm1-pgadmin-secrets` and paste it. Not yet performed.
- **Bootstrap password** (`PGADMIN_DEFAULT_PASSWORD`): not rotated. The entrypoint uses
  it only to set up an empty configuration database, and no login uses it. The script
  never replaces it: it reuses the Vault copy, and stops if the Secret on arm-1
  differs from it.
- **Owner email**: a new `TF_VAR_owner_email` gives a new Vault version and a new
  Secret on the next run; it changes nothing inside pgAdmin
  ([The default account](#the-default-account)).

## Rebuild

- arm-1 rebuilt: run `just arm1-pgadmin-secrets` with Enter at the prompt (Vault copy
  of the token) before the next plan of `stacks/pgadmin`. `restore-secrets` does not
  write these Secrets. The password is the Vault copy, so it stays the same.
- PVC or node lost: the accounts and server definitions are gone. Members sign in
  again (new empty accounts) and add their servers again.

## Stale database CA copy

`pgadmin-db-ca` is a copy, refreshed only when `stacks/pgadmin` is applied.
CloudNativePG renews its certificates by itself (its docs: 7 days before expiry,
within a 90-day validity). authentik mounts the CA Secret directly and follows a
renewal; pgAdmin does not.

- Symptom: connections from pgAdmin with `verify-full` fail with a certificate
  verification error, while authentik works.
- Cause: the operator renewed the database's CA, and the old CA in `pgadmin-db-ca` has
  expired or no longer signs the server certificate.
- Fix: a pull request that changes a file in `stacks/pgadmin` (a comment is enough),
  so Digger plans and applies the stack. The plan shows an in-place change of Secret
  `pgadmin-db-ca` and nothing else. After the apply, the pod sees the new file without
  a restart (Secret volumes are refreshed), or after a rollout at the latest.

Whether the CA itself, and not only the leaf certificates, is on the 90-day cycle is
not verified ([Not yet tested](#not-yet-tested)).

## Risks and limits

- The header is the weak point ([Header trust](#header-trust)). Accepted: forward auth
  is the chosen design.
- Any process on arm-1 can present any `X-authentik-email`: node traffic to pods
  passes every NetworkPolicy and comes from inside the trusted pod network. Accepted:
  host access is the boundary.
- `ca.key` of every listed database is in the encrypted state of `stacks/pgadmin`
  ([Secrets](#secrets)). Whoever holds the state and its passphrase could issue a
  database client certificate. The pipeline already has cluster admin, so the added
  exposure is the state at rest.
- The CA copy goes stale after a CloudNativePG renewal
  ([Stale database CA copy](#stale-database-ca-copy)).
- Saved database passwords last one pgAdmin session only
  ([Saved passwords](#saved-passwords)).
- No pgAdmin Administrator is reachable ([The default account](#the-default-account)).
- Global permissions of `pgadmin-iac`, the same accepted risk as `identity-iac`
  ([identity.md](identity.md#trust-level-of-the-ci-identity-token)): global
  `change_group` reaches every group, including "authentik Admins", so the token is
  effectively an authentik admin. `change_outpost` lets it attach or detach
  providers on any outpost. Tighten to object permissions on the created objects after
  the first apply. Not yet done.
- authentik may reset the embedded outpost on restart or upgrade: not verified
  ([The embedded outpost](#the-embedded-outpost)).
- `local-path` directory writable by uid 5050: not verified. Namespace `pgadmin`
  enforces `restricted`, so no root initContainer can fix it; if the pod cannot write
  `/var/lib/pgadmin`, the owner sets the directory's owner on the host.
- The PVC fills the boot disk: capped at 1Gi; watch `df -h /`.
- Durability is restart-only: no backup of the PVC.
- The path-only routes catch every request that reaches Traefik
  ([Traefik routes match on path only](#traefik-routes-match-on-path-only)).
- pgAdmin's egress reaches every CloudNativePG pod; each database's ingress policy is
  the gate.

## Out of scope

- Automatic mapping from an authentik identity to a PostgreSQL role.
- A read-only or read-write split by authentik group.
- Per-database access by authentik group.
- Backup of the pgAdmin PVC, and durability beyond pod restarts.
- PostgreSQL that is not a CloudNativePG cluster in k3s.
- One pgAdmin per database ([What it is](#what-it-is)).
- The outpost in `proxy` mode (no header trust, Traefik out of the path). It changes
  the provider `mode`, the Middleware and the sign-in checks; a separate decision.

## Not yet tested

Nothing has been applied, so none of this has run. Tested so far: `tofu validate` of
both stacks, the stub tests of `vm-env.sh pgadmin-secrets`, and, locally with podman
on amd64, that pgAdmin 9.20 starts as uid 5050 with every capability dropped and
answers `/misc/ping` on 8080 after about 40 s. The PostgreSQL roles were made by hand
on 2026-12-19, before pgAdmin existed.

Checks to perform, from the plan's acceptance criteria:

1. Before the plan: an existing `local-path` directory on arm-1
   (`stat -c '%a %u' /var/lib/rancher/k3s/storage/<pv>/`) shows that uid 5050 can
   write it.
2. The Digger plans are as in step 5 of the [Owner runbook](#owner-runbook), and show
   no hostname.
3. The pgAdmin pod (`app.kubernetes.io/name=pgadmin`) is `1/1 Running` with
   `RESTARTS 0`; PVC `pgadmin` is `Bound`; the Deployment has `strategy: Recreate`;
   namespace `pgadmin` has `pod-security.kubernetes.io/enforce=restricted`.
4. `curl -sI https://pgadmin.example.org/` returns `302` with a `Location` that
   contains `/outpost.goauthentik.io/start?rd=https`: the `rd` value starts with
   `https`, not `http`.
5. In a browser, a member of `pgadmin-users` signs in and sees the pgAdmin UI with an
   empty object tree. Manual, because sign-in needs a Turnstile challenge.
6. In a private window, a non-member signs in and never sees the pgAdmin UI. authentik
   shows `Request has been denied`, expected on the authentik hostname in the
   authorization flow; record the exact place on the first run.
7. From a pod in `default`, `curl` to `http://pgadmin.pgadmin.svc.cluster.local:8080`
   exits with code 28 (timeout). Assert the exit code, not the HTTP code: NXDOMAIN
   also prints `000`.

   ```sh
   k3s kubectl -n default run probe --rm -i --restart=Never --image=curlimages/curl -- \
     curl -s -m 5 --connect-timeout 5 http://pgadmin.pgadmin.svc.cluster.local:8080 ; echo "exit=$?"
   ```

8. Add a server for the `authentik` database with a member's role, `verify-full` and
   the root certificate as in [Adding a server](#adding-a-server-in-pgadmin); `SELECT
   1` succeeds. This also tests `verify-full` against CloudNativePG's server
   certificate.
9. Delete the pgAdmin pod, wait for the new one, sign in again: the server definition
   is still there. Tick **Save password** and open the server again within the same
   session without retyping the password. Then sign out, sign in again, and record
   what happens (expected: the password is asked again,
   [Saved passwords](#saved-passwords)).
10. Admin interface, **Applications**, **Outposts**: the embedded outpost lists
    `pgadmin` and is healthy. After an authentik pod restart it still lists it, a new
    Digger plan for `stacks/pgadmin` is empty, and there is exactly one embedded
    outpost (the provider updates it with a full PUT; whether that keeps authentik
    from creating a second embedded outpost on restart is not verified).

Also not yet known:

- Whether the first plan reads data source `authentik_outpost.embedded` in time for
  the `import` block (the provider configuration itself depends on Kubernetes data
  sources). Watch the first Digger plan.
- How the CloudNativePG CA renewal behaves: whether the CA itself is renewed every 90
  days, and when `verify-full` from pgAdmin starts to fail with the old copy
  ([Stale database CA copy](#stale-database-ca-copy)).
- That node traffic to the pgAdmin pod comes from an address inside `10.42.0.0/16`
  ([Header trust](#header-trust)).
- The Traefik CRD field names against the cluster's CRD schema (they match
  authentik's and Traefik's docs), and the rotation steps above.
