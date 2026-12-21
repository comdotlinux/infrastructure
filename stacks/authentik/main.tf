# authentik in the k3s cluster on arm-1: its PostgreSQL 18 cluster (CloudNativePG,
# one instance), backups to Oracle Object Storage (Barman Cloud Plugin), authentik
# itself (Helm), and cloudflared for its public tunnel. Details: docs/authentik.md.
#
# No secret and no identifier here or in the state: every credential, the S3 endpoint
# and the public hostname are in Secrets of the namespace authentik, made on the
# laptop by bootstrap/arm-1/vm-env.sh authentik-secrets, and referenced by name only.
# That script also creates the namespace; this stack never creates it.

provider "helm" {}

provider "kubernetes" {}

locals {
  namespace = "authentik"
  db        = "authentik-db"

  # Upstream releases on 2026-12-13, every image with linux/arm64.
  authentik_version = "2026.11.0"
  # OCI manifest of the chart at that version; its chart layer is the archive with
  # sha256 7717d892...ef360 that charts.goauthentik.io lists.
  authentik_chart_digest = "sha256:fa303d033d4e32b27f291f222cdca76082126edcb4e7fbafa7d0f394a70881e5"
  authentik_image_digest = "sha256:2621c13c611ef730d1c8bbc807bd4d7e2e786738347352f1c9cc05dcbd005398"
  # authentik 2026.11 documents PostgreSQL 14 to 18 (docs/platform.md).
  postgres_image    = "ghcr.io/cloudnative-pg/postgresql:18.7-standard-trixie@sha256:1c9eaa2c2ac01df8deb789cd992f50d5814fa5b47e97e9ee83849638bd62c93f"
  cloudflared_image = "docker.io/cloudflare/cloudflared:2026.12.0@sha256:cfe98613e211b393c5dd7dfd7adc4d302a16d87d7601b5f193edf343cc1e0254"

  # Container level for authentik server and worker; the chart has no global key for it.
  authentik_container_security = {
    allowPrivilegeEscalation = false
    capabilities             = { drop = ["ALL"] }
  }

  # The bucket made by bootstrap/state (backup.tf).
  backup_bucket = "authentik-backups"

  # [env name, Secret, key]: values only from Secrets made outside this stack.
  secret_env = [
    ["AUTHENTIK_SECRET_KEY", "authentik-secret-key", "AUTHENTIK_SECRET_KEY"],
    ["AUTHENTIK_WEB__BASE_URL", "authentik-env", "AUTHENTIK_WEB__BASE_URL"],
    ["AUTHENTIK_POSTGRESQL__USER", "authentik-db-owner", "username"],
    ["AUTHENTIK_POSTGRESQL__PASSWORD", "authentik-db-owner", "password"],
  ]
}

# --- Database ---------------------------------------------------------------------

resource "kubernetes_manifest" "object_store" {
  manifest = {
    apiVersion = "barmancloud.cnpg.io/v1"
    kind       = "ObjectStore"
    metadata   = { name = local.backup_bucket, namespace = local.namespace }
    spec = {
      # CloudNativePG keeps 7 days; the bucket's 30-day lifecycle rule is a safety net,
      # and deleted objects stay 7 more days as previous versions (bootstrap/state).
      retentionPolicy = "7d"
      configuration = {
        destinationPath = "s3://${local.backup_bucket}/"
        s3Credentials = {
          accessKeyId     = { name = "backup-s3", key = "ACCESS_KEY_ID" }
          secretAccessKey = { name = "backup-s3", key = "ACCESS_SECRET_KEY" }
          region          = { name = "backup-s3", key = "REGION" }
        }
        wal  = { compression = "gzip" }
        data = { compression = "gzip" }
      }
      # No endpointURL: it holds the tenancy namespace and region. boto3 takes the
      # endpoint from AWS_ENDPOINT_URL_S3 and then uses path-style addressing, which
      # Oracle's compat endpoint needs. The checksum settings are the plugin docs'
      # workaround for S3-compatible stores (issue #393).
      instanceSidecarConfiguration = {
        # One retention run a day instead of every 30 minutes (default 1800): each run
        # lists the bucket, and Always Free includes 50,000 requests a month.
        retentionPolicyIntervalSeconds = 86400
        env = [
          { name = "AWS_ENDPOINT_URL_S3", valueFrom = { secretKeyRef = { name = "backup-s3", key = "ENDPOINT_URL" } } },
          { name = "AWS_REQUEST_CHECKSUM_CALCULATION", value = "when_required" },
          { name = "AWS_RESPONSE_CHECKSUM_VALIDATION", value = "when_required" },
        ]
      }
    }
  }
}

