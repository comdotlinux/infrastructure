# Digger access policy (OPA, Rego v1; Digger v0.6.157 embeds OPA v1.4.0).
# Evaluated by the Digger CLI as `data.digger.allow` with input fields
# user, organisation, teams, approvals, approval_teams, planPolicyViolations, action, project.
# Only the listed GitHub logins may plan or apply; everyone else is refused.
package digger

allowed_users := {"comdotlinux"}

default allow := false

allow if {
	input.user in allowed_users
	count(input.planPolicyViolations) == 0
}
