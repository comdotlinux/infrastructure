# Run once from the owner's laptop. Creates:
#   - the state bucket (Standard tier, versioned, private)
#   - a service user that holds the S3 Customer Secret Key, limited to that bucket
#   - a service user that GitHub Actions impersonates after the OIDC token exchange
#   - the confidential app whose client id/secret authorises the token exchange
#   - the identity propagation trust: GitHub OIDC tokens for one repo + environment only
#   - IAM policies for both service users

data "oci_objectstorage_namespace" "this" {
  compartment_id = var.tenancy_ocid
}

locals {
  namespace = data.oci_objectstorage_namespace.this.namespace
  # Exact `sub` claim of a GitHub job that declares `environment: <name>`.
  oidc_subject = "repo:${var.github_repository}:environment:${var.github_environment}"
}

# --- State bucket --------------------------------------------------------------
# Always Free: 10 GB Standard tier on a paid account. State files are a few kB.

resource "oci_objectstorage_bucket" "state" {
  compartment_id = var.tenancy_ocid
  namespace      = local.namespace
  name           = var.state_bucket_name
  storage_tier   = "Standard"
  access_type    = "NoPublicAccess"
  versioning     = "Enabled"

  lifecycle {
    prevent_destroy = true
  }
}

# --- S3 access for the state backend ----------------------------------------------

resource "oci_identity_domains_user" "state_s3" {
  idcs_endpoint = var.identity_domain_url
  schemas = [
    "urn:ietf:params:scim:schemas:core:2.0:User",
    "urn:ietf:params:scim:schemas:oracle:idcs:extension:user:User",
    "urn:ietf:params:scim:schemas:oracle:idcs:extension:capabilities:User",
  ]
  user_name   = "tofu-state-s3"
  description = "Holds the S3 Customer Secret Key for the OpenTofu state bucket only"

  urnietfparamsscimschemasoracleidcsextensionuser_user {
    service_user = true
  }

  urnietfparamsscimschemasoracleidcsextensioncapabilities_user {
    can_use_customer_secret_keys     = true
    can_use_api_keys                 = false
    can_use_auth_tokens              = false
    can_use_console                  = false
    can_use_console_password         = false
    can_use_db_credentials           = false
    can_use_oauth2client_credentials = false
    can_use_smtp_credentials         = false
  }
}

resource "oci_identity_domains_customer_secret_key" "state_s3" {
  idcs_endpoint = var.identity_domain_url
  schemas       = ["urn:ietf:params:scim:schemas:oracle:idcs:customerSecretKey"]
  display_name  = "tofu-state"

  user {
    value = oci_identity_domains_user.state_s3.id
    ocid  = oci_identity_domains_user.state_s3.ocid
  }
}

resource "oci_identity_policy" "state_s3" {
  compartment_id = var.tenancy_ocid
  name           = "tofu-state-s3"
  description    = "State bucket access for the S3 key holder"
  statements = [
    "Allow any-user to read buckets in tenancy where all {request.user.id = '${oci_identity_domains_user.state_s3.ocid}', target.bucket.name = '${var.state_bucket_name}'}",
    "Allow any-user to manage objects in tenancy where all {request.user.id = '${oci_identity_domains_user.state_s3.ocid}', target.bucket.name = '${var.state_bucket_name}'}",
  ]
}

# --- GitHub OIDC to OCI ------------------------------------------------------------

resource "oci_identity_domains_user" "github_ci" {
  idcs_endpoint = var.identity_domain_url
  schemas = [
    "urn:ietf:params:scim:schemas:core:2.0:User",
    "urn:ietf:params:scim:schemas:oracle:idcs:extension:user:User",
  ]
  user_name   = "github-ci"
  description = "Impersonated by GitHub Actions through the identity propagation trust"

  urnietfparamsscimschemasoracleidcsextensionuser_user {
    service_user = true
  }
}

resource "oci_identity_domains_app" "github_oidc" {
  idcs_endpoint   = var.identity_domain_url
  schemas         = ["urn:ietf:params:scim:schemas:oracle:idcs:App"]
  display_name    = "github-oidc-exchange"
  description     = "Client for the GitHub OIDC to OCI token exchange. No admin role."
  active          = true
  client_type     = "confidential"
  is_oauth_client = true
  allowed_grants  = ["client_credentials"]

  based_on_template {
    value = "CustomWebAppTemplateId"
  }
}

resource "oci_identity_domains_identity_propagation_trust" "github" {
  idcs_endpoint       = var.identity_domain_url
  schemas             = ["urn:ietf:params:scim:schemas:oracle:idcs:IdentityPropagationTrust"]
  name                = "github-actions"
  description         = "GitHub Actions OIDC tokens for ${local.oidc_subject}"
  type                = "JWT"
  issuer              = "https://token.actions.githubusercontent.com"
  public_key_endpoint = "https://token.actions.githubusercontent.com/.well-known/jwks"
  active              = true
  oauth_clients       = [oci_identity_domains_app.github_oidc.name]
  allow_impersonation = true
  subject_type        = "User"

  # First matching rule wins; no match means the exchange is refused.
  impersonation_service_users {
    rule  = "sub eq ${local.oidc_subject}"
    value = oci_identity_domains_user.github_ci.id
    ocid  = oci_identity_domains_user.github_ci.ocid
  }
}

# Milestone 1 scope: what stacks/oci manages. Widen in the PR that needs it.
resource "oci_identity_policy" "github_ci" {
  compartment_id = var.tenancy_ocid
  name           = "github-ci"
  description    = "Permissions of the GitHub Actions service user"
  statements = [for s in [
    "read all-resources in tenancy",
    "manage instance-family in tenancy",
    "manage virtual-network-family in tenancy",
    "manage quota in tenancy",
    "manage usage-budgets in tenancy",
  ] : "Allow any-user to ${s} where request.user.id = '${oci_identity_domains_user.github_ci.ocid}'"]
}