resource "kubernetes_manifest" "db" {
  manifest = {
    apiVersion = "postgresql.cnpg.io/v1"
    kind       = "Cluster"
    metadata   = { name = local.db, namespace = local.namespace }
    spec = {
      instances             = 1
      imageName             = local.postgres_image
      enableSuperuserAccess = false
      # The owner's password from a Secret made by bootstrap/arm-1/vm-env.sh (with a Vault
      # copy), so CloudNativePG makes no -app Secret of its own.
      bootstrap = { initdb = { database = "authentik", owner = "authentik", secret = { name = "authentik-db-owner" } } }
      # local-path does not enforce the size: see docs/authentik.md on pg_wal.
      storage = { size = "5Gi", storageClass = "local-path" }
      resources = {
        requests = { cpu = "250m", memory = "512Mi" }
        limits   = { memory = "1Gi" }
      }
      plugins = [{
        name          = "barman-cloud.cloudnative-pg.io"
        isWALArchiver = true
        parameters    = { barmanObjectName = local.backup_bucket }
      }]
    }
  }

  depends_on = [kubernetes_manifest.object_store]
}

resource "kubernetes_manifest" "daily_backup" {
  manifest = {
    apiVersion = "postgresql.cnpg.io/v1"
    kind       = "ScheduledBackup"
    metadata   = { name = "${local.db}-daily", namespace = local.namespace }
    spec = {
      # Six fields, seconds first: 03:00 every day. The first backup runs at once.
      schedule             = "0 0 3 * * *"
      immediate            = true
      backupOwnerReference = "self"
      cluster              = { name = local.db }
      method               = "plugin"
      pluginConfiguration  = { name = "barman-cloud.cloudnative-pg.io" }
    }
  }

  depends_on = [kubernetes_manifest.db]
}

# --- authentik ----------------------------------------------------------------------

