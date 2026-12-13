terraform {
  required_version = "~> 1.13.0"

  required_providers {
    oci = {
      source  = "oracle/oci"
      version = "9.16.0"
    }
  }

  # State in OCI Object Storage through its S3-compatible API. Partial configuration:
  # the bucket comes from `-backend-config=bucket=...` (TF_CLI_ARGS_init), the endpoint
  # from AWS_ENDPOINT_URL_S3, the region from AWS_REGION, the Customer Secret Key from
  # AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY. No account identifier is committed.
  backend "s3" {
    key                         = "stacks/oci.tfstate"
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

# Laptop: the owner's `oci session authenticate` profile.
# Pipeline: the profile written by scripts/oci-oidc-login.sh.
provider "oci" {
  auth                = "SecurityToken"
  config_file_profile = var.oci_profile
  region              = var.region
}
