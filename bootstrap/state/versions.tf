terraform {
  required_version = "~> 1.13.0"

  required_providers {
    oci = {
      source  = "oracle/oci"
      version = "9.16.0"
    }
  }

  # Bootstrap: creates the state bucket, so its own state stays local on the owner's
  # laptop (gitignored), encrypted with the same passphrase scheme as the stacks.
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

# The owner's `oci session authenticate` profile.
provider "oci" {
  auth                = "SecurityToken"
  config_file_profile = var.oci_profile
  region              = var.region
}
