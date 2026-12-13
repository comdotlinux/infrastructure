# Run once from the owner's laptop. Creates:
#   - the state bucket (Standard tier, versioned, private)
#   - a user that holds the S3 Customer Secret Key, limited to that bucket
#   - a service user that GitHub Actions impersonates after the OIDC token exchange
#   - the confidential app whose client id/secret authorises the token exchange
#   - the identity propagation trust: GitHub OIDC tokens for one repo + environment only
#   - IAM policies for both users
#   - the secret store: a shared vault with a software-protected master key
#   - a quota that forbids paid Virtual Private Vaults
#   - in backup.tf: the authentik backup bucket, its S3 key user and alarms

data "oci_objectstorage_namespace" "this" {
  compartment_id = var.tenancy_ocid
}

locals {
  namespace = data.oci_objectstorage_namespace.this.namespace
  # Exact `sub` claim of a GitHub job that declares `environment: <name>`.
  oidc_subject = "${var.github_oidc_subject_prefix}:environment:${var.github_environment}"
  # `aud` that scripts/oci-oidc-login.sh requests; GitHub's default audience is refused.
  oidc_audience = "oci-token-exchange"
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
    "urn:ietf:params:scim:schemas:oracle:idcs:extension:capabilities:User",
  ]
  user_name   = "tofu-state-s3"
  description = "Holds the S3 Customer Secret Key for the OpenTofu state bucket only"

  # Not a service user: Oracle refuses canUseCustomerSecretKeys on service users.
  # No password and no console capability, so nobody can sign in as it.
  name {
    family_name = "tofu-state-s3"
  }

  # The domain demands a primary email. `.invalid` (RFC 2606) can never receive
  # mail, so no password reset or activation link can reach anyone.
  emails {
    value   = "tofu-state-s3@example.invalid"
    type    = "work"
    primary = true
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

  # Oracle adds extension schemas and a recovery email on its own; without this
  # every plan shows a change.
  lifecycle {
    ignore_changes = [schemas, emails]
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

  # Oracle adds extension schemas on its own; without this every plan shows a change.
  lifecycle {
    ignore_changes = [schemas]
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
  # Oracle's token exchange doc authorises the client through the trust's
  # oauth_clients and lists no token-exchange grant for the app.
  allowed_grants = ["client_credentials"]

  based_on_template {
    value = "CustomWebAppTemplateId"
  }

  # Oracle adds extension schemas on its own; without this every plan shows a change.
  lifecycle {
    ignore_changes = [schemas]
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
  # A default read omits impersonation_service_users, which would plan as a change.
  attribute_sets      = ["all"]
  client_claim_name   = "aud"
  client_claim_values = [local.oidc_audience]

  # First matching rule wins; no match means the exchange is refused. The value is
  # unquoted, as in Oracle's examples (`"username" eq kafka*`, `sub eq *`).
  impersonation_service_users {
    rule  = "sub eq ${local.oidc_subject}"
    value = oci_identity_domains_user.github_ci.id
    ocid  = oci_identity_domains_user.github_ci.ocid
  }
}

# Milestone 1 scope: exactly what stacks/oci reads and updates, nothing it could use
# to create or delete. Every resource of that stack lives in the root compartment,
# and quotas and budgets are tenancy-level, so `in tenancy` is the narrowest scope;
# the resource types, permissions and target conditions do the narrowing. Secrets:
# only in the vault below, with its key. No object storage or IAM access. Widen in
# the pull request that needs it.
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
    # Secret store: this vault and its key only, and no secret named authentik-*
    # (bootstrap/arm-1/vm-env.sh writes those from the laptop). A request without a
    # secret name (listing; possibly creating) fails the name condition and is declined
    # (Oracle, "Conditions"); listing names and metadata stays possible through inspect.
    ["use vaults in tenancy", ", target.vault.id = '${oci_kms_vault.store.id}'"],
    ["use keys in tenancy", ", target.key.id = '${oci_kms_key.store.id}'"],
    ["inspect secrets in tenancy", ", target.vault.id = '${oci_kms_vault.store.id}'"],
    ["manage secrets in tenancy", ", target.vault.id = '${oci_kms_vault.store.id}', target.secret.name != /authentik-*/"],
    ["read secret-bundles in tenancy", ", target.vault.id = '${oci_kms_vault.store.id}', target.secret.name != /authentik-*/"],
  ] : "Allow any-user to ${s[0]} where all {request.user.id = '${oci_identity_domains_user.github_ci.ocid}'${s[1]}}"]
}

# --- Secret store ------------------------------------------------------------------
# Always Free: the shared vault type and software-protected keys. A Virtual Private
# Vault is billed per hour and HSM key versions beyond 20 are billed, so both values
# are fixed and checked at plan time. Destroy only schedules deletion; treat both as
# permanent.

resource "oci_kms_vault" "store" {
  compartment_id = var.tenancy_ocid
  display_name   = "secret-store"
  vault_type     = "DEFAULT"

  lifecycle {
    prevent_destroy = true
    postcondition {
      condition     = self.vault_type == "DEFAULT"
      error_message = "Only the free shared vault type DEFAULT is allowed."
    }
  }
}

resource "oci_kms_key" "store" {
  compartment_id      = var.tenancy_ocid
  display_name        = "secret-store"
  management_endpoint = oci_kms_vault.store.management_endpoint
  protection_mode     = "SOFTWARE"

  key_shape {
    algorithm = "AES"
    length    = 32
  }

  lifecycle {
    prevent_destroy = true
    postcondition {
      condition     = self.protection_mode == "SOFTWARE"
      error_message = "Only software-protected keys are allowed (HSM key versions beyond 20 are billed)."
    }
  }
}

resource "oci_limits_quota" "no_private_vault" {
  compartment_id = var.tenancy_ocid
  name           = "no-private-vault"
  description    = "Block paid Virtual Private Vaults"
  statements     = ["zero kms quota virtual-private-vault-count in tenancy"]
}
