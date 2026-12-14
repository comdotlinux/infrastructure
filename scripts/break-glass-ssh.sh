#!/usr/bin/env bash
# Laptop only: break-glass SSH for when the Cloudflare path to the VMs is down. Adds one
# ingress rule for TCP port 22 from the laptop's current public IPv4 address (/32) to
# the security list that both VMs share, or removes it again. The owner's OCI CLI
# session does the change (~/.local/bin/oci, profile DEFAULT, `oci session
# authenticate`); no state passphrase is needed.
#
#   $INFRA_CONFIG_DIR/bootstrap.vars   exports TF_VAR_tenancy_ocid and TF_VAR_region
#
# Usage: scripts/break-glass-ssh.sh open  [--yes]   add the rule for this laptop's IP
#        scripts/break-glass-ssh.sh close [--yes]   remove every break-glass rule
#
# Shows the exact rule change and asks before it writes, unless --yes. Running it again
# changes nothing. Only rules whose description is the marker below are ever removed;
# the rules of stacks/oci have no description. The write sends the whole rule list
# back with the etag it was read with (--if-match), so a change made in between fails
# instead of being overwritten.
#
# stacks/oci manages this security list: while a break-glass rule exists, its next
# plan shows the rule removed. Close before a pull request changes stacks/oci: the plan
# comment is public and would show the address (docs/ssh-access.md#break-glass).
set -euo pipefail

die() { echo "break-glass-ssh.sh: $*" >&2; exit 1; }
usage="usage: $0 open|close [--yes]"

conf="${INFRA_CONFIG_DIR:-$HOME/.config/infrastructure}"
list_name='Default Security List for primary' # display_name in stacks/oci/main.tf
subnet_name='public' # oci_core_subnet.public in stacks/oci/main.tf: both VMs are in it
marker='break-glass-ssh (scripts/break-glass-ssh.sh)'

mode=${1:-}
[[ $mode == open || $mode == close ]] || die "$usage"
shift
yes=no
for a in "$@"; do
  [[ $a == --yes ]] || die "$usage"
  yes=yes
done

[[ -r "$conf/bootstrap.vars" ]] || die "missing $conf/bootstrap.vars"
# shellcheck source=/dev/null
source "$conf/bootstrap.vars"
: "${TF_VAR_tenancy_ocid:?missing in bootstrap.vars}" "${TF_VAR_region:?missing in bootstrap.vars}"

oci="${OCI_CLI:-$HOME/.local/bin/oci}" # the test points this at a stub
export OCI_CLI_PROFILE="${OCI_CLI_PROFILE:-DEFAULT}" OCI_CLI_AUTH=security_token
[[ -x $oci ]] || die "no OCI CLI at $oci (set OCI_CLI)"
"$oci" session validate --local </dev/null >/dev/null 2>&1 ||
  die "no valid OCI CLI session for profile $OCI_CLI_PROFILE: run '$oci session authenticate', then this again"

# Found through the VMs' subnet, not by name: the tenancy has a second, unmanaged VCN
# whose security list has the same name.
subnets=$("$oci" network subnet list --region "$TF_VAR_region" --compartment-id "$TF_VAR_tenancy_ocid" \
  --display-name "$subnet_name" --lifecycle-state AVAILABLE --all </dev/null) ||
  die "cannot list the subnets"
