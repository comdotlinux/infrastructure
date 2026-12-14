# Every identifier is sensitive: Digger posts plan output as public PR comments.

variable "state_passphrase" {
  description = "State and plan encryption passphrase, at least 32 random bytes (openssl rand -base64 32)."
  type        = string
  sensitive   = true
}

# The first apply ran with false: the owner checked through a port-forward that the
# initial setup is closed and akadmin can log in (docs/authentik.md). Now true.
variable "tunnel_enabled" {
  description = "Run cloudflared (one replica) for the public login hostname. On; set false to take authentik off the internet."
  type        = bool
  default     = true
}
