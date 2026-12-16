# Step 6 in authentik and the cluster: Google, GitHub and Apple sign-in for linked users
# (the only buttons on the login page), akadmin's own admin-login flow, Cloudflare
# Turnstile before both, the footer link to Cloudflare's connection check, and the OIDC
# demo application with its Deployment in namespace oidc-demo. Details: docs/identity.md.
#
# No secret and no identifier here or in variables: the authentik URL, the API token,
# the Google client and the demo's client secret and hostname come from Secrets that
# bootstrap/arm-1/vm-env.sh makes on the laptop. Values read from Secrets stay
# sensitive in the plan. Namespace oidc-demo is made by that script too, never here.

provider "kubernetes" {}

# authentik through its public hostname (Cloudflare, then the authentik tunnel), with
# the token of the service account ci-identity (role identity-iac, docs/identity.md).
provider "authentik" {
  url   = trimsuffix(data.kubernetes_secret_v1.authentik_env.data["AUTHENTIK_WEB__BASE_URL"], "/")
  token = data.kubernetes_secret_v1.ci_token.data["token"]
}

data "kubernetes_secret_v1" "authentik_env" {
  metadata {
    name      = "authentik-env"
    namespace = "authentik"
  }
}

data "kubernetes_secret_v1" "ci_token" {
  metadata {
    name      = "authentik-ci-token"
    namespace = "authentik"
  }
}

data "kubernetes_secret_v1" "google" {
  metadata {
    name      = "authentik-google"
    namespace = "authentik"
  }
}

# client_id and client_secret of the GitHub OAuth app.
data "kubernetes_secret_v1" "github" {
  metadata {
    name      = "authentik-github"
    namespace = "authentik"
  }
}

# client_id (Services ID), team_id, key_id and private_key (the .p8 file's PEM text).
data "kubernetes_secret_v1" "apple" {
  metadata {
    name      = "authentik-apple"
    namespace = "authentik"
  }
}

# site_key and secret_key of the Turnstile widget in bootstrap/arm-1 (authentik.tf).
data "kubernetes_secret_v1" "turnstile" {
  metadata {
    name      = "authentik-turnstile"
    namespace = "authentik"
  }
}

# OIDC_CLIENT_SECRET and OIDC_ROOT_URL (https:// and the demo hostname).
data "kubernetes_secret_v1" "oidc_demo" {
  metadata {
    name      = "oidc-demo"
    namespace = local.demo_namespace
  }
}

locals {
  demo_namespace = "oidc-demo"
  demo_name      = "oidc-demo"
  demo_port      = 9009
  base_url       = trimsuffix(data.kubernetes_secret_v1.authentik_env.data["AUTHENTIK_WEB__BASE_URL"], "/")

  # Upstream 2.7.1 (2026-09-07), multi-arch index: linux/amd64, arm64, arm/v6, arm/v7.
  demo_image = "ghcr.io/beryju/oidc-test-client:2.7.1@sha256:285e474974a92809ff12fd9e41b621a3bd4470bf4a275ef8c9b4503670d7ac43"
}

# --- System settings: footer link --------------------------------------------------
# The provider sends every setting in one PUT, with its own defaults for the ones not
# set here. So all of them are set to authentik 2026.11.0's defaults
# (authentik/admin/models.py, authentik/*/apps.py flags), and the settings are
# imported: the plan compares with the live values and must show footer_links as the
# only change. base_url is not set: the provider sends back the value it read.
# impersonation_require_reason is not part of the PUT and keeps its value.

import {
  to = authentik_system_settings.this
  id = "system_settings"
}

resource "authentik_system_settings" "this" {
  # Relative: Cloudflare answers /cdn-cgi/trace on the authentik hostname itself, and
  # its kex= line shows whether the browser's key exchange is post-quantum.
  footer_links = [{ name = "Post-quantum check: connection key exchange", href = "/cdn-cgi/trace" }]

  avatars                      = "gravatar,initials"
  default_user_change_name     = true
  default_user_change_email    = false
  default_user_change_username = false
  event_retention              = "days=365"
  gdpr_compliance              = true
  impersonation                = true
  # The provider's default is minutes=30; authentik's is days=1.
  default_token_duration       = "days=1"
  default_token_length         = 60
  reputation_lower_limit       = -5
  reputation_upper_limit       = 5
  pagination_default_page_size = 20
  pagination_max_page_size     = 100
  # The provider's default sets core_default_app_access to false; authentik's is true.
  flags = jsonencode({
    core_default_app_access                = true
    flows_continuous_login                 = false
    rbac_custom_permissions                = false
    enterprise_audit_include_expanded_diff = false
  })
}