id=$(printf '%s' "$subnets" | python3 -I -c 'import json, sys
name = sys.argv[1]
t = sys.stdin.read()
subnets = [s for s in (json.loads(t)["data"] if t.strip() else [])
           if s.get("display-name") == name and s.get("lifecycle-state") == "AVAILABLE"]
if len(subnets) != 1:
    sys.exit(f"need exactly one AVAILABLE subnet named {name!r}, found {len(subnets)}")
lists = subnets[0].get("security-list-ids") or []
if len(lists) != 1:
    sys.exit(f"need exactly one security list on subnet {name!r}, found {len(lists)}")
print(lists[0])' "$subnet_name") || die "security list not found"

ip=''
if [[ $mode == open ]]; then
  # Cloudflare's trace endpoint over IPv4, past any proxy: the address Oracle sees when
  # this laptop connects. Through WARP it would be a Cloudflare address, not this line's.
  trace=$(curl -4 -fsS --noproxy '*' --max-time 10 https://1.1.1.1/cdn-cgi/trace) ||
    die "cannot find this laptop's public IPv4 address"
  grep -qx 'warp=off' <<<"$trace" || die "WARP is on (or not reported): turn it off, then run this again"
  ip=$(sed -n 's/^ip=//p' <<<"$trace")
fi

current=$("$oci" network security-list get --region "$TF_VAR_region" --security-list-id "$id" </dev/null) ||
  die "cannot read the security list"

# Prints the etag and the new ingress rules (one JSON line each) on stdout, the change on
# stderr. Exit 3: nothing to change.
plan=$(printf '%s' "$current" | python3 -I -c 'import ipaddress, json, re, sys
mode, ip, marker, list_name = sys.argv[1:5]
doc = json.loads(sys.stdin.read())
etag = doc.get("etag")
if not etag:
    sys.exit("the security list came without an etag")
if doc["data"].get("display-name") != list_name:
    sys.exit(f"the subnet\u0027s security list is not named {list_name!r}")
rules = doc["data"]["ingress-security-rules"]
mine = [r for r in rules if r.get("description") == marker]
kept = [r for r in rules if r.get("description") != marker]
if mode == "open":
    try:
        ipaddress.IPv4Address(ip)
    except ValueError:
        sys.exit(f"not an IPv4 address: {ip!r}")
    src = ip + "/32"
    if any(r.get("source") == src for r in mine):
        print(f"a break-glass rule for {src} exists already, nothing to change", file=sys.stderr)
        sys.exit(3)
    new = {"description": marker, "is-stateless": False, "protocol": "6", "source": src,
           "source-type": "CIDR_BLOCK", "tcp-options": {"destination-port-range": {"max": 22, "min": 22}}}
    after = rules + [new]
    change = [("add", new)]
else:
    if not mine:
        print("no break-glass rule, nothing to change", file=sys.stderr)
        sys.exit(3)
    after = kept
    change = [("remove", r) for r in mine]
assert [r for r in after if r.get("description") != marker] == kept, "managed rules changed"
for verb, r in change:
    print(f"{verb}: {json.dumps(r, sort_keys=True)}", file=sys.stderr)
print(f"ingress rules: {len(rules)} before, {len(after)} after; all other rules unchanged", file=sys.stderr)
def camel(o):  # the CLI takes the API model names: isStateless, tcpOptions, ...
    if isinstance(o, dict):
        return {re.sub(r"-([a-z])", lambda m: m.group(1).upper(), k): camel(v) for k, v in o.items() if v is not None}
    return [camel(v) for v in o] if isinstance(o, list) else o
print(etag)
print(json.dumps(camel(after), separators=(",", ":")))' "$mode" "$ip" "$marker" "$list_name") || {
  [[ $? == 3 ]] && exit 0
  die "nothing changed"
}
etag=${plan%%$'\n'*}
rules=${plan#*$'\n'}

if [[ $yes != yes ]]; then
  read -r -p "change the security list as shown? [y/N] " answer || answer=''
  [[ $answer == y || $answer == yes ]] || die "nothing changed"
fi

"$oci" network security-list update --region "$TF_VAR_region" --security-list-id "$id" \
  --ingress-security-rules "$rules" --if-match "$etag" --force </dev/null >/dev/null ||
  die "update failed (changed in between? run again)"

if [[ $mode == open ]]; then
  echo "port 22 open for $ip/32 on both VMs. Close it with: just break-glass-close"
  echo "until then, no pull request that changes stacks/oci: its public plan would show this address"
else
  echo "break-glass rules removed"
fi
