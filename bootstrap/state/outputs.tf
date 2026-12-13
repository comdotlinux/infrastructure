# Values for the GitHub Environment `production`. Read them locally with
# `tofu output -raw <name>` and paste them into `gh secret set`; never commit them.

output "s3_endpoint" {
  value     = "https://${local.namespace}.compat.objectstorage.${var.region}.oraclecloud.com"
  sensitive = true
}

output "s3_access_key_id" {
  value     = oci_identity_domains_customer_secret_key.state_s3.access_key
  sensitive = true
}

output "s3_secret_access_key" {
  value     = oci_identity_domains_customer_secret_key.state_s3.secret_key
  sensitive = true
}

output "oidc_client_id" {
  value     = oci_identity_domains_app.github_oidc.name
  sensitive = true
}

output "oidc_client_secret" {
  value     = oci_identity_domains_app.github_oidc.client_secret
  sensitive = true
}

output "vault_id" {
  value     = oci_kms_vault.store.id
  sensitive = true
}

output "vault_key_id" {
  value     = oci_kms_key.store.id
  sensitive = true
}

output "vault_management_endpoint" {
  value     = oci_kms_vault.store.management_endpoint
  sensitive = true
}

# The compartment of the vault, where bootstrap/arm-1/vm-env.sh creates its secrets.
output "vault_compartment_id" {
  value     = oci_kms_vault.store.compartment_id
  sensitive = true
}

# Sent to arm-1 by bootstrap/arm-1/vm-env.sh authentik-secrets, never to GitHub.

output "backup_s3_endpoint" {
  value     = "https://${local.namespace}.compat.objectstorage.${var.region}.oraclecloud.com"
  sensitive = true
}

output "backup_s3_region" {
  value     = var.region
  sensitive = true
}

output "backup_s3_access_key_id" {
  value     = oci_identity_domains_customer_secret_key.backup_s3.access_key
  sensitive = true
}

output "backup_s3_secret_access_key" {
  value     = oci_identity_domains_customer_secret_key.backup_s3.secret_key
  sensitive = true
}