# --- Default brand: the footer link as a corner ribbon ---------------------------------
# authentik's default brand, imported to set its custom CSS (brand.css, docs/identity.md).
# The provider sends the brand in one PUT, so every other attribute is the live value
# read by the data source: the plan must show branding_custom_css as the only change.
# attributes is not in the data source: authentik's default {} is the provider's too.
# flow_request and branding_map_tiles are not in the provider's PUT and keep their values.
# ci-identity has no delete permission on it; prevent_destroy stops a destroy plan
# earlier.

data "authentik_brand" "default" {
  domain = "authentik-default"
}

import {
  to = authentik_brand.default
  id = data.authentik_brand.default.id
}

resource "authentik_brand" "default" {
  domain              = data.authentik_brand.default.domain
  default             = data.authentik_brand.default.default
  branding_custom_css = file("${path.module}/brand.css")

  branding_title                   = data.authentik_brand.default.branding_title
  branding_logo                    = data.authentik_brand.default.branding_logo
  branding_favicon                 = data.authentik_brand.default.branding_favicon
  branding_default_flow_background = data.authentik_brand.default.branding_default_flow_background
  flow_authentication              = data.authentik_brand.default.flow_authentication
  flow_invalidation                = data.authentik_brand.default.flow_invalidation
  flow_recovery                    = data.authentik_brand.default.flow_recovery
  flow_unenrollment                = data.authentik_brand.default.flow_unenrollment
  flow_user_settings               = data.authentik_brand.default.flow_user_settings
  flow_device_code                 = data.authentik_brand.default.flow_device_code
  flow_lockdown                    = data.authentik_brand.default.flow_lockdown
  flow_user_switch                 = data.authentik_brand.default.flow_user_switch
  web_certificate                  = data.authentik_brand.default.web_certificate
  client_certificates              = data.authentik_brand.default.client_certificates
  default_application              = data.authentik_brand.default.default_application

  lifecycle {
    prevent_destroy = true
  }
}

# --- Google source --------------------------------------------------------------------
# Sign-in only for authentik users who linked Google in their settings: no enrollment
# flow, and user_matching_mode identifier matches the Google account ID of an existing
# link only. Any other Google account gets no user. No authentik MFA after Google:
# Google's 2-Step Verification is trusted (docs/identity.md).

data "authentik_flow" "source_authentication" {
  slug = "default-source-authentication"
}

resource "authentik_source_oauth" "google" {
  name                = "Google"
  slug                = "google"
  provider_type       = "google"
  consumer_key        = data.kubernetes_secret_v1.google.data["client_id"]
  consumer_secret     = data.kubernetes_secret_v1.google.data["client_secret"]
  authentication_flow = data.authentik_flow.source_authentication.id
  user_matching_mode  = "identifier"
}

# --- GitHub and Apple sources -----------------------------------------------------------
# Same rules as Google: no enrollment flow, identifier matching (the GitHub user ID, the
# Apple "sub"), no authentik MFA after the provider's own second factor. GitHub's type
# asks for the scopes read:user and user:email itself (types/github.py).

resource "authentik_source_oauth" "github" {
  name                = "GitHub"
  slug                = "github"
  provider_type       = "github"
  consumer_key        = data.kubernetes_secret_v1.github.data["client_id"]
  consumer_secret     = data.kubernetes_secret_v1.github.data["client_secret"]
  authentication_flow = data.authentik_flow.source_authentication.id
  user_matching_mode  = "identifier"
}

# authentik's Apple type (types/apple.py) reads the consumer key as
# "<Services ID>;<Team ID>;<Key ID>" and the consumer secret as the .p8 key, with which
# it signs a new client secret JWT for each token request.
resource "authentik_source_oauth" "apple" {
  name                = "Apple"
  slug                = "apple"
  provider_type       = "apple"
  consumer_key        = join(";", [for k in ["client_id", "team_id", "key_id"] : data.kubernetes_secret_v1.apple.data[k]])
  consumer_secret     = data.kubernetes_secret_v1.apple.data["private_key"]
  authentication_flow = data.authentik_flow.source_authentication.id
  user_matching_mode  = "identifier"
}