resource "helm_release" "authentik" {
  name       = "authentik"
  repository = "oci://ghcr.io/goauthentik/helm-charts"
  chart      = "authentik@${local.authentik_chart_digest}"
  version    = local.authentik_version
  namespace  = local.namespace
  timeout    = 900

  values = [yamlencode({
    global = {
      image = {
        repository = "ghcr.io/goauthentik/server"
        tag        = local.authentik_version
        digest     = local.authentik_image_digest
      }
      env = concat(
        [for e in local.secret_env : { name = e[0], valueFrom = { secretKeyRef = { name = e[1], key = e[2] } } }],
        [
          # Required: without it the pods do not start, so authentik never runs with an
          # open initial setup. authentik applies it only before setup is done.
          {
            name      = "AUTHENTIK_BOOTSTRAP_PASSWORD_HASH"
            valueFrom = { secretKeyRef = { name = "authentik-bootstrap", key = "AUTHENTIK_BOOTSTRAP_PASSWORD_HASH" } }
          },
          { name = "AUTHENTIK_POSTGRESQL__NAME", value = "authentik" },
          { name = "AUTHENTIK_POSTGRESQL__HOST", value = "${local.db}-rw.${local.namespace}.svc" },
          { name = "AUTHENTIK_POSTGRESQL__SSLMODE", value = "verify-full" },
          { name = "AUTHENTIK_POSTGRESQL__SSLROOTCERT", value = "/postgres-ca/ca.crt" },
        ],
      )
      volumes      = [{ name = "postgres-ca", secret = { secretName = "${local.db}-ca", items = [{ key = "ca.crt", path = "ca.crt" }] } }]
      volumeMounts = [{ name = "postgres-ca", mountPath = "/postgres-ca", readOnly = true }]
      # Pod level for server and worker (the chart merges it with server/worker
      # securityContext). The image runs as user 1000 (lifecycle/container/Dockerfile).
      securityContext = {
        runAsNonRoot   = true
        runAsUser      = 1000
        runAsGroup     = 1000
        seccompProfile = { type = "RuntimeDefault" }
      }
    }
    # Configuration comes from global.env only: no chart-made Secret.
    authentik  = { enabled = false }
    postgresql = { enabled = false }
    # The service account and Role exist for managed outposts (read and write Secrets,
    # Deployments in the namespace); none are used, so authentik gets no API rights.
    serviceAccount = { create = false }
    server = {
      replicas = 1
      resources = {
        requests = { cpu = "100m", memory = "512Mi" }
        limits   = { memory = "1Gi" }
      }
      containerSecurityContext = local.authentik_container_security
    }
    worker = {
      replicas = 1
      resources = {
        requests = { cpu = "100m", memory = "512Mi" }
        limits   = { memory = "1Gi" }
      }
      containerSecurityContext = local.authentik_container_security
    }
  })]

  depends_on = [kubernetes_manifest.db]
}

# --- Public tunnel ------------------------------------------------------------------
# Started after authentik is ready, so the login page is never served before the
# bootstrap password hash has been read. With tunnel_enabled false (as on the first
# apply, before the owner checked setup through a port-forward) it has no replica.

