terraform {
  required_version = "~> 1.13.0"

  # The kubernetes provider reads the kubeconfig path from KUBE_CONFIG_PATH, set by
  # scripts/arm1-kube.sh in the Digger job. The authentik provider gets its URL and
  # token from Secrets in the cluster (main.tf): no address or credential in code,
  # variables or the job environment.
  required_providers {
    authentik = {
      source  = "goauthentik/authentik"
      version = "2026.11.0"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "3.6.0"
    }
  }

  # State and plan settings as in stacks/oci, with this stack's own key.
  backend "s3" {
    key                         = "stacks/identity.tfstate"
    use_path_style              = true
    skip_region_validation      = true
    skip_credentials_validation = true
    skip_requesting_account_id  = true
    skip_metadata_api_check     = true
    skip_s3_checksum            = true
  }

  encryption {
    key_provider "pbkdf2" "main" {
      passphrase = var.state_passphrase
    }
    method "aes_gcm" "main" {
      keys = key_provider.pbkdf2.main
    }
    state {
      method   = method.aes_gcm.main
      enforced = true
    }
    plan {
      method   = method.aes_gcm.main
      enforced = true
    }
  }
}
