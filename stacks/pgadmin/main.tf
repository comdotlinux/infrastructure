# pgAdmin 4 in namespace pgadmin, the web UI for every CloudNativePG cluster in k3s,
# behind authentik: Traefik asks authentik's embedded outpost (forward auth) before
# each request, and only members of group pgadmin-users get through. pgAdmin has no
# login of its own; it takes the user from X-authentik-email. Details: docs/pgadmin.md.
#
# No secret and no identifier here or in variables: the authentik URL, the API token
# and the pgAdmin hostname come from Secrets that bootstrap/arm-1/vm-env.sh makes on
# the laptop. Values read from Secrets stay sensitive in the plan. Namespace pgadmin
# is made by that script too, never here.
#
# The hostname is in no kubernetes_manifest: the provider copies the manifest into its
# computed `object` attribute without the sensitive mark (provider issue #1728), so the
# public plan would show it. The Traefik routes therefore match on paths only; the
# tunnel sends only the pgAdmin hostname to Traefik (bootstrap/arm-1/authentik.tf).
# A second application behind Traefik needs Host() rules on these routes too, and a
# way to supply hostnames that keeps them out of the plan.

provider "kubernetes" {}

# authentik through its public hostname (Cloudflare, then the authentik tunnel), with
# the token of the service account ci-pgadmin (role pgadmin-iac, docs/pgadmin.md).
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
    name      = "pgadmin-authentik-token"
    namespace = local.namespace
  }
}

# hostname: the bare pgAdmin hostname, without https://.
data "kubernetes_secret_v1" "hostname" {
  metadata {
    name      = "pgadmin-hostname"
    namespace = local.namespace
  }
}

# The CA of each listed database. Only ca.crt is copied below, but the data source reads
# the whole Secret, so ca.key is in this stack's (encrypted) state: docs/pgadmin.md.
data "kubernetes_secret_v1" "db_ca" {
  for_each = local.databases

  metadata {
    name      = "${each.value.cluster}-ca"
    namespace = each.value.namespace
  }
}

locals {
  namespace = "pgadmin"
  name      = "pgadmin"
  port      = 8080
  hostname  = data.kubernetes_secret_v1.hostname.data["hostname"]

  # The databases pgAdmin serves. Adding one: an entry here (its CA appears in
  # /pgadmin-ca as <namespace>-<cluster>.crt) and an ingress rule for pgAdmin in that
  # database's own stack, as in stacks/authentik (authentik-db-ingress).
  databases = {
    for db in [
      { namespace = "authentik", cluster = "authentik-db" },
    ] : "${db.namespace}-${db.cluster}" => db
  }

  # Upstream 9.20, multi-arch index: linux/amd64, arm64.
  pgadmin_image = "docker.io/dpage/pgadmin4:9.20@sha256:be5b963a2c81bef2aef121e88d0258842b9594f096d83eb95ab6b11f071e1077"

  # The authentik server pods serve the embedded outpost on Service port 80 (pod 9000).
  outpost_url = "http://authentik-server.authentik.svc.cluster.local:80"

  # authentik's list for Traefik (docs: proxy provider, Traefik). Traefik first removes
  # these headers from the client's request and then copies them from authentik's
  # answer, so a client cannot send its own X-authentik-email.
  auth_response_headers = [
    "X-authentik-username",
    "X-authentik-groups",
    "X-authentik-entitlements",
    "X-authentik-email",
    "X-authentik-name",
    "X-authentik-uid",
    "X-authentik-jwt",
    "X-authentik-meta-jwks",
    "X-authentik-meta-outpost",
    "X-authentik-meta-provider",
    "X-authentik-meta-app",
    "X-authentik-meta-version",
  ]
}

# --- authentik: provider, application, group, outpost --------------------------------

data "authentik_flow" "default_authorization" {
  slug = "default-provider-authorization-implicit-consent"
}

data "authentik_flow" "default_invalidation" {
  slug = "default-provider-invalidation-flow"
}

resource "authentik_provider_proxy" "pgadmin" {
  name               = local.name
  authorization_flow = data.authentik_flow.default_authorization.id
  invalidation_flow  = data.authentik_flow.default_invalidation.id
  mode               = "forward_single"
  external_host      = "https://${local.hostname}"
  internal_host      = "http://${local.name}.${local.namespace}.svc.cluster.local:${local.port}"
}