resource "kubernetes_manifest" "cloudflared" {
  manifest = {
    apiVersion = "apps/v1"
    kind       = "Deployment"
    metadata   = { name = "cloudflared", namespace = local.namespace }
    spec = {
      replicas = var.tunnel_enabled ? 1 : 0
      selector = { matchLabels = { "app.kubernetes.io/name" = "cloudflared" } }
      template = {
        metadata = { labels = { "app.kubernetes.io/name" = "cloudflared" } }
        spec = {
          automountServiceAccountToken = false
          securityContext = {
            runAsNonRoot   = true
            runAsUser      = 65532
            runAsGroup     = 65532
            seccompProfile = { type = "RuntimeDefault" }
          }
          containers = [{
            name  = "cloudflared"
            image = local.cloudflared_image
            # --post-quantum: post-quantum key agreement only, as for arm-1-ci.
            args = ["tunnel", "--no-autoupdate", "--metrics", "0.0.0.0:2000", "run", "--post-quantum"]
            env = [{
              name      = "TUNNEL_TOKEN"
              valueFrom = { secretKeyRef = { name = "cloudflared-authentik", key = "token" } }
            }]
            livenessProbe = {
              httpGet             = { path = "/ready", port = 2000 }
              initialDelaySeconds = 10
              periodSeconds       = 10
              failureThreshold    = 3
            }
            resources = {
              requests = { cpu = "10m", memory = "32Mi" }
              limits   = { memory = "128Mi" }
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

  depends_on = [helm_release.authentik]
}

# --- Network policies -------------------------------------------------------------
# k3s enforces them (its embedded policy controller; stacks/k3s does not disable it).
# Ingress for every pod; egress only for authentik (authentik_egress). Traffic from
# the node (kubelet probes) is always allowed.

resource "kubernetes_manifest" "deny_ingress" {
  manifest = {
    apiVersion = "networking.k8s.io/v1"
    kind       = "NetworkPolicy"
    metadata   = { name = "default-deny-ingress", namespace = local.namespace }
    spec       = { podSelector = {}, policyTypes = ["Ingress"] }
  }
}

resource "kubernetes_manifest" "server_from_cloudflared" {
  manifest = {
    apiVersion = "networking.k8s.io/v1"
    kind       = "NetworkPolicy"
    metadata   = { name = "authentik-server-from-cloudflared", namespace = local.namespace }
    spec = {
      podSelector = { matchLabels = { "app.kubernetes.io/name" = "authentik", "app.kubernetes.io/component" = "server" } }
      policyTypes = ["Ingress"]
      ingress = [
        {
          from  = [{ podSelector = { matchLabels = { "app.kubernetes.io/name" = "cloudflared" } } }]
          ports = [{ port = 9000, protocol = "TCP" }]
        },
        # Traefik, for the embedded outpost: forward auth and the /outpost.goauthentik.io/
        # route of stacks/pgadmin. The same pods are public through cloudflared anyway.
        {
          from = [{
            namespaceSelector = { matchLabels = { "kubernetes.io/metadata.name" = "kube-system" } }
            podSelector       = { matchLabels = { "app.kubernetes.io/name" = "traefik" } }
          }]
          ports = [{ port = 9000, protocol = "TCP" }]
        },
      ]
    }
  }
}

# The operator must reach every instance on 8000 and 5432 (CloudNativePG docs,
# networking.md); instances of the cluster may reach each other.
resource "kubernetes_manifest" "db_ingress" {
  manifest = {
    apiVersion = "networking.k8s.io/v1"
    kind       = "NetworkPolicy"
    metadata   = { name = "${local.db}-ingress", namespace = local.namespace }
    spec = {
      podSelector = { matchLabels = { "cnpg.io/cluster" = local.db } }
      policyTypes = ["Ingress"]
      ingress = [
        {
          from  = [{ podSelector = { matchLabels = { "app.kubernetes.io/name" = "authentik" } } }]
          ports = [{ port = 5432, protocol = "TCP" }]
        },
        {
          from = [{
            namespaceSelector = { matchLabels = { "kubernetes.io/metadata.name" = "cnpg-system" } }
            podSelector       = { matchLabels = { "app.kubernetes.io/name" = "cloudnative-pg" } }
          }]
          ports = [{ port = 8000, protocol = "TCP" }, { port = 5432, protocol = "TCP" }]
        },
        {
          from = [{ podSelector = { matchLabels = { "cnpg.io/cluster" = local.db } } }]
        },
        # pgAdmin (stacks/pgadmin): this database's opt-in. Its pod only, not the whole
        # namespace; members sign in with their own PostgreSQL roles.
        {
          from = [{
            namespaceSelector = { matchLabels = { "kubernetes.io/metadata.name" = "pgadmin" } }
            podSelector       = { matchLabels = { "app.kubernetes.io/name" = "pgadmin" } }
          }]
          ports = [{ port = 5432, protocol = "TCP" }]
        },
      ]
    }
  }
}

# authentik server and worker: anywhere except link-local, so no pod reaches the
# instance metadata service (169.254.169.254) even if authentik is tricked into a
# request there. DNS and PostgreSQL are listed by pod as well, so they keep working
# whether or not the policy controller matches pod addresses against ipBlock.
resource "kubernetes_manifest" "authentik_egress" {
  manifest = {
    apiVersion = "networking.k8s.io/v1"
    kind       = "NetworkPolicy"
    metadata   = { name = "authentik-egress", namespace = local.namespace }
    spec = {
      podSelector = { matchLabels = { "app.kubernetes.io/name" = "authentik" } }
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
          to    = [{ podSelector = { matchLabels = { "cnpg.io/cluster" = local.db } } }]
          ports = [{ port = 5432, protocol = "TCP" }]
        },
        {
          to = [{ ipBlock = { cidr = "0.0.0.0/0", except = ["169.254.0.0/16"] } }]
        },
      ]
    }
  }
}