# --- Login page: the source buttons only ---------------------------------------------
# authentik's default identification stage, imported to set the sources and to drop
# the username field: the login page shows only the Apple, GitHub and Google buttons,
# with their names (show_source_labels). With user_fields empty the page renders no
# form, no password field and no "Forgot username or password?" link (no recovery or
# enrollment flow is set). password_stage stays unset: the default flow asks for the
# password in its own stage, which nothing reaches any more. pretend_user_exists is
# off: with it on, a username posted to the API would pass this stage as an unsaved
# user named after it, and the default flow's password stage (order 20) would
# authenticate that username. The hidden password login would then still work through
# the API; off closes that path (docs/identity.md).
# akadmin signs in through the admin-login flow below. The default stage is changed
# only after that flow is complete (depends_on).
# Every other attribute is its live value (blueprint "Default - Authentication flow"
# sets user_fields only; the rest are model defaults). A blueprint re-apply sets
# user_fields back to email and username: check the login page after an upgrade.
# prevent_destroy stops a destroy plan of authentik's default login stage.

data "authentik_stage" "identification" {
  name = "default-authentication-identification"
}

import {
  to = authentik_stage_identification.default
  id = data.authentik_stage.identification.id
}

resource "authentik_stage_identification" "default" {
  depends_on = [
    authentik_flow_stage_binding.admin_login_identification,
    authentik_flow_stage_binding.admin_login_mfa,
    authentik_flow_stage_binding.admin_login_login,
  ]

  name                      = "default-authentication-identification"
  user_fields               = []
  sources                   = [authentik_source_oauth.google.uuid, authentik_source_oauth.github.uuid, authentik_source_oauth.apple.uuid]
  case_insensitive_matching = true
  show_matched_user         = true
  pretend_user_exists       = false
  show_source_labels        = true
  enable_remember_me        = false

  lifecycle {
    prevent_destroy = true
  }
}

# --- Login page: the heading ----------------------------------------------------------
# authentik's default login flow, imported to set its title, the heading on the login
# card: "Welcome" instead of "Welcome to authentik!". The provider sends the flow in
# one PUT, so every other attribute is its live value: name, slug, designation and
# authentication from the data source; the rest are not in the data source and are
# authentik 2026.11.0's model defaults (authentik/flows/models.py, Flow;
# authentik/policies/models.py, policy_engine_mode), which the blueprint "Default -
# Authentication flow" leaves unset. The plan must show title as the only change; any
# other change means a live value differs from the default: stop and set it here.
# A blueprint re-apply sets the title back: check the login page after an upgrade.
# prevent_destroy: this is the login page. It does not protect against removing this
# block: a revert plans a destroy, and ci-identity holds delete_flow. Stop managing
# the flow only with a removed block (destroy = false), see docs/identity.md.

data "authentik_flow" "default_authentication" {
  slug = "default-authentication-flow"
}

# The resource's ID is the slug; the data source's id is the flow's UUID.
import {
  to = authentik_flow.default_authentication
  id = data.authentik_flow.default_authentication.slug
}

resource "authentik_flow" "default_authentication" {
  title = "Welcome"

  name           = data.authentik_flow.default_authentication.name
  slug           = data.authentik_flow.default_authentication.slug
  designation    = data.authentik_flow.default_authentication.designation
  authentication = data.authentik_flow.default_authentication.authentication

  layout             = "stacked"
  policy_engine_mode = "any"
  denied_action      = "message_continue"
  compatibility_mode = false
  # Follows the brand background. The provider's default is the forest photo's path.
  # The provider leaves "" out of the PUT: if the live background were not empty,
  # copy it here; "" would not clear it.
  background = ""

  lifecycle {
    prevent_destroy = true
  }
}

# --- Admin login flow -----------------------------------------------------------------
# akadmin's own login page, /if/flow/admin-login/: username and password on one page,
# then authentik's MFA validation (TOTP), then the login. Mirrors the bindings of
# "Default - Authentication flow" (orders 10, 30, 100), with the password stage
# embedded in the identification stage instead of bound at order 20. The password, MFA
# and login stages are authentik's defaults, read and not changed.

