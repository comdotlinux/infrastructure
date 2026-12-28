# Identity: Google sign-in and an OIDC demo application

Milestone 2, step 6. **Status: in progress, nothing of it has run.** Built here and
tested with stubs only: the laptop part (the demo hostname in `bootstrap/arm-1` and
`vm-env.sh identity-secrets`). Built, passes `tofu validate`, not yet planned or
applied: [`stacks/identity`](#stacksidentity) (the Google source, the footer link, the
OAuth2 provider, the application, the group and binding, the demo Deployment, the
buttons-only login page and `akadmin`'s `admin-login` flow).

## What step 6 builds

- A Google source in authentik (slug `google`): an existing authentik user who has
  linked a Google account signs in with it. No enrollment flow and
  `user_matching_mode = "identifier"`: an unknown Google account gets no user.
- Google's 2-Step Verification is trusted: no authentik MFA stage after a Google
  login. Google is linked to a new non-admin authentik user only; `akadmin` keeps
  password and TOTP and never signs in with Google.
- GitHub and Apple sources (slugs `github`, `apple`) under the same rules, added
  later: see [GitHub and Apple sources](#github-and-apple-sources).
- The login page shows only the Apple, GitHub and Google buttons, large and labelled;
  no username or password form. `akadmin` signs in with password and TOTP on its own
  flow, `/if/flow/admin-login/`: see
  [Buttons-only login page and admin login](#buttons-only-login-page-and-admin-login).
- Cloudflare Turnstile before the login buttons and before the `admin-login` form,
  planned: see [Turnstile before login](#turnstile-before-login).
- A footer link on every flow page, "Post-quantum check: connection key exchange", to
  `/cdn-cgi/trace` ([authentik.md](authentik.md#post-quantum)), shown as a ribbon
  across the top-right corner by the default brand's custom CSS
  ([Default brand](#default-brand-login-look-and-corner-ribbon)).
- The same custom CSS gives every flow page a calm look: a plain colour backdrop
  instead of the forest photo, a frosted card without the authentik logo, and large
  rounded buttons. The login card's heading is "Welcome", the flow's title
  ([The login flow's title](#the-login-flows-title)). Light or dark follows the user's theme setting in authentik, else
  the browser's colour scheme.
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
4. Pull request of `stacks/identity` through Digger
   ([expected plan](#expected-plan)). Then the owner creates the non-admin user in
   the admin interface, adds it to `oidc-demo-users`, signs in as that user and links
   Google under **Settings**, **Connected services**.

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
   | `authentik_sources_oauth.add_oauthsource`                    | the Google, GitHub and Apple sources                 |
   | `authentik_sources_oauth.change_oauthsource`                 | the Google, GitHub and Apple sources                 |
   | `authentik_sources_oauth.delete_oauthsource`                 | the Google, GitHub and Apple sources                 |
   | `authentik_sources_oauth.view_oauthsource`                   | the Google, GitHub and Apple sources                 |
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
   | `authentik_flows.view_flow`                                  | flow look-ups by slug; the default login flow import |
   | `authentik_flows.view_stage`                                 | the stage look-up by name for the import             |
   | `authentik_stages_identification.view_identificationstage`   | the imported `default-authentication-identification` |
   | `authentik_stages_identification.change_identificationstage` | adding the sources to it                             |
   | `authentik_crypto.view_certificatekeypair`                   | the signing key look-up                              |
   | `authentik_rbac.view_system_settings`                        | the footer link                                      |
   | `authentik_rbac.edit_system_settings`                        | the footer link                                      |
   | `authentik_brands.view_brand`                                | the default brand look-up and import                 |
   | `authentik_brands.change_brand`                              | the brand's custom CSS (the corner ribbon)           |
   | `authentik_flows.add_flow`                                   | the `admin-login` flow                               |
   | `authentik_flows.change_flow`                                | `admin-login`; the default login flow's title        |
   | `authentik_flows.delete_flow`                                | the `admin-login` flow (rollback)                    |
   | `authentik_flows.add_flowstagebinding`                       | the three bindings of `admin-login`                  |
   | `authentik_flows.change_flowstagebinding`                    | the three bindings of `admin-login`                  |
   | `authentik_flows.delete_flowstagebinding`                    | the three bindings of `admin-login` (rollback)       |
   | `authentik_flows.view_flowstagebinding`                      | the three bindings of `admin-login`                  |
   | `authentik_stages_identification.add_identificationstage`    | `admin-login-identification`                         |
   | `authentik_stages_identification.delete_identificationstage` | `admin-login-identification` (rollback)              |
   | `authentik_stages_captcha.add_captchastage`                  | the Turnstile captcha stage `turnstile`              |
   | `authentik_stages_captcha.change_captchastage`               | `turnstile` (keys, URLs)                             |
   | `authentik_stages_captcha.view_captchastage`                 | `turnstile` (read back after each apply and plan)    |
   | `authentik_stages_captcha.delete_captchastage`               | `turnstile` (rollback)                               |

   These permissions are global and are not a least-privilege set: see
   [Trust level of the `ci-identity` token](#trust-level-of-the-ci-identity-token).
   Not granted: any stage `add_` permission other than the identification and
   captcha stages',
   `authentik_crypto.view_certificatekeypair_key` and
   `view_certificatekeypair_certificate` (`stacks/identity` must look the key up
   with `fetch_key = false` and `fetch_certificate = false`), any user, role or token
   permission, and "Can access admin interface". A missing permission shows as HTTP
   403 in the plan; add that one permission, never superuser.

   `authentik_flows.view_stage` was added with `stacks/identity`: the provider's
   `authentik_stage` data source lists all stages (`/stages/all/`), which needs the
   view permission on the base model. If the role was created before, add it.

   `authentik_brands.view_brand` and `change_brand` were added with the corner
   ribbon ([Default brand](#default-brand-login-look-and-corner-ribbon)). If the role was
   created before, add both before that plan. `change_brand` reaches every brand
   attribute: title, logo, flows and the custom CSS of every brand. Not granted:
   `delete_brand`.

   The nine `authentik_flows` and `authentik_stages_identification` rows from
   `add_flow` down were added with the buttons-only login page
   ([Buttons-only login page and admin login](#buttons-only-login-page-and-admin-login)).
   If the role was created before, add them before that plan: a missing `add_` or
   `change_` permission does not fail the plan, only the apply. With
   `delete_identificationstage` granted, only `prevent_destroy` keeps a destroy plan
   away from authentik's default login stage.

   The four `authentik_stages_captcha` rows were added with
   [Turnstile before login](#turnstile-before-login): add them before that plan. The
   two new bindings use the `*_flowstagebinding` permissions above. The codenames
   are the app label `authentik_stages_captcha` (`authentik/stages/captcha/apps.py`)
   and Django's defaults for the model `CaptchaStage`; the provider calls
   `/stages/captcha/` to create, read, update and delete
   (`pkg/provider/resource_stage_captcha.go`).

   `authentik_rbac.edit_system_settings` covers every system setting of authentik
   (`authentik/admin/api/settings.py`), not only the footer links: also `base_url`,
   `flags` and impersonation, and the default token duration. The provider's
   `authentik_system_settings` sends them all in one PUT; see
   [System settings](#system-settings) for how `stacks/identity` keeps them.
3. **Directory**, **Users**, **Create Service account**: username `ci-identity`,
   **Create group** off. authentik shows a generated app password once: it is not
   needed; delete it afterwards under **Directory**, **Tokens and App passwords**
   (intent "App password", user `ci-identity`).
4. Open the user `ci-identity`, tab **Roles**, **Add to existing role**:
   `identity-iac`.
5. **Directory**, **Tokens and App passwords**, **Create**: identifier
   `ci-identity-api`, user `ci-identity`, intent **API**, expiring on. For the 365
   days, follow [Token lifetime](#token-lifetime): authentik ignores **Expires on**
   for API tokens. Copy the key (the copy action in the token list). It goes into
   `just arm1-identity-secrets` and nowhere else.

### Token lifetime

authentik 2026.11 sets the expiry of an API token to now plus the system setting
**Default token duration** every time the token is saved (`authentik/core/api/tokens.py`,
`validate`), whatever **Expires on** says. `stacks/identity` keeps that setting at
`days=1`, so a token made the plain way stops working after a day (seen on 2026-12-28
with `ci-pgadmin-api`: plans failed with 403). For a token of 365 days:

1. **System**, **Settings**: **Default token duration** `days=365`.
2. Create the token, or edit it and save without a change. Check the expiry in the list.
3. Set **Default token duration** back to `days=1`. The token keeps its expiry; until
   then the plan of `stacks/identity` shows a change.

## Trust level of the `ci-identity` token

The token is effectively an authentik admin. It is not a least-privilege credential,
and this document does not claim it is:

- Global `add_oauthsource` and `change_oauthsource` plus `change_identificationstage`
  let a holder add an OAuth source that points at their own identity provider, with
  email or username linking, put it on the login page, and sign in as any user,
  including `akadmin`. Source logins skip authentik MFA, so no second factor stops it.
- Global `change_group` and `delete_group` can remove `akadmin` from the group
  "authentik Admins" or delete that group.
- Global `change_application` and `change_oauth2provider` reach every application and
  provider created later, not only the demo.
- `edit_system_settings` covers every system setting (see above).
- Global `change_brand` can repoint the authentication or recovery flow of every
  brand, or set custom CSS that defaces the login page or turns it into a phishing
  page. Safe mode (recovery) sessions get no brand CSS.
- Global `change_flow`, `delete_flow` and the `*_flowstagebinding` permissions reach
  every flow, not only `admin-login`: a holder can unbind the MFA validation from
  `admin-login` or from any other flow, or rebind stages, and so drop `akadmin`'s
  second factor. Global `change_identificationstage` and
  `delete_identificationstage` can put the password field back on the login page or
  delete any identification stage.
- Global `add_captchastage` and `change_captchastage` let a holder point the
  captcha stage's `js_url` at their own script, which then runs in the login page of
  every flow that binds it and can read what users type, the `admin-login` password
  included (authentik's security hardening docs name this risk). Global
  `delete_captchastage` and the binding permissions can remove the check.
- Global `add_flow`, `add_flowstagebinding` and `add_identificationstage` let a holder
  build a flow from an identification stage without a password plus the login stage,
  and sign in as any user, `akadmin` included, with no password and no MFA. These
  grants should move to object permissions in the tightening step soon after the
  apply.

The token sits in Secret `authentik/authentik-ci-token`. Every Digger job that holds
the cluster-admin kubeconfig can read it. That kubeconfig already reaches authentik's
database and its secret key, so the token gives no reach beyond cluster admin: the
trust level is the same. Keep the 365-day expiry.

### Tightening after the first apply

Once `stacks/identity` has created its objects, replace the global `add_*`, `change_*`
and `delete_*` permissions of `identity-iac` with object permissions on exactly the
created objects: the `google`, `github` and `apple` sources, the `oidc-demo` provider and application, the
group `oidc-demo-users`, the policy binding, the default identification stage, and the
`admin-login` flow, its identification stage and its three bindings. Do the global
`add_flow`, `add_flowstagebinding` and `add_identificationstage` first: they allow a
password-less, MFA-less sign-in as any user (see the trust level above).
Keep only the global `view_*` permissions that the plan needs. A follow-up after the
first apply of `stacks/identity`. Not yet done.

## Demo namespace

Namespace `oidc-demo` enforces Pod Security `restricted` (see [Secrets](#secrets)).
The demo Deployment runs as non-root, sets the seccomp profile `RuntimeDefault`,
drops `ALL` capabilities and forbids privilege escalation, or the pods would be
refused. `stacks/identity` must not declare the namespace: `identity-secrets` on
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

## stacks/identity

Pipeline project `identity` (`depends_on: [authentik]`). Providers: `goauthentik/authentik`
2026.11.0 and `hashicorp/kubernetes` 3.6.0; backend, state and plan encryption as in
the other stacks. The Digger job opens the k3s API with `scripts/arm1-kube.sh`, as
for `stacks/authentik`. No variables besides the state passphrase and no outputs.

### Where the values come from

| Value                                    | Read from                                                |
| ---------------------------------------- | -------------------------------------------------------- |
| authentik URL (provider `url`)           | `authentik/authentik-env`, key `AUTHENTIK_WEB__BASE_URL` |
| API token (provider `token`)             | `authentik/authentik-ci-token`, key `token`              |
| Google client ID and secret              | `authentik/authentik-google`                             |
| GitHub client ID and secret              | `authentik/authentik-github`                             |
| Apple Services ID, Team ID, Key ID, key  | `authentik/authentik-apple`                              |
| Turnstile site key and secret            | `authentik/authentik-turnstile`                          |
| Demo client secret, demo URL             | `oidc-demo/oidc-demo`                                    |
| Issuer URL of the demo (`OIDC_PROVIDER`) | Secret `oidc-demo/oidc-demo-provider`, made by the stack |

All are `kubernetes_secret_v1` data sources, whose `data` is sensitive, so every
value derived from them (the redirect URI, the issuer URL) shows as
`(sensitive value)` in the plan. The issuer URL holds the authentik hostname; it goes
into a Secret that the stack makes, not into the Deployment manifest.

The provider reaches authentik on its public hostname, through Cloudflare and the
`authentik` tunnel, from the GitHub runner. Nothing in this repository puts Access, a
WAF rule or a rate limit in front of that hostname (`bootstrap/arm-1/authentik.tf`
has none). Zone settings made in the Cloudflare dashboard are not in code: if Bot
Fight Mode or a high security level is on, Cloudflare may answer API calls from
runner addresses with a challenge, and the plan fails with an HTTP 403 that is not
authentik's. Then turn that off for the hostname, or add a skip rule for `/api/v3/`.
Not yet seen either way.

### What it creates

- `authentik_source_oauth.google`: slug `google`, type `google`, no enrollment flow,
  `user_matching_mode = "identifier"`, authentication flow
  `default-source-authentication`. An unknown Google account gets no user.
- `authentik_source_oauth.github` and `.apple`: see
  [GitHub and Apple sources](#github-and-apple-sources).
- `authentik_stage_identification.default`: **imported**, authentik's
  `default-authentication-identification`, with the Google, GitHub and Apple sources
  in `sources`, `user_fields = []`, `show_source_labels = true` and
  `pretend_user_exists = false`: the login page shows the three buttons only (see
  [Buttons-only login page and admin login](#buttons-only-login-page-and-admin-login)).
  Every other attribute is written as the live value (the model defaults of
  2026.11.0). The blueprint "Default - Authentication flow" sets `user_fields` alone:
  a blueprint re-apply keeps `sources` but puts the username field back; check the
  login page after an authentik upgrade, and run a plan, which shows the drift.
  `prevent_destroy` is on. The stack changes it only after the `admin-login` flow
  and its bindings exist (`depends_on`).
- `authentik_flow.admin_login` (slug `admin-login`), `authentik_stage_identification.admin_login`
  (`admin-login-identification`) and three `authentik_flow_stage_binding`s:
  `akadmin`'s password and TOTP login. `prevent_destroy` on the flow. The password,
  MFA validation and login stages are authentik's defaults, read with
  `authentik_stage` data sources and not changed.
- `authentik_system_settings.this`: **imported**, see
  [System settings](#system-settings).
- `authentik_flow.default_authentication`: **imported**, authentik's login flow
  (`default-authentication-flow`), with `title = "Welcome"`; see
  [The login flow's title](#the-login-flows-title). `prevent_destroy` is on.
- `authentik_brand.default`: **imported**, authentik's default brand
  (`authentik-default`), with custom CSS from `stacks/identity/brand.css`; see
  [Default brand](#default-brand-login-look-and-corner-ribbon). `prevent_destroy` is on, and the
  role has no delete permission.
- `authentik_provider_oauth2.oidc_demo`: client ID `oidc-demo`, confidential, client
  secret from the Secret, explicit consent flow, invalidation flow
  `default-provider-invalidation-flow`, signing key "authentik Self-signed
  Certificate" (looked up with `fetch_key = false` and `fetch_certificate = false`),
  scope mappings `openid`, `email`, `profile`, one strict redirect URI:
  `OIDC_ROOT_URL` + `/auth/callback` (the callback path of the test client,
  `pkg/client.go`).
- `authentik_application.oidc_demo` (slug `oidc-demo`), `authentik_group.oidc_demo_users`
  (`oidc-demo-users`) and `authentik_policy_binding.oidc_demo_users`: with a binding,
  only members of the group may use the application. Members are added in the admin
  interface; the stack does not set `users`, so it keeps the membership it reads.
- In namespace `oidc-demo`: Secret `oidc-demo-provider`, Deployment and ClusterIP
  Service `oidc-demo` (port 9009), and three NetworkPolicies:
  `default-deny-ingress`; `oidc-demo-from-cloudflared` (TCP 9009 only from pods
  `app.kubernetes.io/name=cloudflared` in namespace `authentik`); `oidc-demo-egress`
  (DNS to kube-dns, anything else except `169.254.0.0/16`, as `authentik-egress`:
  the issuer and token endpoints are on authentik's public hostname). The cloudflared
  pods have no egress policy (`authentik-egress` selects
  `app.kubernetes.io/name=authentik` only), so they reach port 9009.

### Demo workload

`ghcr.io/beryju/oidc-test-client:2.7.1`, pinned by its multi-arch index digest
(`sha256:285e4749...d7ac43`; linux/amd64, arm64, arm/v6, arm/v7). The image sets no
user, so it would run as root; its only file is a static binary (mode 755) and it
writes nothing (sessions are cookies). The pod runs as 65532:65532 with
`runAsNonRoot`, read-only root filesystem, no capabilities, no privilege escalation,
seccomp `RuntimeDefault` and no service account token; requests 10m CPU and 16 Mi,
limit 64 Mi. Environment: `OIDC_CLIENT_ID=oidc-demo`, `OIDC_CLIENT_SECRET` and
`OIDC_ROOT_URL` from Secret `oidc-demo`, `OIDC_PROVIDER` (issuer
`<authentik URL>/application/o/oidc-demo/`, with the trailing slash go-oidc compares)
from `oidc-demo-provider`, `OIDC_SCOPES=openid,profile,email` and
`OIDC_DO_REFRESH=false` (no `offline_access` mapping, so no refresh token). The
client fetches the issuer's discovery document at start and exits if it cannot; the
pod restarts until authentik answers.

The test client shows the ID token claims, userinfo and the token introspection in
the page after login, and it logs requests. It is a single-user demo for the owner:
do not add other users to `oidc-demo-users`.

### System settings

The provider's `authentik_system_settings` sends every setting in one PUT, and its
defaults differ from authentik's in two places: `default_token_duration`
(`minutes=30` against `days=1`) and the flag `core_default_app_access` (`false`
against `true`). So the stack sets every setting to authentik 2026.11.0's default
and imports the settings object: the plan compares with the live values. `base_url`
is not set; the provider sends back the value it read. `impersonation_require_reason`
is not part of the provider's PUT and keeps its value.

The footer link is "Post-quantum check: connection key exchange" with the relative
href `/cdn-cgi/trace`: the API stores the list as given (`JSONField`, no URL check;
the "web and email addresses" limit is the admin form's) and the flow page renders
the href unchanged, so the link stays on the authentik hostname, where Cloudflare
answers it. No hostname in the code.

### Default brand: login look and corner ribbon

Every flow page (the login page, `admin-login`, consent and error pages) gets its
look from the default brand's custom CSS, CSS only, no images and no web fonts:

- The forest photo is replaced by one plain colour, no gradient and no pattern:
  pale (`#eef3f9`) in the light theme, navy (`#111a2e`) in the dark theme.
- The card is 25rem wide with 2rem padding, rounded and frosted (translucent with a
  blur), without the authentik logo; "Powered by authentik" stays in the footer.
- The Apple, GitHub and Google buttons: full width, 3.25rem high, rounded, bold
  labels; white with dark text in the light theme, dark slate with light text in the
  dark theme. Hover lifts the button and darkens its border; keyboard focus shows a
  3px ring (`#0369a1` light, `#7dd3fc` dark). authentik itself swaps the Apple and
  GitHub icons for white ones in the dark theme.
- The language picker and footer text are dark slate on the light backdrop and light
  on the dark one, without authentik's drop-shadow.

Theme: authentik resolves the user's theme setting, else `prefers-color-scheme`,
into `data-theme="light"` or `"dark"` on the `html` element. The CSS keys on
`html[data-theme="dark"]` in the document. The button colours sit in custom
properties on the card (`ak-flow-executor::part(main)`); they inherit into the
identification stage's shadow root, where the button rules read them.

How the CSS reaches the page (authentik 2026.11.0, checked on the live page):

- `flow.css` paints the flow background on `body::before`, in a cascade layer, and
  only above 36.25rem width. The unlayered `body:has(ak-flow-executor)::before` rule
  wins at every width.
- Below 36.25rem width or 27.5rem height, `.pf-c-login::before` paints a page colour with `!important`; the
  CSS sets its variable `--ak-c-login--BackgroundColorOverlay` to `transparent`
  through `ak-flow-executor::part(login)`.
- The logo is the part `branding` of `ak-flow-executor`, hidden with
  `display: none`. The admin and user interfaces do not render `ak-flow-executor`, so
  their logos stay.
- The language picker takes its colour from
  `--ak-c-flow-executor__locale-select--Color` and its drop-shadow from
  `--ak-global--BackgroundContrastFilter`, both set on `::part(locale-select)`.
- The login buttons' side padding is the variable
  `--ak-c-login-sources-padding-inline`; the card footer's negative bottom margin
  is offset by the fieldset's bottom margin.
- Scope: the user interface renders `ak-flow-card` too (Settings, Details tab), so no
  rule names it. The card's padding (`--pf-c-login__main-header--Padding*`,
  `--pf-c-login__main-body--Padding*`, declared on `.pf-c-login`) and the title's
  alignment and weight (`--brand-title-align`, `--brand-title-weight`) are custom
  properties set on `ak-flow-executor::part(main)`. They inherit into the nested
  shadow roots of flow pages only; elsewhere the title rule falls back to
  authentik's own values.

These part names, variables and `body::before` are authentik internals: check the
login page in both themes after every authentik upgrade. Without `backdrop-filter`
the card is plain translucent.

### The login flow's title

The heading on the login card is the title of `default-authentication-flow`.
`stacks/identity` imports the flow (`authentik_flow.default_authentication`) and sets
`title = "Welcome"` instead of authentik's "Welcome to authentik!". The provider
sends the flow in one PUT, so every other attribute keeps its live value:

- `name`, `slug`, `designation`, `authentication`: from the `authentik_flow` data
  source.
- `layout = "stacked"`, `policy_engine_mode = "any"`,
  `denied_action = "message_continue"`, `compatibility_mode = false`,
  `background = ""`: not in the data source; authentik 2026.11.0's model defaults
  (`authentik/flows/models.py`, `authentik/policies/models.py`), which the blueprint
  "Default - Authentication flow" does not set. The provider's own defaults differ
  for `compatibility_mode` (true) and `background` (the photo's path).

The plan must show one import and `title` as its only change. Any other change means
a live value differs from the default (changed in the admin interface): set that
value in `main.tf` before the apply. A blueprint re-apply (authentik upgrade) sets
the title back to "Welcome to authentik!"; the next plan shows it. `prevent_destroy`
is on: this is the login page. The role's global `view_flow` and `change_flow`
cover it (no new permission).

Never revert this pull request as is: a revert removes the resource block, so
`prevent_destroy` no longer applies, the plan destroys the login flow, and the
pipeline role can carry it out (global `delete_flow`). A title change is a normal
pull request. The only way to stop managing the flow is one pull request that
replaces the resource, its data source and its `import` block with this block:

```hcl
removed {
  from = authentik_flow.default_authentication
  lifecycle {
    destroy = false
  }
}
```

### The corner ribbon

On the login page (every flow page) the footer link shows as a green ribbon across
the top-right corner of the window, with the label "Post-quantum check". The link
text "Post-quantum check: connection key exchange" stays its accessible name and
starts with the visible label, so voice control finds it (WCAG 2.5.3). In
right-to-left languages the ribbon can cover the language selector; accepted.
"Powered by authentik" stays in the footer, alone and centred. The CSS is in
`stacks/identity/brand.css`, set as `branding_custom_css` of the default brand.

How it reaches the link (authentik 2026.11.0 source):

- `authentik/core/templates/base/skeleton.html` puts the brand CSS into a `<style>`
  in the document head, and `web/src/elements/Base.ts` adopts it into the shadow root
  of every authentik element too.
- `ak-brand-links` (`web/src/flow/components/ak-brand-footer.ts`) renders its list
  in the light DOM, slotted into the footer of `ak-flow-executor`
  (`authentik/flows/templates/if/flow.html`). So document CSS reaches the link
  directly, and wins over authentik's own styles, which are in cascade layers.
- The footer (`part="footer"`, `layout.css`) has a `drop-shadow` filter and
  `overflow: hidden`. A filter makes the footer the containing block of
  `position: fixed`. The CSS removes it with `ak-flow-executor::part(footer)` and
  `footer[name="site-footer"]` (the copy inside the shadow root and the no-JavaScript
  error page), and puts the same filter back on "Powered by authentik".

Scope: brand CSS reaches the whole UI, admin and user interface included. Every
selector names the flow footer (`[name="flow-links"]`, `footer[name="site-footer"]`,
`ak-flow-executor`), which only flow pages render. authentik leaves the brand CSS
out in safe-mode sessions (recovery links).

authentik escapes `<`, `>` and `&` in brand CSS (`authentik/brands/utils.py`), so
`brand.css` has no child combinator, no nesting and no `width > ...` media query.
The ribbon needs `:has()` and `::part()` (current Chrome, Firefox and Safari). Under
30rem width the ribbon is smaller; there the card fills the width, so the ribbon
covers its top-right corner.

The provider's `authentik_brand` sends the brand in one PUT. The stack reads the
default brand with the `authentik_brand` data source and writes every attribute
back as read, so the plan shows `branding_custom_css` as the only change.
`attributes` is not in the data source; authentik's default and the provider's are
both `{}`. `flow_request` and `branding_map_tiles` are not in the provider's PUT and
keep their values.

### Expected plan

11 to add, 3 to import, 3 to change, 0 to destroy:

- add: the source, provider, application, group, binding, Secret, Deployment,
  Service and three NetworkPolicies;
- import and change in place: `authentik_system_settings.this` (`footer_links` only),
  `authentik_stage_identification.default` (`sources` only) and
  `authentik_brand.default` (`branding_custom_css` only).

With the rest already applied, the pull request that adds the ribbon plans 0 to add,
1 to import, 2 to change: `authentik_brand.default` (`branding_custom_css` only) and
`authentik_system_settings.this` (the footer link's `name` only).

The pull request that adds GitHub and Apple plans 2 to add, 1 to change, 0 to
destroy: see [GitHub and Apple sources](#github-and-apple-sources).

The pull request that hides the login form plans 5 to add, 2 to change, 0 to
destroy: see [Plan of the login page](#plan-of-the-login-page).

Any other changed attribute on the imports means the live value differs from
authentik's default: a stop. Set the attribute to the live value, or decide to change
it. A "destroy" or "must be replaced" is a stop.

### Verification after apply

1. The plan and apply comments contain no hostname, no OCID and no URL of the demo
   or of authentik (the redirect URI and issuer show as sensitive).
2. The login page shows the ribbon "Post-quantum check" in the top-right corner and
   "Powered by authentik" centred in the footer. The ribbon opens `/cdn-cgi/trace`
   with `kex=X25519MLKEM768` in a post-quantum capable browser; Tab reaches it with
   a visible outline. The admin and user interfaces show no ribbon.
3. The login page shows a Google button. A private window with a Google account that
   is not linked: refused (Google refuses accounts that are not test users; a test
   user without a link gets no authentik user).
4. After the owner linked Google for the non-admin user: Google login signs in as that
   user, without an authentik MFA prompt.
5. The demo hostname without a session redirects to authentik. A user outside
   `oidc-demo-users` is denied. A member sees the consent page once, then the claims.
6. From a pod in another namespace, `oidc-demo.oidc-demo.svc:9009` does not answer.

## GitHub and Apple sources

**Status: built, tested with stubs and `tofu validate` only; nothing of it has run.**

Two more sources with the rules of the Google source: slugs `github` and `apple`,
authentication flow `default-source-authentication`, no enrollment flow,
`user_matching_mode = "identifier"` (the GitHub user ID, the Apple `sub`): an account
that no authentik user has linked gets no user. The provider's own second factor is
trusted: no authentik MFA stage after either. authentik orders the login
buttons by name (`authentik/stages/identification/stage.py`, `order_by("name")`), so
they show as Apple, GitHub, Google. Link them only to the non-admin user; `akadmin` never signs in with them.
The Apple Developer Program membership is already paid; GitHub OAuth apps are free.

### Owner order

1. [GitHub](#github-oauth-app): the OAuth app.
2. [Apple](#apple-services-id-and-key): App ID, Services ID and key.
3. Laptop, with the `.p8` file outside the repository:

   ```sh
   ~/.local/bin/oci session authenticate     # profile DEFAULT; lasts about an hour
   just arm1-identity-sources-secrets        # five values, none shown, then the .p8 path
   just arm1-check                           # the six new names: "match"
   ```

   The Secrets must exist before the pull request's plan: the data sources of
   `stacks/identity` fail on a missing Secret.
4. Pull request through Digger: [expected plan](#plan-of-the-sources). After the
   apply, sign in as the non-admin user and link GitHub and Apple under **Settings**,
   **Connected services**.

### GitHub OAuth app

1. <https://github.com/settings/developers> (**Settings**, **Developer settings**,
   **OAuth Apps**), **New OAuth App**. Not a GitHub App.
2. Application name, for example `authentik`; Homepage URL
   `https://auth.example.org`; **Authorization callback URL** exactly
   `https://auth.example.org/source/oauth/callback/github/`, with the real authentik
   hostname. **Enable Device Flow** stays off. **Register application**.
3. Copy the **Client ID**. **Generate a new client secret** and copy it: GitHub shows
   it once. Both go into `just arm1-identity-sources-secrets`.

authentik's GitHub type asks for the scopes `read:user` and `user:email` itself
(`authentik/sources/oauth/types/github.py`, `GitHubOAuthRedirect`) and reads the
primary email from `/user/emails` when the profile has no public one. No
`additional_scopes` needed.

### Apple Services ID and key

In <https://developer.apple.com/account/resources/> (**Certificates, Identifiers &
Profiles**):

1. **Identifiers**, **+**, **App IDs**, type **App**: description `authentik`, an
   explicit bundle ID such as `org.example.authentik`, capability **Sign in with
   Apple** on. This is the primary App ID; no app is ever shipped with it.
2. **Identifiers**, **+**, **Services IDs**: description `authentik`, identifier for
   example `org.example.auth` (the client ID). Open it, tick **Sign in with Apple**,
   **Configure**: **Primary App ID** the one from step 1; **Domains and Subdomains**
   the authentik hostname; **Return URLs** exactly
   `https://auth.example.org/source/oauth/callback/apple/`. **Next**, **Done**,
   **Continue**, **Save**.
3. **Keys**, **+**: name `authentik`, tick **Sign in with Apple**, **Configure**:
   primary App ID from step 1. **Continue**, **Register**, **Download**: the
   `AuthKey_<Key ID>.p8` file can be downloaded once. Note the **Key ID** (10
   characters) and the **Team ID** (10 characters, top right under the account name,
   or **Membership details**).
4. Keep the `.p8` file outside the repository. Apple allows only one download, so
   first keep a copy in the password manager. After the recipe has stored it in the
   Vault, delete the file from the laptop's download folder.

How authentik uses these (`authentik/sources/oauth/types/apple.py`, 2026.11.0):

- The consumer key is `<Services ID>;<Team ID>;<Key ID>` (`get_client_id`,
  `get_client_secret`, `APPLE_CLIENT_ID_PARTS = 3`); the consumer secret is the
  `.p8` PEM text. `stacks/identity` joins the three Secret keys with `;`, so the
  Services ID must not contain one (the recipe refuses it).
- For every token request authentik signs a new client secret JWT with the key
  (ES256, `kid` = Key ID, `iss` = Team ID, `sub` = Services ID, valid 180 days). So
  nothing expires on authentik's side: the `.p8` key has no expiry, and no JWT is
  stored.
- The login page loads Apple's JS (`appleid.cdn-apple.com`,
  `web/src/flow/sources/apple/AppleLoginInit.ts`). Apple answers with
  `response_mode=form_post`: a cross-site POST to the callback. The callback view
  is `csrf_exempt` (`authentik/sources/oauth/views/dispatcher.py`), reads `code` and
  `state` from the POST body (`clients/oauth2.py`, `get_request_arg`), and the
  session cookie is `SameSite=None` when authentik sees the request as HTTPS
  (`authentik/root/middleware.py`, `X-Forwarded-Proto: https` from the tunnel), so
  the browser sends it with the POST and the stored `state` is found. If authentik
  saw plain HTTP, every source would fail with a `redirect_uri` mismatch, and Apple
  would also fail on the `SameSite=Lax` cookie: the POST would arrive without it. It
  sees HTTPS because the cloudflared pod IP (10.42.0.0/16) is inside authentik's
  default `listen.trusted_proxy_cidrs` (10.0.0.0/8). If
  `AUTHENTIK_LISTEN__TRUSTED_PROXY_CIDRS` is narrowed, Apple and the other sources
  break. No Cloudflare change is planned for it. Not yet tested.

### Secrets of the sources

`vm-env.sh identity-sources-secrets` (recipe `just arm1-identity-sources-secrets`)
works like `identity-secrets`: five prompts that do not echo, then a prompt for the
path of the `.p8` file (the path is typed, the file's text is the value; the key is
never an argument; pasted key text is refused, `~` and surrounding quotes or spaces
are accepted, and a file over 4096 bytes is refused). Values are trimmed; Enter keeps
the Vault copy, so a later run can change one value, and six times Enter rewrites both
Secrets from the Vault after a rebuild. It refuses, before writing anything and without showing the value: a Team
ID or Key ID that is not 10 upper-case letters or digits, a Services ID that is not a
dotted identifier, and a file that is not `-----BEGIN PRIVATE KEY-----` ...
`-----END PRIVATE KEY-----`. It restarts nothing.

| Secret                       | Key             | Vault secret name                | Source                         |
| ---------------------------- | --------------- | -------------------------------- | ------------------------------ |
| `authentik/authentik-github` | `client_id`     | `authentik-github-client-id`     | typed, GitHub OAuth app        |
| `authentik/authentik-github` | `client_secret` | `authentik-github-client-secret` | typed, GitHub OAuth app        |
| `authentik/authentik-apple`  | `client_id`     | `authentik-apple-client-id`      | typed, the Services ID         |
| `authentik/authentik-apple`  | `team_id`       | `authentik-apple-team-id`        | typed, Apple Team ID           |
| `authentik/authentik-apple`  | `key_id`        | `authentik-apple-key-id`         | typed, Key ID of the `.p8` key |
| `authentik/authentik-apple`  | `private_key`   | `authentik-apple-private-key`    | the `.p8` file, path typed     |

Each is replaced on every run (Enter keeps the Vault copy). Six more Vault secrets:
21 of the 150 free ones. `vm-env.sh check` compares them too and prints
`not yet made (identity-sources-secrets)` before the first run.

### Rotation of the sources

- **GitHub client secret**: **Generate a new client secret** in the OAuth app (the
  old one keeps working), `just arm1-identity-sources-secrets` (Enter, the new
  secret, Enter four times), apply `stacks/identity`, then delete the old secret in
  GitHub. Not yet performed.
- **Apple key**: the `.p8` key does not expire, and authentik signs a fresh client
  secret JWT for each login (see above): no periodic rotation. If the key leaked:
  create a second key in **Keys**, run the recipe (Enter three times, the new Key ID,
  the new `.p8` path), apply `stacks/identity`, then **Revoke** the old key. Not yet
  performed.

### Plan of the sources

2 to add, 1 to change, 0 to destroy:

- add: `authentik_source_oauth.github` and `authentik_source_oauth.apple` (consumer
  key and secret `(sensitive value)`);
- change in place: `authentik_stage_identification.default`, `sources` only (one ID
  becomes three).

Any other change, any "destroy" or "must be replaced" is a stop. The role
`identity-iac` needs no new permission: the global `*_oauthsource` and
`change_identificationstage` permissions above cover both sources.

### Verification of the sources

1. The plan and apply comments show no client ID, Team ID, Key ID or hostname.
2. The login page shows Apple, GitHub and Google buttons. Before testing Apple, in
   the admin UI check that the callback URL of each source starts with `https://`.
3. A GitHub or Apple account that is not linked: no authentik user, the login fails.
4. After the non-admin user linked both under **Settings**, **Connected services**:
   GitHub and Apple logins sign in as that user, without an authentik MFA prompt.
   With "Hide my email", Apple sends a relay address; matching uses the `sub`, so it
   does not matter.

## Buttons-only login page and admin login

**Status: built, `tofu validate` only; nothing of it has run.** Apply it after the
GitHub and Apple sources.

The login page (`default-authentication-flow`) shows only the Apple, GitHub and
Google buttons, full width, one per row, with their names. No username or password
form. `akadmin` signs in on its own flow, `https://auth.example.org/if/flow/admin-login/`:
username and password on one page, then TOTP. Unauthenticated visits to `/` or
`/if/admin/` go to the buttons-only page, so `akadmin` needs the bookmark.

### Owner runbook

1. Add the nine new permissions to the role `identity-iac`
   ([the table above](#authentik-role-service-account-and-api-token), `add_flow` down
   to `delete_identificationstage`), as `akadmin`, before the plan. The plan needs
   none of them; without them the apply fails with HTTP 403.
2. Pull request through Digger: check the plan against the
   [expected plan](#plan-of-the-login-page), approve the `production` run.
3. Before closing the current authentik session: open
   `https://auth.example.org/if/flow/admin-login/` (the real hostname) in a private
   window and sign in as `akadmin` with password and TOTP. It must ask for the TOTP
   code and end in the user or admin interface. Then open `https://auth.example.org/`
   in another private window: three labelled buttons, no form, no "Forgot username or
   password?" link.
4. Bookmark `/if/flow/admin-login/` and put it next to the `akadmin` entry in the
   password manager.

If step 3 fails, keep the open session and [roll back](#rollback-of-the-login-page).

### Lockout recovery

If no `akadmin` session is left and `admin-login` does not work, use authentik's
recovery key as in [authentik.md](authentik.md#authentik-login-and-recovery):

```sh
ssh "$ARM1_SSH" sudo k3s kubectl -n authentik exec deployment/authentik-worker -c worker -- \
  ak create_recovery_key 10 akadmin
```

Arguments: minutes of validity, then the user name
(`authentik/recovery/management/commands/create_recovery_key.py`, 2026.11.0, lines
28-36). Deployment `authentik-worker`, container `worker` (Helm release `authentik`
of `stacks/authentik`). It prints `/recovery/use-token/<key>/`; open it under the
authentik hostname. The link signs in as `akadmin` without password or TOTP: it is a
secret until it expires. A revert pull request needs no authentik login either: the
pipeline uses the `ci-identity` token.

### Rollback of the login page

This is the rollback of the buttons-only pull request (#48), not of the later login
redesign: never revert that one as is (see the default flow's title above). Revert #48
by hand, not with `git revert`: keep the `authentik_flow.default_authentication`
resource and the redesign's brand CSS in place. The revert removes the `admin-login` resources from the code,
so `prevent_destroy` no longer applies to them: the plan destroys the flow, its stage
and its three bindings (the `delete_` permissions above), and changes the default
identification stage back to `user_fields = ["email", "username"]`,
`pretend_user_exists = true`, `show_source_labels = false`, and the login button
rules in the brand CSS back to authentik's defaults. `akadmin` then signs in on the default login page again.

### How it works (authentik 2026.11.0 source)

- With `user_fields = []` the identification stage renders no input: the form holds
  only the text "Select one of the options below to continue."
  (`web/src/flow/stages/identification/IdentificationStage.ts`, lines 351-352), and
  no password field: `password_fields` is `bool(password_stage)`
  (`authentik/stages/identification/stage.py`, line 367), and the default stage has
  none. The default flow asks for the password in its own stage (blueprint
  `blueprints/default/flow-default-authentication-flow.yaml`, binding order 20), which
  no one reaches without a username.
- "Forgot username or password?" and "Need an account? Sign up." show only when the
  stage has a recovery or enrollment flow (`stage.py` lines 408-419;
  `IdentificationStage.ts` lines 511 and 515). Neither is set.
- The API accepts `user_fields = []` only with at least one source
  (`authentik/stages/identification/api.py`, lines 15-22).
- `pretend_user_exists = false`: with no user fields the user query is empty and
  finds nobody (`stage.py` lines 299-301). With `pretend_user_exists` on and no
  password stage the stage would still pass (lines 215-216) with an unsaved
  `User(username=<posted>)`. The order-20 password stage of the default flow would
  then authenticate by that username (`authentik/stages/password/stage.py`, lines
  116-119), so the hidden password login would still work fully through the API.
  Turned off, every posted username fails at the identification stage and that path
  is closed. The same flag on the `admin-login` stage is inert while `password_stage`
  is set; false is the safe value if the password stage is ever removed.
- `show_source_labels = true` adds the source name next to its icon in each button
  (`IdentificationStage.ts`, line 420; `stage.py` line 384). Buttons are sorted by
  name (`stage.py` line 431): Apple, GitHub, Google.
- The buttons are `button.source-button` in `fieldset[name="login-sources"]`
  (`IdentificationStage.ts`, lines 406-458), styled in a flex row that wraps
  (`web/src/flow/stages/identification/styles.css`, lines 1-47). The brand CSS
  (`stacks/identity/brand.css`, end of file) turns the fieldset into a column and
  gives each button the full width, 3.25rem height, rounded corners, theme colours
  and the large font size
  ([Default brand](#default-brand-login-look-and-corner-ribbon)). Brand
  CSS is adopted into every authentik element's shadow root after its own styles
  (`web/src/elements/Base.ts`, lines 136-140 and 281-283;
  `web/src/common/theme.ts`, lines 253-262), so it reaches the stage's shadow root and
  wins at equal specificity. The selectors name only `login-sources`, which flow pages
  render; the corner ribbon rules are unchanged. No `<`, `>` or `&`.
- `admin-login` mirrors the default flow's bindings: identification at order 10, MFA
  validation at 30, login at 100 (blueprint lines 46-69). The password stage
  `default-authentication-password` is embedded in the identification stage
  (`password_stage`) instead of the binding at order 20: one page with username and
  password, checked with the same backends (`stage.py` lines 236-267). There is no
  password lockout: it needs an Enterprise license and `failed_attempts_before_lockout`
  above 0, and the default is 0 (`authentik/stages/password/models.py`, line 64;
  `authentik/enterprise/stages/password/lockout.py`, line 19). The embedded password
  also skips `failed_attempts_before_cancel`, because
  `IdentificationStageView.challenge_invalid` checks only `lockout_reached`. The
  brute-force controls are the password strength and the TOTP throttle
  (`ThrottlingMixin`). An unknown username fails like a wrong password: with a password stage
  set, `pretend_user_exists` does not apply (line 215). The two expression policies of
  the default flow are left out: one skips the password stage after a passkey, the
  other skips MFA after a passwordless WebAuthn login; `admin-login` has neither.
- `authentication = "require_unauthenticated"`: a signed-in user cannot run it.
- The MFA validation stage `default-authentication-mfa-validation` has the model
  default `not_configured_action = skip`
  (`authentik/stages/authenticator_validate/models.py`, lines 49-51): a user without
  an MFA device passes without a second factor. `akadmin` has one TOTP device
  (`check` in [authentik.md](authentik.md)); do not delete it.
- The login stage falls back to the inbuilt backend when the password stage did not
  record one (`authentik/stages/user_login/stage.py`, lines 174-175), which is
  `akadmin`'s backend.

The permissions were read from the provider's API calls (v2026.11.0,
`pkg/provider/resource_flow.go`, `resource_flow_stage_binding.go`,
`resource_stage_identification.go`, `data_source_stage.go`) and authentik's app
labels (`authentik/flows/apps.py`, `authentik/stages/identification/apps.py`).
The three new stage look-ups call `/stages/all/?name=...`, which the existing global
`authentik_flows.view_stage` covers (`authentik/rbac/filters.py`, lines 90-97): no
view permission on the password, MFA validation or login stage models is needed.
Related stages in a request body are not permission-checked by the API.

### Plan of the login page

With everything before it applied: 5 to add, 2 to change, 0 to destroy:

- add: `authentik_flow.admin_login`, `authentik_stage_identification.admin_login`,
  `authentik_flow_stage_binding.admin_login_identification`, `.admin_login_mfa` and
  `.admin_login_login`;
- change in place: `authentik_stage_identification.default` (`user_fields` from
  `email`, `username` to none, `pretend_user_exists` to false, `show_source_labels`
  to true) and `authentik_brand.default` (`branding_custom_css` only).

The plan shows the flow slug `admin-login` and stage IDs, no hostname. If nothing of
`stacks/identity` has run yet, the first plan is 18 to add, 3 to import, 3 to
change, 0 to destroy. Any other change, any "destroy" or "must be replaced" is a
stop.

### Verification of the login page

1. `admin-login` as in step 3 of the runbook: password, then TOTP, then signed in. A
   wrong password and an unknown username show the same error.
2. The default login page: three full-width buttons Apple, GitHub, Google with their
   names, one per row; no username field, no password field, no links under the
   card; the corner ribbon as before; the plain colour backdrop, no logo on the card.
3. The `admin-login` page shows the ribbon and the same look.
4. GitHub, Apple and Google sign-in for the linked non-admin user work as before.
5. The admin and user interfaces look unchanged, the user Settings, Details tab
   included.

## Turnstile before login

**Status: planned. Built, tested with stubs (`turnstile-secrets`) and `tofu validate`
only; nothing of it has run.** Apply it after the buttons-only login page.

A Cloudflare Turnstile check runs before the login page shows anything else: on
`default-authentication-flow` before the Apple, GitHub and Google buttons, on
`admin-login` before the username and password form. Each is one captcha stage,
`turnstile`, bound at order 5, before the identification stage at order 10. The
widget is made by `bootstrap/arm-1` (`authentik.tf`, `cloudflare_turnstile_widget.authentik`):
mode Managed, the authentik hostname as its only domain, region `world`.

### Owner runbook for Turnstile

The order matters: the Secret `authentik/authentik-turnstile` must exist before the
plan of `stacks/identity`, whose data source fails on a missing Secret.

1. Cloudflare dashboard, **My Profile**, **API Tokens**: edit the laptop's token
   (`~/.config/infrastructure/cloudflare-token`) and add **Account**, **Turnstile**,
   **Edit** ([bootstrap.md](bootstrap.md#files-in-configinfrastructure)).
2. Laptop:

   ```sh
   just arm1 plan -out=turnstile.tfplan      # expected: 1 to add, 0 to change, 0 to destroy
   just arm1 apply turnstile.tfplan
   ~/.local/bin/oci session authenticate     # profile DEFAULT; lasts about an hour
   just arm1-turnstile-secrets               # nothing typed
   just arm1-check                           # the two authentik-turnstile-* lines: "match"
   ```

   The plan adds only `cloudflare_turnstile_widget.authentik`; its two outputs are
   `(sensitive value)`. Any other change, any "destroy" or "must be replaced" is a
   stop.
3. As `akadmin`, add the four `authentik_stages_captcha` permissions to the role
   `identity-iac` ([the table above](#authentik-role-service-account-and-api-token)).
   In the admin interface, **Flows and Stages**, **Flows**,
   `default-authentication-flow`, **Stage Bindings**: check that no binding has an
   order below 10 (the blueprint binds identification at 10; the provider cannot
   read bindings).
4. Comment `digger plan` on the pull request, check it against the
   [expected plan](#plan-of-turnstile), approve the `production` run.
5. Before closing the current authentik session, in a private window: open
   `https://auth.example.org/if/flow/admin-login/` (the real hostname). Turnstile
   first (often it passes by itself, otherwise a checkbox), then the form; sign in
   with password and TOTP. Then `https://auth.example.org/`: Turnstile, then the
   three buttons. If either fails, keep the open session and
   [roll back](#rollback-of-turnstile).

### How Turnstile works here (authentik 2026.11.0 source)

- Resource `authentik_stage_captcha` (provider v2026.11.0,
  `pkg/provider/resource_stage_captcha.go`): `name`, `public_key`, `private_key`
  (sensitive, write-only in the API), `js_url`, `api_url`, `interactive`,
  `score_min_threshold`, `score_max_threshold`, `error_on_invalid_score`. The
  provider's defaults for the URLs are reCAPTCHA's, so both are set:
  `https://challenges.cloudflare.com/turnstile/v0/api.js` and
  `https://challenges.cloudflare.com/turnstile/v0/siteverify` (authentik's captcha
  stage docs, "Cloudflare Turnstile"; Cloudflare's siteverify docs).
  `request_content_type` is not in the provider; authentik's default, form encoded,
  is what siteverify accepts.
- `interactive = true` matters. authentik's docs: enable it for Managed or Invisible
  widgets. With it off, the web stage calls `turnstile.render` inside a container of
  0x0 pixels (`web/src/flow/stages/captcha/CaptchaStage.ts`, `renderBody`;
  `CaptchaStage.css`, `.ak-invisible-challenge`): a Managed widget that wants a
  checkbox click could not be clicked. With it on, the widget renders in the card at
  size `flexible` (`controllers/turnstile.ts`, `mount`), and authentik submits the
  token as soon as Turnstile calls back: there is no button.
- The site key and secret come from Secret `authentik/authentik-turnstile`, so the plan
  shows them as `(sensitive value)`. The site key is public in the login page, but it
  names the widget and is handled like the other values.
- authentik sends the token, the secret and the client IP to siteverify
  (`authentik/stages/captcha/stage.py`, `verify_captcha_token`). Turnstile answers
  without a `score`, so the thresholds are not used and keep their defaults.
  `success: false` gives "Invalid captcha response" (with "Retrying may solve this
  issue." for expired or duplicate tokens); a network error gives "Failed to
  validate token". authentik's egress allows the internet (`stacks/authentik`,
  `authentik_egress`).
- With no user known yet, the captcha card shows no user name or "Not you?" link:
  `ak-form-static` renders nothing for an empty user name
  (`web/src/flow/FormStatic.ts`).
- Turnstile tokens are single-use and valid for 300 seconds. The stage runs once per
  flow run; the identification stage after it does not ask again.

### Brand CSS and the widget

The captcha stage renders in the same flow card as the other stages. Its widget
container is a `div.ak-captcha-container` in the flow executor's light DOM, slotted
into the card (`CaptchaStage.ts`, `container`; `shared.ts`, `CAPTCHA_SLOT`). No rule of
`brand.css` names it or the stage. The flexible widget is at least 300px wide
(Cloudflare's widget configuration docs). The card is up to 25rem (400px) with 2rem
body padding, 334px of content; on narrow screens the card is the viewport less
1.5rem, so a 375px phone would leave about 285px. `brand.css` therefore sets the card
body's side padding to 1rem below 36.25rem width: about 317px on 375px, 302px on
360px. The login buttons are in the card footer with their own padding variable and
do not move. Narrower than about 358px, the widget still overflows the card. Not seen on authentik: a
working widget needs the real keys.

### Cost and privacy

Turnstile is free: Cloudflare's Turnstile plans page (checked 2026-12-16) gives the
Free plan up to 20 widgets, 10 hostnames per widget and unlimited challenges; this
uses one widget with one hostname. No payment details are needed. Two more Vault secrets:
23 of the 150 free ones.

Privacy: the login page and `admin-login` now load JavaScript and an iframe from
`challenges.cloudflare.com`, which sees the visitor's IP address, browser signals and
the page. Cloudflare already terminates TLS for the authentik hostname, so it sees
that traffic anyway; the widget adds Cloudflare's challenge scripts in the browser.
authentik sets no Content Security Policy that would block it.

### Lockout and wrong keys

The check also guards `admin-login`, so a broken widget locks out `akadmin` too:

- Wrong or deleted site key, or a widget without the authentik hostname: the widget
  shows `Turnstile error:` and a code (for example 110200, domain not allowed) and the
  flow never reaches the buttons or the form.
- Wrong secret: every token fails siteverify (`invalid-input-secret`), "Invalid
  captcha response", on both flows.
- Cloudflare's challenge service down: nobody gets past the captcha.
- An ad blocker, a privacy extension or a DNS filter that blocks
  `challenges.cloudflare.com` blocks the widget, and with it `admin-login`.
  Allow-list the domain in that browser or network, or use the recovery key.

Recovery without a login: authentik's recovery key, as in
[Lockout recovery](#lockout-recovery). `/recovery/use-token/<key>/` logs the user in
directly (`authentik/recovery/views.py`, `UseTokenView.get`: `login()` with the inbuilt
backend, then a redirect to the user interface): no flow, so no captcha. Then fix the
keys (`just arm1-turnstile-secrets` after a check of the widget) or remove the two
bindings in the admin interface. The `ci-identity` token is an API token, not a flow
login: pull requests and plans keep working.

### Rollback of Turnstile

Not a plain `git revert` of this pull request: it would also remove the widget, its
outputs and `turnstile-secrets` from `bootstrap/arm-1`, and a removed resource block
takes its `prevent_destroy` with it, so the identity plan would destroy whatever the
revert drops without a stop, with the global `delete_` permissions of `ci-identity`.
Instead:

1. Fast, if the login is broken: as `akadmin` (recovery key if needed), **Flows and
   Stages**, **Flows**, open `default-authentication-flow` and `admin-login`, tab
   **Stage Bindings**, delete the binding of stage `turnstile` (order 5) in each. The
   login works again at once. From then on the step-2 pull request must be the next
   apply of `stacks/identity`: any other identity plan would add
   `default_turnstile` or `admin_login_turnstile` again, and that is a stop.
2. A pull request that removes only `authentik_stage_captcha.turnstile`,
   `authentik_flow_stage_binding.default_turnstile`,
   `authentik_flow_stage_binding.admin_login_turnstile` and
   `data.kubernetes_secret_v1.turnstile` from `stacks/identity/main.tf`. Expected
   plan: 0 to add, 0 to change, 3 to destroy (1 to destroy if step 1 removed the
   bindings: the refresh drops them from state). Any other destroy, any change to
   another resource is a stop.
3. Optional, laptop: remove the widget and its outputs from `bootstrap/arm-1` (plan:
   1 to destroy), the Secret `authentik/authentik-turnstile` on arm-1 and the two
   Vault secrets. Leaving them costs nothing.

### Source URLs skip the check

`/source/oauth/login/<slug>/` (for example `/source/oauth/login/google/`) starts the
provider's login directly: `DispatcherView` with `RequestKind.REDIRECT`
(`authentik/sources/oauth/urls.py`) runs `OAuthRedirect.get_redirect_url`
(`authentik/sources/oauth/views/redirect.py`), which checks only that the source
exists and is enabled; no flow and no captcha. The callback then runs
`default-source-authentication`, which has no captcha either. This is accepted:
Google, GitHub and Apple run their own bot and abuse checks before they send anyone
back, and only an account already linked to an authentik user signs in
(`user_matching_mode = "identifier"`, no enrollment flow). Turnstile guards the page
that lists the buttons and the `admin-login` password form, the only password login.

### Plan of Turnstile

`bootstrap/arm-1` (laptop): 1 to add, `cloudflare_turnstile_widget.authentik`.

`stacks/identity`, with everything before it applied: 3 to add, 0 to change, 0 to
destroy:

- add: `authentik_stage_captcha.turnstile` (`public_key` and `private_key`
  `(sensitive value)`), `authentik_flow_stage_binding.default_turnstile` and
  `authentik_flow_stage_binding.admin_login_turnstile` (order 5 each).

If the buttons-only login page has not been applied yet, its plan and these add up.
Any other change, any "destroy" or "must be replaced" is a stop.

### Verification of Turnstile

1. The plan comments show no site key, secret or hostname.
2. `admin-login` and the default login page as in step 5 of the runbook: Turnstile
   first, then the form or the three buttons; a narrow phone shows the widget inside
   the card.
3. GitHub, Apple and Google sign-in for the linked non-admin user work as before.
4. Cloudflare dashboard, Turnstile, the widget's analytics: challenges solved.

## Public plan comments

- Secret marking hides values in the plan, but not in error text. If an identity
  plan fails on an API call, the provider's error can contain the full authentik URL
  (transport errors) or a Cloudflare error page naming the host. Digger then posts it
  in the public pull request comment: delete or edit that comment. A later fix can
  reach authentik through a local port-forward so errors show only `127.0.0.1`.
- Never set `TF_LOG` or `TF_LOG_PROVIDER` for this project: the authentik provider
  logs full requests and responses, with the bearer token and client secrets.

## Not yet tested

Everything above: the plan and apply of `bootstrap/arm-1`, `identity-secrets` and
`check` against arm-1 and the Vault (only the stubs of `vm-env.test.sh`), the
permission list (codenames read from authentik 2026.11.0 source, `apps.py` labels,
model names and `authentik/admin/api/settings.py`; not yet exercised by a plan), the
Google console steps, and every plan and apply of `stacks/identity` (only
`tofu validate`; the ribbon CSS only in a headless Chromium mock-up of the flow
page's footer, shadow root and filter, not on authentik itself): the import of the stage by a data-source ID, the provider's
behaviour read from its 2026.11.0 source, API calls from GitHub runners through
Cloudflare, and the demo pod as user 65532. The buttons-only login page and
`admin-login`: the stage behaviour, the permission list and the button CSS are read
from source only; neither a browser render on authentik nor an `akadmin` login
through `admin-login` has happened. Turnstile: the widget, `turnstile-secrets` (stubs
only), the captcha stage and its bindings, the permission list and the narrow-screen
padding are read from source and docs only.