resource "authentik_application" "pgadmin" {
  name              = "pgAdmin"
  slug              = local.name
  protocol_provider = authentik_provider_proxy.pgadmin.id
}

# Members are added by the owner in the admin interface; users stays unset, so the
# provider keeps whatever membership it reads.
resource "authentik_group" "pgadmin_users" {
  name = "pgadmin-users"
}

# With a binding, only members of the group may use the application.
resource "authentik_policy_binding" "pgadmin_users" {
  target = authentik_application.pgadmin.uuid
  group  = authentik_group.pgadmin_users.id
  order  = 0
}

# authentik's embedded outpost, which runs inside the authentik-server pods; imported
# to attach the pgadmin provider. protocol_providers is the outpost's whole provider
# list: a later proxy provider in another stack must be added here (or this import
# moves to that stack). config stays unset, so authentik keeps its own (authentik_host
# is the public authentik URL). Destroying this stack would delete the outpost:
# authentik recreates it at start without providers. Remove it from state first with
# a removed block (destroy = false).

data "authentik_outpost" "embedded" {
  name = "authentik Embedded Outpost"
}

import {
  to = authentik_outpost.embedded
  id = data.authentik_outpost.embedded.id
}

resource "authentik_outpost" "embedded" {
  name               = "authentik Embedded Outpost"
  type               = "proxy"
  protocol_providers = [authentik_provider_proxy.pgadmin.id]

  lifecycle {
    ignore_changes = [service_connection]
  }
}

# --- pgAdmin --------------------------------------------------------------------------

# Cross-namespace Secret references do not exist, so each database's CA is copied here.
# Certificates only: never ca.key. A copy: after CloudNativePG renews a CA, this stack
# must be applied again, or verify-full fails once the old CA expires (docs/pgadmin.md).
resource "kubernetes_secret_v1" "db_ca" {
  metadata {
    name      = "pgadmin-db-ca"
    namespace = local.namespace
  }
  data = { for k, s in data.kubernetes_secret_v1.db_ca : "${k}.crt" => s.data["ca.crt"] }
}

# pgAdmin's config database and sessions: accounts and server definitions survive a
# pod restart. A saved database password is encrypted with a key pgAdmin makes at each
# sign-in (MASTER_PASSWORD_REQUIRED is off), so it works only within that session.
# No backup.
resource "kubernetes_manifest" "pvc" {
  manifest = {
    apiVersion = "v1"
    kind       = "PersistentVolumeClaim"
    metadata   = { name = local.name, namespace = local.namespace }
    spec = {
      accessModes      = ["ReadWriteOnce"]
      storageClassName = "local-path"
      resources        = { requests = { storage = "1Gi" } }
    }
  }
}

