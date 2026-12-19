# Run once from the owner's laptop: the Cloudflare tunnel through which GitHub-hosted
# runners reach arm-1 (SSH now, the k3s API later), the DNS records for it, and the
# Cloudflare Access application that lets only one service token through. No inbound
# port on arm-1 is opened; cloudflared connects outbound. The same tunnel carries the
# owner's own SSH on a separate hostname behind a separate Access application (passkeys
# or email one-time PIN, owner only). In authentik.tf: the public tunnel of authentik, which
# cloudflared inside the cluster runs.
#
# Credentials: CLOUDFLARE_API_TOKEN in the environment (Account: Cloudflare Tunnel
# Edit, Access: Apps and Policies Edit, Access: Service Tokens Edit, Turnstile Edit;
# Zone: DNS Edit).
# State stays local (gitignored) and encrypted.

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
  description = "Zone of both hostnames. Bot Fight Mode must be off in it (docs/pipeline.md)."
  type        = string
  sensitive   = true
}

variable "ssh_hostname" {
  description = "Public hostname for SSH to arm-1 through the tunnel, for example ssh-arm.example.org."
  type        = string
  sensitive   = true
}

variable "kube_hostname" {
  description = "Public hostname for the k3s API of arm-1 through the tunnel, for example kube-arm.example.org."
  type        = string
  sensitive   = true
}

