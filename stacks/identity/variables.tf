# Every identifier is sensitive: Digger posts plan output as public PR comments. The
# hostnames, the API token and the client secrets come from Secrets (main.tf), not
# from variables.

variable "state_passphrase" {
  description = "State and plan encryption passphrase, at least 32 random bytes (openssl rand -base64 32)."
  type        = string
  sensitive   = true
}