resource "kubernetes_manifest" "deployment" {
  # Started only after the group binding exists: until then any authentik user could
  # use the application (core_default_app_access).
  depends_on = [authentik_policy_binding.pgadmin_users]

  manifest = {
    apiVersion = "apps/v1"
    kind       = "Deployment"
    metadata   = { name = local.name, namespace = local.namespace }
    spec = {
      replicas = 1
      # ReadWriteOnce volume: the old pod stops before the new one starts.
      strategy = { type = "Recreate" }
      selector = { matchLabels = { "app.kubernetes.io/name" = local.name } }
      template = {
        metadata = { labels = { "app.kubernetes.io/name" = local.name } }
        spec = {
          automountServiceAccountToken = false
          # The image's user pgadmin (5050). Started non-root, the entrypoint ignores
          # PUID and PGID.
          securityContext = {
            runAsNonRoot   = true
            runAsUser      = 5050
            runAsGroup     = 5050
            fsGroup        = 5050
            seccompProfile = { type = "RuntimeDefault" }
          }
          containers = [{
            name  = local.name
            image = local.pgadmin_image
            ports = [{ containerPort = local.port, protocol = "TCP" }]
            # PGADMIN_CONFIG_* values are written verbatim as Python into
            # config_distro.py on the first start (entrypoint.sh): strings need quotes.
            # The entrypoint needs the default account to make the config database, but
            # nobody can sign in with it: only the webserver source is on. A later
            # change of the email does nothing.
            env = [
              { name = "PGADMIN_DEFAULT_EMAIL", valueFrom = { secretKeyRef = { name = "pgadmin-bootstrap", key = "PGADMIN_DEFAULT_EMAIL" } } },
              { name = "PGADMIN_DEFAULT_PASSWORD", valueFrom = { secretKeyRef = { name = "pgadmin-bootstrap", key = "PGADMIN_DEFAULT_PASSWORD" } } },
              # Port 80 needs root; the pod runs as 5050.
              { name = "PGADMIN_LISTEN_PORT", value = tostring(local.port) },
              # IPv4 only: on [::] the peer is ::ffff:10.42.x.x, which never matches the
              # IPv4 entry in WEBSERVER_TRUSTED_PROXIES, so every login fails.
              { name = "PGADMIN_LISTEN_ADDRESS", value = "0.0.0.0" },
              { name = "PGADMIN_DISABLE_POSTFIX", value = "true" },
              { name = "PGADMIN_CONFIG_SERVER_MODE", value = "true" },
              # The user is the email in authentik's header, accepted only from a
              # trusted peer: the pod network. The NetworkPolicy lets only Traefik
              # connect; a process on the node itself also gets through.
              { name = "PGADMIN_CONFIG_AUTHENTICATION_SOURCES", value = "['webserver']" },
              { name = "PGADMIN_CONFIG_WEBSERVER_AUTO_CREATE_USER", value = "true" },
              { name = "PGADMIN_CONFIG_WEBSERVER_REMOTE_USER", value = "'X-authentik-email'" },
              { name = "PGADMIN_CONFIG_WEBSERVER_REMOTE_USER_FROM_HEADER", value = "true" },
              { name = "PGADMIN_CONFIG_WEBSERVER_TRUSTED_PROXIES", value = "['10.42.0.0/16']" },
              { name = "PGADMIN_CONFIG_MASTER_PASSWORD_REQUIRED", value = "false" },
              # No internet egress, so the check for a new version could only fail.
              { name = "PGADMIN_CONFIG_UPGRADE_CHECK_ENABLED", value = "false" },
            ]
            volumeMounts = [
              { name = "data", mountPath = "/var/lib/pgadmin" },
              { name = "db-ca", mountPath = "/pgadmin-ca", readOnly = true },
              { name = "tmp", mountPath = "/tmp" },
            ]
            startupProbe = {
              httpGet          = { path = "/misc/ping", port = local.port }
              periodSeconds    = 2
              failureThreshold = 60
            }
            readinessProbe = {
              httpGet       = { path = "/misc/ping", port = local.port }
              periodSeconds = 5
            }
            livenessProbe = {
              httpGet       = { path = "/misc/ping", port = local.port }
              periodSeconds = 30
            }
            resources = {
              requests = { cpu = "50m", memory = "256Mi" }
              limits   = { memory = "1Gi" }
            }
            # No readOnlyRootFilesystem: the entrypoint writes config_distro.py.
            securityContext = {
              allowPrivilegeEscalation = false
              capabilities             = { drop = ["ALL"] }
            }
          }]
          volumes = [
            { name = "data", persistentVolumeClaim = { claimName = kubernetes_manifest.pvc.manifest.metadata.name } },
            # Certificates only, so no items filter.
            { name = "db-ca", secret = { secretName = kubernetes_secret_v1.db_ca.metadata[0].name } },
            { name = "tmp", emptyDir = {} },
          ]
        }
      }
    }
  }
}

resource "kubernetes_manifest" "service" {
  manifest = {
    apiVersion = "v1"
    kind       = "Service"
    metadata   = { name = local.name, namespace = local.namespace }
    spec = {
      type     = "ClusterIP"
      selector = { "app.kubernetes.io/name" = local.name }
      ports    = [{ name = "http", port = local.port, targetPort = local.port, protocol = "TCP" }]
    }
  }
}

# --- Traefik --------------------------------------------------------------------------
# The tunnel sends the pgAdmin hostname to Traefik (kube-system, entryPoint web). Two
# routes, each in the namespace of its Service, as Traefik allows no cross-namespace
# reference (allowCrossNamespace stays false): /outpost.goauthentik.io/ to authentik,
# everything else through forward auth to pgAdmin. No Host() match: see the header.
#
# Traefik does not trust X-Forwarded-Proto from cloudflared (no forwardedHeaders
# setting) and would send http; every request came through Cloudflare over HTTPS. So
# each route sets it to https, with a Middleware in its own namespace.

resource "kubernetes_manifest" "proto_pgadmin" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata   = { name = "pgadmin-proto", namespace = local.namespace }
    # Port too: pgAdmin's ProxyFix (PROXY_X_PORT_COUNT = 1) would take Traefik's 80, and
    # its CSRF check then rejects every request ("referrer does not match the host").
    spec = { headers = { customRequestHeaders = { "X-Forwarded-Proto" = "https", "X-Forwarded-Port" = "443" } } }
  }
}