data "authentik_stage" "password" {
  name = "default-authentication-password"
}

data "authentik_stage" "mfa_validation" {
  name = "default-authentication-mfa-validation"
}

data "authentik_stage" "login" {
  name = "default-authentication-login"
}

resource "authentik_flow" "admin_login" {
  name           = "Admin login"
  title          = "Admin login"
  slug           = "admin-login"
  designation    = "authentication"
  authentication = "require_unauthenticated"
  # Matches default-authentication-flow. The provider defaults it to true, which
  # forces ShadyDOM and probably hides the ribbon.
  compatibility_mode = false
  # Follows the brand background, like the default flow.
  background = ""

  # akadmin's only password login: a destroy plan stops here.
  lifecycle {
    prevent_destroy = true
  }
}

# Username only, no sources. With a password stage set, an unknown username fails here
# like a wrong password. pretend_user_exists is inert while password_stage is set;
# false is the safe value if password_stage is ever removed.
# prevent_destroy on this stage and its three bindings: destroying them while the
# default stage is buttons-only locks akadmin out.
resource "authentik_stage_identification" "admin_login" {
  name                      = "admin-login-identification"
  user_fields               = ["username"]
  password_stage            = data.authentik_stage.password.id
  case_insensitive_matching = true
  show_matched_user         = true
  pretend_user_exists       = false
  show_source_labels        = false
  enable_remember_me        = false

  lifecycle {
    prevent_destroy = true
  }
}

resource "authentik_flow_stage_binding" "admin_login_identification" {
  target = authentik_flow.admin_login.uuid
  stage  = authentik_stage_identification.admin_login.id
  order  = 10

  lifecycle {
    prevent_destroy = true
  }
}

resource "authentik_flow_stage_binding" "admin_login_mfa" {
  target = authentik_flow.admin_login.uuid
  stage  = data.authentik_stage.mfa_validation.id
  order  = 30

  lifecycle {
    prevent_destroy = true
  }
}

resource "authentik_flow_stage_binding" "admin_login_login" {
  target = authentik_flow.admin_login.uuid
  stage  = data.authentik_stage.login.id
  order  = 100

  lifecycle {
    prevent_destroy = true
  }
}

# --- Turnstile before login -----------------------------------------------------------
# One captcha stage with the Cloudflare Turnstile widget, bound before the identification
# stage of both login flows: a browser sees the Apple, GitHub and Google buttons, or the
# admin-login form, only after Turnstile passed. A stage of its own, not the
# identification stage's captcha_stage, which runs only on submit, after the buttons
# are shown. Values from authentik 2026.11.0's captcha docs for Turnstile: interactive
# for a Managed widget (otherwise the widget is rendered 0x0 and a checkbox challenge
# cannot be clicked); Turnstile's siteverify sends no score, so the score thresholds
# keep their defaults and are not used. No button: authentik submits the token when
# Turnstile calls back.
# Order 5: the default flow's identification stage is bound at 10 (blueprint "Default -
# Authentication flow"; the provider has no binding data source to read it).
# prevent_destroy on the stage and both bindings; rollback in docs/identity.md.

resource "authentik_stage_captcha" "turnstile" {
  name        = "turnstile"
  public_key  = data.kubernetes_secret_v1.turnstile.data["site_key"]
  private_key = data.kubernetes_secret_v1.turnstile.data["secret_key"]
  js_url      = "https://challenges.cloudflare.com/turnstile/v0/api.js"
  api_url     = "https://challenges.cloudflare.com/turnstile/v0/siteverify"
  interactive = true
  # When false, authentik skips the siteverify "success" check (stage.py): any token passes.
  error_on_invalid_score = true

  lifecycle {
    prevent_destroy = true
  }
}

resource "authentik_flow_stage_binding" "default_turnstile" {
  target = authentik_flow.default_authentication.uuid
  stage  = authentik_stage_captcha.turnstile.id
  order  = 5

  lifecycle {
    prevent_destroy = true
  }
}

resource "authentik_flow_stage_binding" "admin_login_turnstile" {
  target = authentik_flow.admin_login.uuid
  stage  = authentik_stage_captcha.turnstile.id
  order  = 5

  lifecycle {
    prevent_destroy = true
  }
}

