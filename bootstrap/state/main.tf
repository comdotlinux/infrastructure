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
  #checkov:skip=CKV_OCI_7:No consumer for object events; Events rules would add moving parts for nothing
  #checkov:skip=CKV_OCI_9:State is encrypted client-side by OpenTofu (aes_gcm) before upload; Oracle-managed key at rest suffices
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
  # Only what the s3 backend needs. OBJECT_DELETE is for the `use_lockfile` lock
  # object; on a versioned bucket it only adds a delete marker. No
  # OBJECT_VERSION_DELETE, so this key cannot destroy state history.
  statements = [
    "Allow any-user to {BUCKET_INSPECT, BUCKET_READ} in tenancy where all {request.user.id = '${oci_identity_domains_user.state_s3.ocid}', target.bucket.name = '${var.state_bucket_name}'}",
    "Allow any-user to {OBJECT_INSPECT, OBJECT_READ, OBJECT_CREATE, OBJECT_OVERWRITE, OBJECT_DELETE} in tenancy where all {request.user.id = '${oci_identity_domains_user.state_s3.ocid}', target.bucket.name = '${var.state_bucket_name}'}",
  ]
}

# --- GitHub OIDC to OCI ------------------------------------------------------------

resource "oci_identity_domains_user" "github_ci" {
  idcs_endpoint = var.identity_domain_url
  schemas = [
    "urn:ietf:params:scim:schemas:core:2.0:User",
    "urn:ietf:params:scim:schemas:oracle:idcs:extension:user:User",
    "urn:ietf:params:scim:schemas:oracle:idcs:extension:capabilities:User",
  ]
  user_name   = "github-ci"
  description = "Impersonated by GitHub Actions through the identity propagation trust"

  urnietfparamsscimschemasoracleidcsextensionuser_user {
    service_user = true
  }

  # Session tokens from the trust only: no persistent credential can be minted.
  urnietfparamsscimschemasoracleidcsextensioncapabilities_user {
    can_use_api_keys                 = false
    can_use_auth_tokens              = false
    can_use_console                  = false
    can_use_console_password         = false
    can_use_customer_secret_keys     = false
    can_use_db_credentials           = false
    can_use_oauth2client_credentials = false
    can_use_smtp_credentials         = false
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

# Milestone 1 scope: exactly what stacks/oci reads and updates, nothing it could use
# to create or delete. Every resource of that stack lives in the root compartment,
# and quotas and budgets are tenancy-level, so `in tenancy` is the narrowest scope;
# the resource types and permissions do the narrowing. No object storage, vault or
# IAM access. Widen in the pull request that needs it.
resource "oci_identity_policy" "github_ci" {
  compartment_id = var.tenancy_ocid
  name           = "github-ci"
  description    = "Permissions of the GitHub Actions service user"
  statements = [for s in [
    # Instances: read (incl. VNIC and volume attachments), update in place only.
    ["read instance-family in tenancy", ""],
    ["{INSTANCE_UPDATE} in tenancy", ""],
    # VCN, subnet, security list: read, update in place only.
    ["read virtual-network-family in tenancy", ""],
    ["{VCN_UPDATE, SUBNET_UPDATE, SECURITY_LIST_UPDATE} in tenancy", ""],
    # Quota policies: read and update, no create or delete.
    ["{QUOTA_INSPECT, QUOTA_READ, QUOTA_UPDATE} in tenancy", ""],
    # Budget and alert rules: everything except deleting them.
    ["manage usage-budgets in tenancy", ", request.operation != 'DeleteBudget', request.operation != 'DeleteAlertRule'"],
  ] : "Allow any-user to ${s[0]} where all {request.user.id = '${oci_identity_domains_user.github_ci.ocid}'${s[1]}}"]
}