resource "kubernetes_manifest" "proto_outpost" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata   = { name = "pgadmin-outpost-proto", namespace = "authentik" }
    spec       = { headers = { customRequestHeaders = { "X-Forwarded-Proto" = "https" } } }
  }
}

# The address is a URL, not a Traefik Service reference, so it may cross namespaces.
# trustForwardHeader passes the X-Forwarded-* headers (proto set above) to authentik.
resource "kubernetes_manifest" "forward_auth" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata   = { name = "pgadmin-authentik", namespace = local.namespace }
    spec = {
      forwardAuth = {
        address             = "${local.outpost_url}/outpost.goauthentik.io/auth/traefik"
        trustForwardHeader  = true
        authResponseHeaders = local.auth_response_headers
      }
    }
  }
}

resource "kubernetes_manifest" "route_outpost" {
  depends_on = [authentik_outpost.embedded]

  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "IngressRoute"
    metadata   = { name = "pgadmin-outpost", namespace = "authentik" }
    spec = {
      entryPoints = ["web"]
      routes = [{
        kind        = "Rule"
        match       = "PathPrefix(`/outpost.goauthentik.io/`)"
        priority    = 100
        middlewares = [{ name = kubernetes_manifest.proto_outpost.manifest.metadata.name }]
        services    = [{ kind = "Service", name = "authentik-server", port = 80 }]
      }]
    }
  }
}

resource "kubernetes_manifest" "route_pgadmin" {
  depends_on = [authentik_outpost.embedded, authentik_policy_binding.pgadmin_users]

  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "IngressRoute"
    metadata   = { name = local.name, namespace = local.namespace }
    spec = {
      entryPoints = ["web"]
      routes = [{
        kind     = "Rule"
        match    = "PathPrefix(`/`)"
        priority = 10
        # In this order: the proto header first, so authentik sees https.
        middlewares = [
          { name = kubernetes_manifest.proto_pgadmin.manifest.metadata.name },
          { name = kubernetes_manifest.forward_auth.manifest.metadata.name },
        ]
        services = [{ kind = "Service", name = kubernetes_manifest.service.manifest.metadata.name, port = local.port }]
      }]
    }
  }
}

# --- Network policies -------------------------------------------------------------------
# As in stacks/authentik. Ingress: port 8080 from Traefik only, so only requests that
# passed forward auth reach pgAdmin, and the X-authentik-email header can only come
# from Traefik. Egress: DNS, and 5432 of any CloudNativePG pod in any namespace; each
# database still admits pgAdmin only through its own ingress rule. Nothing else, no
# internet.

resource "kubernetes_manifest" "deny_ingress" {
  manifest = {
    apiVersion = "networking.k8s.io/v1"
    kind       = "NetworkPolicy"
    metadata   = { name = "default-deny-ingress", namespace = local.namespace }
    spec       = { podSelector = {}, policyTypes = ["Ingress"] }
  }
}

resource "kubernetes_manifest" "from_traefik" {
  manifest = {
    apiVersion = "networking.k8s.io/v1"
    kind       = "NetworkPolicy"
    metadata   = { name = "pgadmin-from-traefik", namespace = local.namespace }
    spec = {
      podSelector = { matchLabels = { "app.kubernetes.io/name" = local.name } }
      policyTypes = ["Ingress"]
      ingress = [{
        from = [{
          namespaceSelector = { matchLabels = { "kubernetes.io/metadata.name" = "kube-system" } }
          podSelector       = { matchLabels = { "app.kubernetes.io/name" = "traefik" } }
        }]
        ports = [{ port = local.port, protocol = "TCP" }]
      }]
    }
  }
}

resource "kubernetes_manifest" "egress" {
  manifest = {
    apiVersion = "networking.k8s.io/v1"
    kind       = "NetworkPolicy"
    metadata   = { name = "pgadmin-egress", namespace = local.namespace }
    spec = {
      podSelector = { matchLabels = { "app.kubernetes.io/name" = local.name } }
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
          to = [{
            namespaceSelector = {}
            podSelector       = { matchExpressions = [{ key = "cnpg.io/cluster", operator = "Exists" }] }
          }]
          ports = [{ port = 5432, protocol = "TCP" }]
        },
      ]
    }
  }
}
