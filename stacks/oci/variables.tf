# Every identifier is sensitive: Digger posts plan output as public PR comments.

variable "state_passphrase" {
  description = "State and plan encryption passphrase, at least 32 random bytes (openssl rand -base64 32)."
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
  description = "Tenancy OCID. All resources of this stack live in the root compartment."
  type        = string
  sensitive   = true
}

variable "arm_availability_domain" {
  description = "Availability domain name of arm-1."
  type        = string
  sensitive   = true
}

variable "micro_availability_domain" {
  description = "Availability domain name of micro-1."
  type        = string
  sensitive   = true
}

variable "budget_alert_email" {
  description = "Recipient of the budget alerts."
  type        = string
  sensitive   = true
}
