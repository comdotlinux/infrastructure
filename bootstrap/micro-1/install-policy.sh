#!/usr/bin/env bash
# Installs access-policy.rego as the organisation-wide Digger access policy.
# Run ON micro-1, from this directory, after the GitHub App is installed:
#   sudo ./install-policy.sh <digger organisation name>
#
# Which organisation: installing the GitHub App creates an organisation named
# `dggr-def-<8 hex>` (Digger v0.6.157, backend/controllers/github_callback.go), and every
# job of this repository runs in it. The CLI reads the access policy of that
# organisation and allows everything when there is none (libs/policy/policy.go,
# DefaultAccessPolicy). Find the name with:
#   sudo docker compose --env-file secrets.env exec -T postgres psql -U digger -d digger -c "SELECT o.name
#     FROM organisations o JOIN github_app_installation_links l ON l.organisation_id = o.id
#     WHERE l.deleted_at IS NULL AND o.deleted_at IS NULL"
# The name also appears as `backend_organisation_hostname` in a Digger job's spec.
#
# Why SQL and not the backend API: with HTTP_BASIC_AUTH the admin bearer token is bound
# to the default organisation `digger` (backend/middleware/basic.go), and
# PUT /orgs/<other organisation>/access-policy answers 403.
set -euo pipefail

org="${1:?usage: $0 <digger organisation name, dggr-def-...>}"
cd "$(dirname "$0")"

# --env-file: compose.yml requires POSTGRES_PASSWORD even for exec.
docker compose --env-file secrets.env exec -T postgres psql -U digger -d digger -v ON_ERROR_STOP=1 -q \
  -v org="$org" -v policy="$(<access-policy.rego)" <<'SQL'
BEGIN;
-- Only an organisation linked to a GitHub App installation; \gset fails on no row.
SELECT o.id AS org_id FROM organisations o
  JOIN github_app_installation_links l ON l.organisation_id = o.id
  WHERE o.name = :'org' AND o.deleted_at IS NULL AND l.deleted_at IS NULL
  LIMIT 1 \gset
UPDATE policies SET policy = :'policy', updated_at = now()
  WHERE organisation_id = :org_id AND type = 'access'
    AND repo_id IS NULL AND project_id IS NULL AND deleted_at IS NULL;
INSERT INTO policies (created_at, updated_at, organisation_id, type, policy)
  SELECT now(), now(), :org_id, 'access', :'policy'
  WHERE NOT EXISTS (SELECT 1 FROM policies WHERE organisation_id = :org_id
    AND type = 'access' AND repo_id IS NULL AND project_id IS NULL AND deleted_at IS NULL);
COMMIT;
SELECT o.name AS organisation, p.type, p.updated_at FROM policies p
  JOIN organisations o ON o.id = p.organisation_id
  WHERE o.id = :org_id AND p.type = 'access' AND p.deleted_at IS NULL;
SQL
