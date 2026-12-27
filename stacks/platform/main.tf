# Database platform in the k3s cluster on arm-1: cert-manager, the CloudNativePG
# operator and its Barman Cloud Plugin. No database, object store or credential here
# (that is stacks/authentik). Details: docs/platform.md.
#
# The Digger job reaches the Kubernetes API through the arm-1-ci tunnel
# (scripts/arm1-kube.sh); the helm provider reads KUBE_CONFIG_PATH.
#
# One replica each, modest requests and memory limits: one small node. No CPU limits,
# so a busy operator is slowed by its neighbours, not throttled at a fixed share.
# Upgrade: cert-manager in images.yaml (Dependabot), the other two chart versions below;
# the next apply upgrades the release.

provider "helm" {}

locals {
  # `repository:tag@digest` of the cert-manager chart.
  cert_manager = regex("^[^:]+:(?P<tag>[^@]+)@(?P<digest>.+)$", yamldecode(file("${path.module}/images.yaml")).cert_manager_chart.image)

  # Upstream releases on 2026-12-13, every image multi-arch with linux/arm64. Not in
  # images.yaml: they come from an HTTP repository, which Dependabot does not watch here.
  cnpg_chart_version   = "0.30.0" # CloudNativePG operator 1.31.0
  barman_chart_version = "0.9.0"  # Barman Cloud Plugin v0.16.0
}

# The Barman Cloud Plugin requires cert-manager for the TLS between the operator and
# the plugin. CRDs are installed and kept by the chart.
resource "helm_release" "cert_manager" {
  name             = "cert-manager"
  repository       = "oci://quay.io/jetstack/charts"
  chart            = "cert-manager@${local.cert_manager.digest}"
  version          = local.cert_manager.tag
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
