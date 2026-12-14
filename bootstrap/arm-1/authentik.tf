# The tunnel for authentik's public login page. A tunnel of its own: its token lives in
# the cluster (Secret cloudflared-authentik, by vm-env.sh authentik-secrets) and
# reaches only the authentik server Service, not SSH or the k3s API. No Access
# application: the login page is public and authentik does the authentication.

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

data "cloudflare_zero_trust_tunnel_cloudflared_token" "authentik" {
  account_id = var.cloudflare_account_id
  tunnel_id  = cloudflare_zero_trust_tunnel_cloudflared.authentik.id
}

# Sent to arm-1 on stdin by vm-env.sh authentik-secrets.
output "authentik_tunnel_token" {
  value     = data.cloudflare_zero_trust_tunnel_cloudflared_token.authentik.token
  sensitive = true
}
