# Database platform in the k3s cluster on arm-1: cert-manager, the CloudNativePG
# operator and its Barman Cloud Plugin. No database, object store or credential here
# (that is stacks/authentik). Details: docs/platform.md.
#
# The Digger job reaches the Kubernetes API through the arm-1-ci tunnel
# (scripts/arm1-kube.sh); the helm provider reads KUBE_CONFIG_PATH.
#
# One replica each, modest requests and memory limits: one small node. No CPU limits,
# so a busy operator is slowed by its neighbours, not throttled at a fixed share.
# Upgrade: change a chart version below; the next apply upgrades the release.

provider "helm" {}

locals {
  # Upstream releases on 2026-12-13, every image multi-arch with linux/arm64.
  cert_manager_version = "v1.21.3" # cert-manager v1.21.3
  # OCI manifest digest of the chart at that tag; Helm refuses the chart if the tag
  # points elsewhere (docs/platform.md, "Chart integrity").
  cert_manager_digest  = "sha256:e482675aec32862d323a9218293ff7de81192337998615e4378c56498473f240"
  cnpg_chart_version   = "0.30.0" # CloudNativePG operator 1.31.0
  barman_chart_version = "0.9.0"  # Barman Cloud Plugin v0.16.0
}

# The Barman Cloud Plugin requires cert-manager for the TLS between the operator and
# the plugin. CRDs are installed and kept by the chart.
resource "helm_release" "cert_manager" {
  name             = "cert-manager"
  repository       = "oci://quay.io/jetstack/charts"
  chart            = "cert-manager@${local.cert_manager_digest}"
  version          = local.cert_manager_version
  namespace        = "cert-manager"
  create_namespace = true

  values = [yamlencode({
    crds         = { enabled = true }
    replicaCount = 1
    resources = {
      requests = { cpu = "10m", memory = "64Mi" }
      limits   = { memory = "256Mi" }
    }
    webhook = {
      replicaCount = 1
      resources = {
        requests = { cpu = "10m", memory = "32Mi" }
        limits   = { memory = "128Mi" }
      }
    }
    cainjector = {
      replicaCount = 1
      resources = {
        requests = { cpu = "10m", memory = "64Mi" }
        limits   = { memory = "256Mi" }
      }
    }
    startupapicheck = {
      resources = {
        requests = { cpu = "10m", memory = "32Mi" }
        limits   = { memory = "64Mi" }
      }
    }
  })]
}

resource "helm_release" "cnpg" {
  name             = "cnpg"
  repository       = "https://cloudnative-pg.github.io/charts"
  chart            = "cloudnative-pg"
  version          = local.cnpg_chart_version
  namespace        = "cnpg-system"
  create_namespace = true

  values = [yamlencode({
    replicaCount = 1
    resources = {
      requests = { cpu = "50m", memory = "128Mi" }
      limits   = { memory = "512Mi" }
    }
  })]
}

# Must run in the operator's namespace (plugin docs, "Installation").
resource "helm_release" "barman_cloud" {
  name       = "plugin-barman-cloud"
  repository = "https://cloudnative-pg.github.io/charts"
  chart      = "plugin-barman-cloud"
  version    = local.barman_chart_version
  namespace  = helm_release.cnpg.namespace

  values = [yamlencode({
    replicaCount = 1
    resources = {
      requests = { cpu = "10m", memory = "64Mi" }
      limits   = { memory = "256Mi" }
    }
  })]

  depends_on = [helm_release.cert_manager]
}
