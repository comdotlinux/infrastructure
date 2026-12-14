# The tunnel for authentik's public login page. A tunnel of its own: its token lives in
# the cluster (Secret cloudflared-authentik, by vm-env.sh authentik-secrets) and
# reaches only the authentik server Service, not SSH or the k3s API. No Access
# application: the login page is public and authentik does the authentication.
# The same tunnel carries the OIDC demo application of stacks/identity on a hostname
# of its own (milestone 2 step 6); authentik authenticates there too.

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

data "cloudflare_zero_trust_tunnel_cloudflared_token" "authentik" {
  account_id = var.cloudflare_account_id
  tunnel_id  = cloudflare_zero_trust_tunnel_cloudflared.authentik.id
}

# Sent to arm-1 on stdin by vm-env.sh authentik-secrets.
output "authentik_tunnel_token" {
  value     = data.cloudflare_zero_trust_tunnel_cloudflared_token.authentik.token
  sensitive = true
}
