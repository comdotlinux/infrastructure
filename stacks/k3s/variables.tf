# Every identifier is sensitive: Digger posts plan output as public PR comments.

variable "state_passphrase" {
  description = "State and plan encryption passphrase, at least 32 random bytes (openssl rand -base64 32)."
  type        = string
  sensitive   = true
}

variable "kube_hostname" {
  description = "Tunnel hostname of the Kubernetes API (secret ARM1_KUBE_HOSTNAME); goes into the API server certificate."
  type        = string
  sensitive   = true

  validation {
    condition     = can(regex("^([a-z0-9]([a-z0-9-]*[a-z0-9])?\\.)+[a-z]{2,}$", var.kube_hostname))
    error_message = "kube_hostname must be a lower-case DNS name: is ARM1_KUBE_HOSTNAME set in the production environment?"
  }
}
