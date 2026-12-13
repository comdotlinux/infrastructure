# Every identifier is sensitive: Digger posts plan output as public PR comments.

variable "state_passphrase" {
  description = "State and plan encryption passphrase, at least 32 random bytes (openssl rand -base64 32)."
  type        = string
  sensitive   = true
}

# false on the first apply: authentik runs without its public tunnel until the owner
# has checked, through a port-forward, that the initial setup is closed and akadmin
# can log in (docs/authentik.md). A second pull request sets the default to true.
variable "tunnel_enabled" {
  description = "Run cloudflared (one replica) for the public login hostname."
  type        = bool
  default     = false
}
