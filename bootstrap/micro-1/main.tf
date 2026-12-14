# Run once from the owner's laptop: the Cloudflare tunnel that carries GitHub webhooks
# to the Digger backend on micro-1, and the DNS record for it. The same tunnel carries
# the owner's own SSH on a second hostname behind a Cloudflare Access application
# (passkeys or email one-time PIN, owner only). No inbound port on micro-1 is opened;
# cloudflared connects outbound.
#
# Credentials: CLOUDFLARE_API_TOKEN in the environment (Account: Cloudflare Tunnel
# Edit, Access: Apps and Policies Edit; Zone: DNS Edit). State stays local (gitignored)
# and encrypted.

terraform {
  required_version = "~> 1.13.0"

  required_providers {
    cloudflare = {
      source  = "cloudflare/cloudflare"
      version = "5.30.0"
    }
  }

  encryption {
    key_provider "pbkdf2" "main" {
      passphrase = var.state_passphrase
    }
    method "aes_gcm" "main" {
      keys = key_provider.pbkdf2.main
    }
    state {
      method   = method.aes_gcm.main
      enforced = true
    }
    plan {
      method   = method.aes_gcm.main
      enforced = true
    }
  }
}

provider "cloudflare" {}

variable "state_passphrase" {
  description = "Encryption passphrase for this bootstrap state, at least 32 random bytes (openssl rand -base64 32)."
  type        = string
  sensitive   = true
}

variable "cloudflare_account_id" {
  type      = string
  sensitive = true
}

variable "cloudflare_zone_id" {
  type      = string
  sensitive = true
}

variable "digger_hostname" {
  description = "Public hostname of the Digger backend, for example digger.example.org."
  type        = string
}

variable "ssh_hostname" {
  description = "Public hostname for the owner's SSH to micro-1 through the tunnel, for example ssh-micro1.example.org. Same zone."
  type        = string
  sensitive   = true
}

variable "owner_idp_ids" {
  description = "Access identity provider ids allowed for owner SSH: passkeys first, one-time PIN as fallback; never a third-party IdP (Google, Apple, OIDC) (docs/ssh-access.md)."
  type        = list(string)
  sensitive   = true

  validation {
    condition     = length(var.owner_idp_ids) >= 1 && alltrue([for id in var.owner_idp_ids : can(regex("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$", id))])
    error_message = "owner_idp_ids needs at least one id, each a UUID."
  }
}

variable "owner_email" {
  description = "The only email address the owner's Access policy lets in (one-time PIN login)."
  type        = string
  sensitive   = true
}

variable "team_name" {
  description = "Zero Trust team name (the <team> of <team>.cloudflareaccess.com); cloudflared checks the Access token against it."
  type        = string
  sensitive   = true
}

variable "enable_github_app_setup" {
  description = "Route the GitHub App setup paths (/github/setup, /github/exchange-code, /github/callback) to the backend. Set to true only while creating or installing the GitHub App, then back to false."
  type        = bool
  default     = false
}

locals {
  # Paths that cloudflared forwards (Go regular expressions on the URL path), from the
  # routes in Digger v0.6.157 backend/bootstrap/main.go:
  #   /github/webhook  GitHub App webhook
  #   /repos/, /orgs/  Digger CLI on the runner: policies, job status, project reports
  # Everything else (web UI, /api, /tokens, /_internal) answers 403 at Cloudflare.
  # The /repos/ and /orgs/ prefixes also carry the admin PUT routes for policies; those
  # still need the admin bearer token.
  runtime_paths = "^/(github/webhook$|repos/|orgs/)"
  setup_paths   = "^/github/(setup|exchange-code|callback)$"
}

resource "cloudflare_zero_trust_tunnel_cloudflared" "digger" {
  account_id = var.cloudflare_account_id
  name       = "micro-1-digger"
  config_src = "cloudflare"
}

resource "cloudflare_zero_trust_tunnel_cloudflared_config" "digger" {
  account_id = var.cloudflare_account_id
  tunnel_id  = cloudflare_zero_trust_tunnel_cloudflared.digger.id

  config = {
    ingress = concat(
      var.enable_github_app_setup ? [{
        hostname = var.digger_hostname
        path     = local.setup_paths
        service  = "http://web:3000"
      }] : [],
      [
        {
          hostname = var.digger_hostname
          path     = local.runtime_paths
          service  = "http://web:3000"
        },
        {
          # The owner's SSH (docs/ssh-access.md). cloudflared runs in a container:
          # host.docker.internal is the host (extra_hosts in compose.yml). cloudflared
          # also refuses a request without a valid Access token for this application.
          hostname = var.ssh_hostname
          service  = "ssh://host.docker.internal:22"
          origin_request = {
            access = {
              required  = true
              team_name = var.team_name
              aud_tag   = [cloudflare_zero_trust_access_application.owner_ssh.aud]
            }
          }
        },
        {
          service = "http_status:403"
        },
      ],
    )
  }
}

resource "cloudflare_dns_record" "digger" {
  zone_id = var.cloudflare_zone_id
  name    = var.digger_hostname
  type    = "CNAME"
  content = "${cloudflare_zero_trust_tunnel_cloudflared.digger.id}.cfargotunnel.com"
  proxied = true
  ttl     = 1
  comment = "Digger backend on micro-1, via Cloudflare tunnel"
}

resource "cloudflare_dns_record" "owner_ssh" {
  zone_id = var.cloudflare_zone_id
  name    = var.ssh_hostname
  type    = "CNAME"
  content = "${cloudflare_zero_trust_tunnel_cloudflared.digger.id}.cfargotunnel.com"
  proxied = true
  ttl     = 1
  comment = "micro-1 owner SSH, via Cloudflare tunnel and Access"
}

resource "cloudflare_zero_trust_access_policy" "owner_ssh" {
  account_id = var.cloudflare_account_id
  name       = "micro-1 owner SSH"
  decision   = "allow"

  include = [{
    email = {
      email = var.owner_email
    }
  }]
}

resource "cloudflare_zero_trust_access_application" "owner_ssh" {
  account_id = var.cloudflare_account_id
  name       = "micro-1 owner SSH"
  type       = "self_hosted"

  destinations = [
    { type = "public", uri = var.ssh_hostname },
  ]

  policies = [{
    id         = cloudflare_zero_trust_access_policy.owner_ssh.id
    precedence = 1
  }]

  # Passkeys and one-time PIN. Auto redirect needs exactly one IdP; with two, Cloudflare
  # shows a chooser page.
  allowed_idps              = var.owner_idp_ids
  auto_redirect_to_identity = length(var.owner_idp_ids) == 1

  app_launcher_visible = false
  session_duration     = "24h"
}

data "cloudflare_zero_trust_tunnel_cloudflared_token" "digger" {
  account_id = var.cloudflare_account_id
  tunnel_id  = cloudflare_zero_trust_tunnel_cloudflared.digger.id
}

# Goes into TUNNEL_TOKEN in secrets.env on micro-1: tofu output -raw tunnel_token
output "tunnel_token" {
  value     = data.cloudflare_zero_trust_tunnel_cloudflared_token.digger.token
  sensitive = true
}