variable "owner_ssh_hostname" {
  description = "Public hostname for the owner's SSH to arm-1 through the tunnel, for example ssh-arm1.example.org. Not the CI hostname."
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

variable "auth_hostname" {
  description = "Public hostname of authentik, for example auth.example.org. Same zone; no Access application in front of it."
  type        = string
  sensitive   = true
}

variable "oidc_demo_hostname" {
  description = "Public hostname of the OIDC demo application of stacks/identity, for example oidc-demo.example.org. Same zone; through the authentik tunnel, no Access application."
  type        = string
  sensitive   = true
}

variable "pgadmin_hostname" {
  description = "Public hostname of pgAdmin of stacks/pgadmin, for example pgadmin.example.org. Same zone; through the authentik tunnel to Traefik, authentik forward-auth in front, no Access application."
  type        = string
  sensitive   = true
}

variable "team_name" {
  description = "Zero Trust team name (the <team> of <team>.cloudflareaccess.com); cloudflared checks the Access token against it."
  type        = string
  sensitive   = true
}

locals {
  # cloudflared itself also refuses a request without a valid Access token for this
  # application, so the hostnames stay closed if the application is removed or loosened.
  # It checks before handing the connection to an ssh:// or tcp:// origin
  # (cloudflared 2026.12.0 proxy/proxy.go, ProxyHTTP).
  require_access = {
    access = {
      required  = true
      team_name = var.team_name
      aud_tag   = [cloudflare_zero_trust_access_application.arm1.aud]
    }
  }
  require_owner_access = {
    access = {
      required  = true
      team_name = var.team_name
      aud_tag   = [cloudflare_zero_trust_access_application.owner_ssh.aud]
    }
  }
}

resource "cloudflare_zero_trust_tunnel_cloudflared" "arm1" {
  account_id = var.cloudflare_account_id
  name       = "arm-1-ci"
  config_src = "cloudflare"
}

resource "cloudflare_zero_trust_tunnel_cloudflared_config" "arm1" {
  account_id = var.cloudflare_account_id
  tunnel_id  = cloudflare_zero_trust_tunnel_cloudflared.arm1.id

  config = {
    ingress = [
      {
        hostname       = var.ssh_hostname
        service        = "ssh://localhost:22"
        origin_request = local.require_access
      },
      {
        # Nothing listens on 6443 until k3s is installed (stacks/k3s).
        hostname       = var.kube_hostname
        service        = "tcp://localhost:6443"
        origin_request = local.require_access
      },
      {
        # The owner's SSH (docs/ssh-access.md): own hostname, own Access application.
        hostname       = var.owner_ssh_hostname
        service        = "ssh://localhost:22"
        origin_request = local.require_owner_access
      },
      {
        service = "http_status:404"
      },
    ]
  }
}

resource "cloudflare_dns_record" "arm1" {
  # The keys, not the sensitive hostnames: for_each refuses sensitive values.
  for_each = toset(["ssh", "kube"])

  zone_id = var.cloudflare_zone_id
  name    = each.key == "ssh" ? var.ssh_hostname : var.kube_hostname
  type    = "CNAME"
  content = "${cloudflare_zero_trust_tunnel_cloudflared.arm1.id}.cfargotunnel.com"
  proxied = true
  ttl     = 1
  comment = "arm-1 ${each.key} for CI, via Cloudflare tunnel and Access"
}

# The CI credential. Revoking it in Zero Trust cuts CI off from arm-1 at once.
# Valid for one year: github-env.sh rotate-token replaces it.
resource "cloudflare_zero_trust_access_service_token" "ci" {
  account_id = var.cloudflare_account_id
  name       = "arm-1-ci"
  duration   = "8760h"

  lifecycle {
    create_before_destroy = true
  }
}

# Service Auth: only this service token, no identity-provider login, no bypass.
resource "cloudflare_zero_trust_access_policy" "ci" {
  account_id = var.cloudflare_account_id
  name       = "arm-1 CI service token only"
  decision   = "non_identity"

  include = [{
    service_token = {
      token_id = cloudflare_zero_trust_access_service_token.ci.id
    }
  }]
}

resource "cloudflare_zero_trust_access_application" "arm1" {
  account_id = var.cloudflare_account_id
  name       = "arm-1 CI"
  type       = "self_hosted"

  destinations = [
    { type = "public", uri = var.ssh_hostname },
    { type = "public", uri = var.kube_hostname },
  ]

  policies = [{
    id         = cloudflare_zero_trust_access_policy.ci.id
    precedence = 1
  }]

  # A refused request gets 401 instead of a redirect to a login page.
  service_auth_401_redirect = true
  app_launcher_visible      = false
  session_duration          = "1h"
}

# --- The owner's SSH (docs/ssh-access.md) --------------------------------------------
# Separate from the CI application, so that each can be revoked on its own and CI keeps
# its 401 answer and one-hour session.

resource "cloudflare_dns_record" "owner_ssh" {
  zone_id = var.cloudflare_zone_id
  name    = var.owner_ssh_hostname
  type    = "CNAME"
  content = "${cloudflare_zero_trust_tunnel_cloudflared.arm1.id}.cfargotunnel.com"
  proxied = true
  ttl     = 1
  comment = "arm-1 owner SSH, via Cloudflare tunnel and Access"
}

resource "cloudflare_zero_trust_access_policy" "owner_ssh" {
  account_id = var.cloudflare_account_id
  name       = "arm-1 owner SSH"
  decision   = "allow"

  include = [{
    email = {
      email = var.owner_email
    }
  }]
}

resource "cloudflare_zero_trust_access_application" "owner_ssh" {
  account_id = var.cloudflare_account_id
  name       = "arm-1 owner SSH"
  type       = "self_hosted"

  destinations = [
    { type = "public", uri = var.owner_ssh_hostname },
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

data "cloudflare_zero_trust_tunnel_cloudflared_token" "arm1" {
  account_id = var.cloudflare_account_id
  tunnel_id  = cloudflare_zero_trust_tunnel_cloudflared.arm1.id
}

# Sent to arm-1 on stdin by vm-env.sh cloudflared.
output "tunnel_token" {
  value     = data.cloudflare_zero_trust_tunnel_cloudflared_token.arm1.token
  sensitive = true
}

# Sent to the production environment by github-env.sh push.
output "ci_client_id" {
  value     = cloudflare_zero_trust_access_service_token.ci.client_id
  sensitive = true
}

output "ci_client_secret" {
  value     = cloudflare_zero_trust_access_service_token.ci.client_secret
  sensitive = true
}
