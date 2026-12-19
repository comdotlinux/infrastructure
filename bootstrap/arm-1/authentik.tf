# The tunnel for authentik's public login page. A tunnel of its own: its token lives in
# the cluster (Secret cloudflared-authentik, by vm-env.sh authentik-secrets) and
# reaches only the authentik server Service, not SSH or the k3s API. No Access
# application: the login page is public and authentik does the authentication.
# The same tunnel carries the OIDC demo application of stacks/identity on a hostname
# of its own (milestone 2 step 6); authentik authenticates there too.
# pgAdmin (stacks/pgadmin) also comes through this tunnel, to Traefik rather than a
# Service: Traefik's forward-auth middleware sends each request to the authentik
# embedded outpost first, and sign-in happens on the authentik hostname.

resource "cloudflare_zero_trust_tunnel_cloudflared" "authentik" {
  account_id = var.cloudflare_account_id
  name       = "authentik"
  config_src = "cloudflare"
}

resource "cloudflare_zero_trust_tunnel_cloudflared_config" "authentik" {
  account_id = var.cloudflare_account_id
  tunnel_id  = cloudflare_zero_trust_tunnel_cloudflared.authentik.id

  config = {
    ingress = [
      {
        # The Service of the authentik Helm release in stacks/authentik.
        hostname = var.auth_hostname
        service  = "http://authentik-server.authentik.svc.cluster.local:80"
      },
      {
        # The OIDC demo application's Service in stacks/identity (namespace oidc-demo).
        hostname = var.oidc_demo_hostname
        service  = "http://oidc-demo.oidc-demo.svc.cluster.local:9009"
      },
      {
        # Traefik in k3s; IngressRoutes of stacks/pgadmin route to the outpost and pgAdmin.
        hostname = var.pgadmin_hostname
        service  = "http://traefik.kube-system.svc.cluster.local:80"
      },
      {
        service = "http_status:404"
      },
    ]
  }
}

resource "cloudflare_dns_record" "authentik" {
  zone_id = var.cloudflare_zone_id
  name    = var.auth_hostname
  type    = "CNAME"
  content = "${cloudflare_zero_trust_tunnel_cloudflared.authentik.id}.cfargotunnel.com"
  proxied = true
  ttl     = 1
  comment = "authentik, via Cloudflare tunnel"
}

resource "cloudflare_dns_record" "oidc_demo" {
  zone_id = var.cloudflare_zone_id
  name    = var.oidc_demo_hostname
  type    = "CNAME"
  content = "${cloudflare_zero_trust_tunnel_cloudflared.authentik.id}.cfargotunnel.com"
  proxied = true
  ttl     = 1
  comment = "OIDC demo application, via the authentik Cloudflare tunnel"
}

resource "cloudflare_dns_record" "pgadmin" {
  zone_id = var.cloudflare_zone_id
  name    = var.pgadmin_hostname
  type    = "CNAME"
  content = "${cloudflare_zero_trust_tunnel_cloudflared.authentik.id}.cfargotunnel.com"
  proxied = true
  ttl     = 1
  comment = "pgAdmin, via the authentik Cloudflare tunnel"
}

data "cloudflare_zero_trust_tunnel_cloudflared_token" "authentik" {
  account_id = var.cloudflare_account_id
  tunnel_id  = cloudflare_zero_trust_tunnel_cloudflared.authentik.id
}

# Sent to arm-1 on stdin by vm-env.sh authentik-secrets.
output "authentik_tunnel_token" {
  value     = data.cloudflare_zero_trust_tunnel_cloudflared_token.authentik.token
  sensitive = true
}

# Cloudflare Turnstile in front of the login: stacks/identity binds a captcha stage with
# this widget before the login buttons and the admin-login form (docs/identity.md).
# Managed mode: Cloudflare shows a checkbox only when its signals are unsure. Free plan:
# up to 20 widgets, 10 hostnames each, unlimited challenges.
resource "cloudflare_turnstile_widget" "authentik" {
  account_id = var.cloudflare_account_id
  name       = "authentik login"
  domains    = [var.auth_hostname]
  mode       = "managed"
  region     = "world"

  # A replacement makes new keys and breaks every login until turnstile-secrets and
  # stacks/identity run again. Removing the block (rollback) still destroys it.
  lifecycle {
    prevent_destroy = true
  }
}

# Both sent to arm-1 on stdin by vm-env.sh turnstile-secrets. In Cloudflare provider v5
# the widget's id is the site key and is not sensitive, so the laptop's plan and apply
# output shows it; that is fine, the key is public in the login page. The outputs are
# sensitive anyway, like every other output here.
output "authentik_turnstile_site_key" {
  value     = cloudflare_turnstile_widget.authentik.sitekey
  sensitive = true
}

output "authentik_turnstile_secret_key" {
  value     = cloudflare_turnstile_widget.authentik.secret
  sensitive = true
}