# --- OIDC demo: provider, application, group --------------------------------------------

data "authentik_flow" "explicit_consent" {
  slug = "default-provider-authorization-explicit-consent"
}

data "authentik_flow" "invalidation" {
  slug = "default-provider-invalidation-flow"
}

# Only the ID: the role has no permission to read certificate or key data.
data "authentik_certificate_key_pair" "signing" {
  name              = "authentik Self-signed Certificate"
  fetch_certificate = false
  fetch_key         = false
}

data "authentik_property_mapping_provider_scope" "oidc" {
  managed_list = [
    "goauthentik.io/providers/oauth2/scope-openid",
    "goauthentik.io/providers/oauth2/scope-email",
    "goauthentik.io/providers/oauth2/scope-profile",
  ]
}

resource "authentik_provider_oauth2" "oidc_demo" {
  name          = local.demo_name
  client_id     = local.demo_name
  client_type   = "confidential"
  client_secret = data.kubernetes_secret_v1.oidc_demo.data["OIDC_CLIENT_SECRET"]
  # authentik 2026.11 allows no grant type unless listed (model default: empty
  # list; token/base.py rejects others). Code flow only: the demo does no refresh.
  grant_types        = ["authorization_code"]
  authorization_flow = data.authentik_flow.explicit_consent.id
  invalidation_flow  = data.authentik_flow.invalidation.id
  signing_key        = data.authentik_certificate_key_pair.signing.id
  property_mappings  = data.authentik_property_mapping_provider_scope.oidc.ids
  # The test client's callback (pkg/client.go: OIDC_ROOT_URL + /auth/callback).
  allowed_redirect_uris = [{
    matching_mode = "strict"
    # authentik fills in "authorization" by default; set it so plans show no diff.
    redirect_uri_type = "authorization"
    url               = "${data.kubernetes_secret_v1.oidc_demo.data["OIDC_ROOT_URL"]}/auth/callback"
  }]
}

resource "authentik_application" "oidc_demo" {
  name              = "OIDC demo"
  slug              = local.demo_name
  protocol_provider = authentik_provider_oauth2.oidc_demo.id
}

# Members are added by the owner in the admin interface; users stays unset, so the
# provider keeps whatever membership it reads.
resource "authentik_group" "oidc_demo_users" {
  name = "oidc-demo-users"
}

# With a binding, only members of the group may use the application.
resource "authentik_policy_binding" "oidc_demo_users" {
  target = authentik_application.oidc_demo.uuid
  group  = authentik_group.oidc_demo_users.id
  order  = 0
}

# --- OIDC demo: workload ----------------------------------------------------------------
# ghcr.io/beryju/oidc-test-client: authorization code flow, then shows the ID token
# claims, userinfo and introspection. It shows tokens in the page: a single-user demo.

# The issuer URL holds the authentik hostname, so it goes into a Secret and not into
# the Deployment manifest, which the plan would show.
resource "kubernetes_secret_v1" "oidc_demo_provider" {
  # The demo starts only after the group binding exists: until then any
  # authentik user could authorize the application (core_default_app_access).
  depends_on = [authentik_policy_binding.oidc_demo_users]

  metadata {
    name      = "oidc-demo-provider"
    namespace = local.demo_namespace
  }
  # go-oidc compares this with the discovery document's issuer: trailing slash.
  data = {
    OIDC_PROVIDER = "${local.base_url}/application/o/${authentik_application.oidc_demo.slug}/"
  }
}

