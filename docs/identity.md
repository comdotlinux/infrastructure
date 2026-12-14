# Identity: Google sign-in and an OIDC demo application

Milestone 2, step 6. **Status: in progress, nothing of it has run.** Built here and
tested with stubs only: the laptop part (the demo hostname in `bootstrap/arm-1` and
`vm-env.sh identity-secrets`). Planned for a later pull request: `stacks/identity`
(the Google source, the footer link, the OAuth2 provider, the application, the group
and binding, the demo Deployment).

## What step 6 builds

- A Google source in authentik (slug `google`): an existing authentik user who has
  linked a Google account signs in with it. No enrollment flow and
  `user_matching_mode = "identifier"`: an unknown Google account gets no user.
- Google's 2-Step Verification is trusted: no authentik MFA stage after a Google
  login. Google is linked to a new non-admin authentik user only; `akadmin` keeps
  password and TOTP and never signs in with Google.
- A footer link on every flow page, "Connection check: post-quantum key exchange", to
  `/cdn-cgi/trace` ([authentik.md](authentik.md#post-quantum)).
- The OIDC demo application `ghcr.io/beryju/oidc-test-client:2.7.1` in namespace
  `oidc-demo` (Service port 9009), an OAuth2 provider and application in authentik,
  open to the group `oidc-demo-users` only.
- The demo hostname: one more route in the existing `authentik` tunnel, to
  `http://oidc-demo.oidc-demo.svc.cluster.local:9009`, and its proxied DNS record
  (`bootstrap/arm-1/authentik.tf`). No new tunnel, no new tunnel token.
- `stacks/identity` talks to the authentik API with the token of the service account
  `ci-identity`, whose role `identity-iac` holds the global permissions below. It is
  not a superuser, but [the token is effectively an authentik admin](#trust-level-of-the-ci-identity-token).

## Order

1. [Google Cloud console](#google-cloud-console): the OAuth client.
2. [authentik](#authentik-role-service-account-and-api-token): role, service account,
   API token.
3. Laptop: add `export TF_VAR_oidc_demo_hostname=oidc-demo.example.org` (the real
   hostname, same zone as the authentik hostname) to `~/.config/infrastructure/arm-1.vars`,
   then:

   ```sh
   ~/.local/bin/oci session authenticate     # profile DEFAULT; lasts about an hour
   just arm1-identity-secrets                # asks for three values, none shown
   just arm1-check                           # 14 "match" lines and the akadmin line
   just arm1 plan -out=identity.tfplan       # expected: 1 to add, 1 to change, 0 to destroy
   just arm1 apply identity.tfplan
   ```

   The plan adds `cloudflare_dns_record.oidc_demo` and changes
   `cloudflare_zero_trust_tunnel_cloudflared_config.authentik` in place (one more
   ingress rule before the 404). Any other change, any "destroy" or "must be
   replaced" is a stop. Until `stacks/identity` runs, the demo hostname answers with a
   Cloudflare 502: nothing listens behind the route yet.
4. Later pull request: `stacks/identity` through Digger. Then the owner adds the
   non-admin user to `oidc-demo-users` and links Google in that user's settings.

## Google Cloud console

No billing account is needed: OAuth clients and the consent screen are free.

1. <https://console.cloud.google.com/>: create a project, for example
   `authentik-sign-in`. Do not link a billing account.
2. **Google Auth Platform** (formerly "OAuth consent screen"), **Get started**:
   - App name, for example `authentik`; user support email and developer contact:
     the owner's address.
   - **Audience**: user type **External**. Publishing status stays **Testing**; never
     press "Publish app". **Test users**: add only the owner's Google account. Any
     other Google account is refused by Google before authentik sees it.
   - **Data access**: add only the scopes `openid`, `.../auth/userinfo.email` and
     `.../auth/userinfo.profile`. They are non-sensitive, so the app needs no
     verification by Google.
3. **Clients**, **Create client**: application type **Web application**, name for
   example `authentik`. **Authorized redirect URIs**: exactly
   `https://auth.example.org/source/oauth/callback/google/`, with the real authentik
   hostname (the path is authentik's `source/oauth/callback/<slug>/`, slug `google`).
   No JavaScript origins.
4. Copy the client ID and the client secret. The console may show the secret only at
   creation: keep the dialog open, or download the JSON to a file outside the
   repository, until step 3 of [Order](#order) has stored both in the Vault.

## authentik: role, service account and API token

As `akadmin` in the admin interface (password and TOTP).

1. **Directory**, **Roles**, **Create**: name `identity-iac`.
2. Open the role, **Assigned global permissions**, **Assign permission**, and add
   exactly these (the codename is `<app label>.<codename>`, as the UI shows it):

   | Permission                                                   | For                                                  |
   | ------------------------------------------------------------ | ---------------------------------------------------- |
   | `authentik_sources_oauth.add_oauthsource`                    | the Google source                                    |
   | `authentik_sources_oauth.change_oauthsource`                 | the Google source                                    |
   | `authentik_sources_oauth.delete_oauthsource`                 | the Google source                                    |
   | `authentik_sources_oauth.view_oauthsource`                   | the Google source                                    |
   | `authentik_providers_oauth2.add_oauth2provider`              | the demo provider                                    |
   | `authentik_providers_oauth2.change_oauth2provider`           | the demo provider                                    |
   | `authentik_providers_oauth2.delete_oauth2provider`           | the demo provider                                    |
   | `authentik_providers_oauth2.view_oauth2provider`             | the demo provider                                    |
   | `authentik_providers_oauth2.view_scopemapping`               | the `openid`, `email`, `profile` scope mappings      |
   | `authentik_core.add_application`                             | the demo application                                 |
   | `authentik_core.change_application`                          | the demo application                                 |
   | `authentik_core.delete_application`                          | the demo application                                 |
   | `authentik_core.view_application`                            | the demo application                                 |
   | `authentik_core.add_group`                                   | `oidc-demo-users`                                    |
   | `authentik_core.change_group`                                | `oidc-demo-users`                                    |
   | `authentik_core.delete_group`                                | `oidc-demo-users`                                    |
   | `authentik_core.view_group`                                  | `oidc-demo-users`                                    |
   | `authentik_policies.add_policybinding`                       | the group's binding to the application               |
   | `authentik_policies.change_policybinding`                    | the group's binding to the application               |
   | `authentik_policies.delete_policybinding`                    | the group's binding to the application               |
   | `authentik_policies.view_policybinding`                      | the group's binding to the application               |
   | `authentik_flows.view_flow`                                  | flow look-ups by slug (authorization, invalidation)  |
   | `authentik_stages_identification.view_identificationstage`   | the imported `default-authentication-identification` |
   | `authentik_stages_identification.change_identificationstage` | adding the Google source to it                       |
   | `authentik_crypto.view_certificatekeypair`                   | the signing key look-up                              |
   | `authentik_rbac.view_system_settings`                        | the footer link                                      |
   | `authentik_rbac.edit_system_settings`                        | the footer link                                      |

   These permissions are global and are not a least-privilege set: see
   [Trust level of the `ci-identity` token](#trust-level-of-the-ci-identity-token).
   Not granted: `delete_identificationstage` (a destroy of the imported stage fails
   instead of deleting authentik's default login stage), any `add_flow`, `change_flow`
   or stage `add_` permission (no MFA flow: Google 2-Step is trusted),
   `authentik_crypto.view_certificatekeypair_key` and
   `view_certificatekeypair_certificate` (`stacks/identity` must look the key up
   with `fetch_key = false` and `fetch_certificate = false`), any user, role or token
   permission, and "Can access admin interface". A missing permission shows as HTTP
   403 in the plan; add that one permission, never superuser.

   `authentik_rbac.edit_system_settings` covers every system setting of authentik
   (`authentik/admin/api/settings.py`), not only the footer links: also `base_url`,
   `flags` and impersonation, and the default token duration. PR B must check whether
   the provider's system-settings resource sends a full PUT that would reset the
   settings it does not manage; if it does, it must manage them all or use another
   route for the footer link.
3. **Directory**, **Users**, **Create Service account**: username `ci-identity`,
   **Create group** off. authentik shows a generated app password once: it is not
   needed; delete it afterwards under **Directory**, **Tokens and App passwords**
   (intent "App password", user `ci-identity`).
4. Open the user `ci-identity`, tab **Roles**, **Add to existing role**:
   `identity-iac`.
5. **Directory**, **Tokens and App passwords**, **Create**: identifier
   `ci-identity-api`, user `ci-identity`, intent **API**, expiring on, **Expires on**
   365 days from today. Copy the key (the copy action in the token list). It goes into
   `just arm1-identity-secrets` and nowhere else.

## Trust level of the `ci-identity` token

The token is effectively an authentik admin. It is not a least-privilege credential,
and this document does not claim it is:

- Global `add_oauthsource` and `change_oauthsource` plus `change_identificationstage`
  let a holder add an OAuth source that points at their own identity provider, with
  email or username linking, put it on the login page, and sign in as any user,
  including `akadmin`. Google logins skip authentik MFA, so no second factor stops it.
- Global `change_group` and `delete_group` can remove `akadmin` from the group
  "authentik Admins" or delete that group.
- Global `change_application` and `change_oauth2provider` reach every application and
  provider created later, not only the demo.
- `edit_system_settings` covers every system setting (see above).

The token sits in Secret `authentik/authentik-ci-token`. Every Digger job that holds
the cluster-admin kubeconfig can read it. That kubeconfig already reaches authentik's
database and its secret key, so the token gives no reach beyond cluster admin: the
trust level is the same. Keep the 365-day expiry.

### Tightening after the first apply

Once `stacks/identity` has created its objects, replace the global `add_*`, `change_*`
and `delete_*` permissions of `identity-iac` with object permissions on exactly the
created objects: the `google` source, the `oidc-demo` provider and application, the
group `oidc-demo-users`, the policy binding, and the default identification stage.
Keep only the global `view_*` permissions that the plan needs. Planned as a
follow-up in PR B. Not yet done.

## Demo namespace

Namespace `oidc-demo` enforces Pod Security `restricted` (see [Secrets](#secrets)).
The demo Deployment of PR B must run as non-root, set the seccomp profile
`RuntimeDefault`, drop `ALL` capabilities and forbid privilege escalation, or the pods
are refused. `stacks/identity` must not declare the namespace: `identity-secrets` on
the laptop creates it. If the stack has to own it, it must import it first.

## Secrets

`vm-env.sh identity-secrets` (recipe `just arm1-identity-secrets`) works like
`authentik-secrets` ([bootstrap.md](bootstrap.md#secrets-for-authentik)): Vault copy
first, with the owner's OCI CLI session, then the Secret on arm-1 over the owner's SSH
session, values only on stdin. It asks for the three typed values at prompts that do
not echo; each value is trimmed of leading and trailing whitespace, and the Google
client ID must end in `.apps.googleusercontent.com` (otherwise the run stops before it
writes anything; the value is not shown). Pressing Enter keeps the Vault copy, so a
later run can change one value alone, and a run with three times Enter rewrites the
Secrets from the Vault after a rebuild (covered by `vm-env.test.sh`). It creates namespace `oidc-demo` with Pod Security `restricted` enforced.
Before writing anything it compares the kept value on arm-1 with its Vault copy and
stops if they differ. It restarts nothing.

| Secret                         | Key                  | Vault secret name                   | Source                                     | On each run           |
| ------------------------------ | -------------------- | ----------------------------------- | ------------------------------------------ | --------------------- |
| `authentik/authentik-google`   | `client_id`          | `authentik-google-client-id`        | typed, Google console                      | replaced; Enter keeps |
| `authentik/authentik-google`   | `client_secret`      | `authentik-google-client-secret`    | typed, Google console                      | replaced; Enter keeps |
| `authentik/authentik-ci-token` | `token`              | `authentik-ci-api-token`            | typed, authentik token of `ci-identity`    | replaced; Enter keeps |
| `oidc-demo/oidc-demo`          | `OIDC_CLIENT_SECRET` | `authentik-oidc-demo-client-secret` | `openssl rand -base64 32` on the laptop    | kept                  |
| `oidc-demo/oidc-demo`          | `OIDC_ROOT_URL`      | `authentik-oidc-demo-root-url`      | `https://` and `TF_VAR_oidc_demo_hostname` | replaced              |

The Vault names start with `authentik-`, so the CI user cannot read them
([secrets-and-rotation.md](secrets-and-rotation.md#who-may-read-and-write)). The keys
of `oidc-demo` are the demo's environment variable names. `stacks/identity` will read
these Secrets with `kubernetes_secret_v1` data sources: no new GitHub secret, and the
values stay sensitive in the plan. Every Digger job with the cluster-admin
kubeconfig can read them, as for the other Secrets of namespace `authentik`. The
step adds five Vault secrets, 15 of the 150 free ones.

`vm-env.sh check` compares these five with their Vault copies too. Before the first
`identity-secrets` run it prints `not yet made (identity-secrets)` for each, which is
not an error.

### Rotation

- **API token**: authentik rotates an expired API token by itself (a new key), so
  after 365 days the old key in the Secret stops working and plans of
  `stacks/identity` fail with 403. Copy the new key (or create a new token as above),
  then `just arm1-identity-secrets`: Enter, Enter, the key. Not yet performed.
- **Google client secret**: add a second secret to the client in the Google console,
  `just arm1-identity-secrets` (Enter, the new secret, Enter), apply
  `stacks/identity`, then disable and delete the old secret in the console. Not yet
  performed.
- **Demo client secret**: never rotated by the script. If it leaked: a new Vault
  version, delete the Secret `oidc-demo/oidc-demo` on arm-1, run
  `identity-secrets` again, apply `stacks/identity`, restart the demo Deployment.

## Not yet tested

Everything above: the plan and apply of `bootstrap/arm-1`, `identity-secrets` and
`check` against arm-1 and the Vault (only the stubs of `vm-env.test.sh`), the
permission list (codenames read from authentik 2026.11.0 source, `apps.py` labels,
model names and `authentik/admin/api/settings.py`; not yet exercised by a plan), and
the Google console steps.
