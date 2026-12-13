# Run once from the owner's laptop: the Cloudflare tunnel that carries GitHub webhooks
# to the Digger backend on micro-1, and the DNS record for it. No inbound port on
# micro-1 is opened; cloudflared connects outbound.
#
# Credentials: CLOUDFLARE_API_TOKEN in the environment (Account: Cloudflare Tunnel
# Edit, Zone: DNS Edit). State stays local (gitignored) and encrypted.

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
  # Everything else (web UI, /api, /tokens, /_internal) answers 404 at Cloudflare.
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
          service = "http_status:404"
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

data "cloudflare_zero_trust_tunnel_cloudflared_token" "digger" {
  account_id = var.cloudflare_account_id
  tunnel_id  = cloudflare_zero_trust_tunnel_cloudflared.digger.id
}

# Goes into TUNNEL_TOKEN in secrets.env on micro-1: tofu output -raw tunnel_token
output "tunnel_token" {
  value     = data.cloudflare_zero_trust_tunnel_cloudflared_token.digger.token
  sensitive = true
}
