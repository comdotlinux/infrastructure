variable "state_passphrase" {
  description = "Encryption passphrase for this bootstrap state, at least 32 random bytes (openssl rand -base64 32)."
  type        = string
  sensitive   = true
}

variable "oci_profile" {
  description = "OCI config profile with a session token."
  type        = string
  default     = "DEFAULT"
}

variable "region" {
  description = "OCI region identifier."
  type        = string
  sensitive   = true
}

variable "tenancy_ocid" {
  description = "Tenancy OCID (root compartment)."
  type        = string
  sensitive   = true
}

variable "identity_domain_url" {
  description = "URL of the identity domain that holds the service users, the app and the trust."
  type        = string
  sensitive   = true
}

variable "state_bucket_name" {
  description = "Name of the Object Storage bucket for OpenTofu state."
  type        = string
}

variable "github_repository" {
  description = "owner/name of the GitHub repository whose workflow may log in to OCI."
  type        = string
}

variable "github_environment" {
  description = "GitHub Environment the workflow job must run in."
  type        = string
  default     = "production"
}
