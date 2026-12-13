# Digger access policy (OPA). Digger v0.6.157 embeds OPA v1.4.0 but loads policies
# through the v0 API, which parses Rego v0: `import rego.v1` is what makes `if` and `in`
# keywords there. Without it the CLI stops with rego_parse_error.
# Evaluated by the Digger CLI as `data.digger.allow` with input fields
# user, organisation, teams, approvals, approval_teams, planPolicyViolations, action, project.
# Only the listed GitHub logins may plan or apply; everyone else is refused.
package digger

import rego.v1

allowed_users := {"comdotlinux"}

default allow := false

allow if {
	input.user in allowed_users
	not has_plan_violations
}

# planPolicyViolations is null when there are none; count(null) is undefined, not 0.
has_plan_violations if count(input.planPolicyViolations) > 0