resource "kubernetes_manifest" "oidc_demo_deployment" {
  manifest = {
    apiVersion = "apps/v1"
    kind       = "Deployment"
    metadata   = { name = local.demo_name, namespace = local.demo_namespace }
    spec = {
      replicas = 1
      selector = { matchLabels = { "app.kubernetes.io/name" = local.demo_name } }
      template = {
        metadata = { labels = { "app.kubernetes.io/name" = local.demo_name } }
        spec = {
          automountServiceAccountToken = false
          # The image sets no user (root); it needs none: one static binary, no writes.
          securityContext = {
            runAsNonRoot   = true
            runAsUser      = 65532
            runAsGroup     = 65532
            seccompProfile = { type = "RuntimeDefault" }
          }
          containers = [{
            name  = local.demo_name
            image = local.demo_image
            ports = [{ containerPort = local.demo_port, protocol = "TCP" }]
            env = [
              { name = "OIDC_CLIENT_ID", value = local.demo_name },
              { name = "OIDC_CLIENT_SECRET", valueFrom = { secretKeyRef = { name = "oidc-demo", key = "OIDC_CLIENT_SECRET" } } },
              { name = "OIDC_ROOT_URL", valueFrom = { secretKeyRef = { name = "oidc-demo", key = "OIDC_ROOT_URL" } } },
              { name = "OIDC_PROVIDER", valueFrom = { secretKeyRef = { name = kubernetes_secret_v1.oidc_demo_provider.metadata[0].name, key = "OIDC_PROVIDER" } } },
              # No offline_access: the provider has no such scope mapping, so no
              # refresh token and no refresh check.
              { name = "OIDC_SCOPES", value = "openid,profile,email" },
              { name = "OIDC_DO_REFRESH", value = "false" },
            ]
            resources = {
              requests = { cpu = "10m", memory = "16Mi" }
              limits   = { memory = "64Mi" }
            }
            securityContext = {
              allowPrivilegeEscalation = false
              readOnlyRootFilesystem   = true
              capabilities             = { drop = ["ALL"] }
            }
          }]
        }
      }
    }
  }
}

# The tunnel route of bootstrap/arm-1 points at oidc-demo.oidc-demo.svc:9009.
resource "kubernetes_manifest" "oidc_demo_service" {
  manifest = {
    apiVersion = "v1"
    kind       = "Service"
    metadata   = { name = local.demo_name, namespace = local.demo_namespace }
    spec = {
      type     = "ClusterIP"
      selector = { "app.kubernetes.io/name" = local.demo_name }
      ports    = [{ name = "http", port = local.demo_port, targetPort = local.demo_port, protocol = "TCP" }]
    }
  }
}

# --- Network policies ---------------------------------------------------------------
# As in stacks/authentik: no ingress except port 9009 from the cloudflared pods of
# namespace authentik (their egress is not restricted); egress DNS and anywhere except
# link-local (the issuer and token endpoints are on authentik's public hostname).

resource "kubernetes_manifest" "oidc_demo_deny_ingress" {
  manifest = {
    apiVersion = "networking.k8s.io/v1"
    kind       = "NetworkPolicy"
    metadata   = { name = "default-deny-ingress", namespace = local.demo_namespace }
    spec       = { podSelector = {}, policyTypes = ["Ingress"] }
  }
}

resource "kubernetes_manifest" "oidc_demo_from_cloudflared" {
  manifest = {
    apiVersion = "networking.k8s.io/v1"
    kind       = "NetworkPolicy"
    metadata   = { name = "oidc-demo-from-cloudflared", namespace = local.demo_namespace }
    spec = {
      podSelector = { matchLabels = { "app.kubernetes.io/name" = local.demo_name } }
      policyTypes = ["Ingress"]
      ingress = [{
        from = [{
          namespaceSelector = { matchLabels = { "kubernetes.io/metadata.name" = "authentik" } }
          podSelector       = { matchLabels = { "app.kubernetes.io/name" = "cloudflared" } }
        }]
        ports = [{ port = local.demo_port, protocol = "TCP" }]
      }]
    }
  }
}

resource "kubernetes_manifest" "oidc_demo_egress" {
  manifest = {
    apiVersion = "networking.k8s.io/v1"
    kind       = "NetworkPolicy"
    metadata   = { name = "oidc-demo-egress", namespace = local.demo_namespace }
    spec = {
      podSelector = { matchLabels = { "app.kubernetes.io/name" = local.demo_name } }
      policyTypes = ["Egress"]
      egress = [
        {
          to = [{
            namespaceSelector = { matchLabels = { "kubernetes.io/metadata.name" = "kube-system" } }
            podSelector       = { matchLabels = { "k8s-app" = "kube-dns" } }
          }]
          ports = [{ port = 53, protocol = "UDP" }, { port = 53, protocol = "TCP" }]
        },
        {
          to = [{ ipBlock = { cidr = "0.0.0.0/0", except = ["169.254.0.0/16"] } }]
        },
      ]
    }
  }
}
