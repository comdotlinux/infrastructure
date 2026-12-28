#!/usr/bin/env bash
# Laptop only: create the backend's secrets.env on micro-1 without showing any value.
# The random secrets are generated on the VM; the tunnel token goes from the
# bootstrap/micro-1 output to the VM on stdin. Nothing is printed or stored locally.
#
#   $INFRA_CONFIG_DIR/micro-1.vars   also exports MICRO1_SSH (user@host of micro-1)
#
# Usage: bootstrap/micro-1/vm-env.sh init               create secrets.env (never overwrites)
#        bootstrap/micro-1/vm-env.sh copy-ui-password   web UI password to the clipboard
#        bootstrap/micro-1/vm-env.sh prepare-app        clear GITHUB_ORG, restart the backend
#        bootstrap/micro-1/vm-env.sh set-app            App values from the copied setup page
#        bootstrap/micro-1/vm-env.sh install-policy     access policy for the App's organisation
#        bootstrap/micro-1/vm-env.sh set-hostname       hostname from micro-1.vars, restart
#        bootstrap/micro-1/vm-env.sh deploy             copy compose.yml and the policy files
#                                                       from this checkout (clean, at
#                                                       origin/main), pull, then up -d
#                                                       --wait as a systemd job on the VM
#
# The GitHub App values stay empty until the App exists; see docs/pipeline.md.
set -euo pipefail

die() { echo "vm-env.sh: $*" >&2; exit 1; }

conf="${INFRA_CONFIG_DIR:-$HOME/.config/infrastructure}"
here="$(cd "$(dirname "$0")" && pwd)"
remote_dir='infrastructure/bootstrap/micro-1' # on the VM; deploy fills it, no clone needed

[[ -r "$conf/micro-1.vars" ]] || die "missing $conf/micro-1.vars"
# shellcheck source=/dev/null
source "$conf/micro-1.vars"
: "${MICRO1_SSH:?missing in micro-1.vars}" "${TF_VAR_digger_hostname:?missing in micro-1.vars}"

# Replaces the KEY=value lines read from stdin in secrets.env on the VM, keeps the old
# file as secrets.env.bak-<time> and restarts the backend. Values never appear in an
# argument list.
update_vm() {
  local remote
  # shellcheck disable=SC2016 # expanded by the remote shell
  remote='set -euo pipefail; umask 077; cd "$HOME/$0"
[[ -f secrets.env ]] || { echo "no secrets.env on the VM" >&2; exit 1; }
new=$(mktemp secrets.env.new.XXXXXX)
awk -F= "BEGIN { while ((getline l < \"/dev/stdin\") > 0) { split(l, f, \"=\"); set[f[1]] = l } }
  \$1 in set { if (!(\$1 in done)) print set[\$1]; done[\$1] = 1; next }
  { print }
  END { for (k in set) if (!(k in done)) print set[k] }" secrets.env >"$new"
ln secrets.env "secrets.env.bak-$(date +%Y%m%dT%H%M%S.%N)"
mv "$new" secrets.env
sudo docker compose --env-file secrets.env up -d'
  ssh -o ControlPath=none "$MICRO1_SSH" bash -c "$(printf '%q' "$remote")" "$remote_dir"
}

case ${1:-} in
  init)
    # Runs on the VM: $1 hostname, tunnel token on stdin. GITHUB_ORG stays empty: Digger
    # sends the App manifest to /organizations/<GITHUB_ORG>/..., a 404 for a user account.
    # shellcheck disable=SC2016 # expanded by the remote shell
    remote='set -euo pipefail; umask 077; cd "$HOME/$0"
[[ ! -e secrets.env ]] || { echo "secrets.env exists on the VM, not overwriting" >&2; exit 1; }
IFS= read -r token || true; [[ -n $token ]] || { echo "no tunnel token on stdin" >&2; exit 1; }
{
  printf "DIGGER_HOSTNAME=%s\nGITHUB_ORG=\n" "$1"
  printf "POSTGRES_PASSWORD=%s\n" "$(openssl rand -hex 32)"
  printf "BEARER_AUTH_TOKEN=%s\n" "$(openssl rand -base64 32)"
  printf "HTTP_BASIC_AUTH_USERNAME=admin\n"
  printf "HTTP_BASIC_AUTH_PASSWORD=%s\n" "$(openssl rand -hex 32)"
  printf "TUNNEL_TOKEN=%s\n" "$token"
  printf "GITHUB_APP_ID=\nGITHUB_APP_CLIENT_ID=\nGITHUB_APP_CLIENT_SECRET=\n"
  printf "GITHUB_APP_PRIVATE_KEY_BASE64=\n"
  printf "GITHUB_WEBHOOK_SECRET=%s\n" "$(openssl rand -hex 32)"
} >secrets.env
echo "created secrets.env on $(hostname), mode $(stat -c %a secrets.env)"'
    "$here/run.sh" output -raw tunnel_token |
      ssh -o ControlPath=none "$MICRO1_SSH" bash -c "$(printf '%q' "$remote")" \
        "$remote_dir" "$TF_VAR_digger_hostname"
    ;;
  copy-ui-password)
    # shellcheck disable=SC2029 # $remote_dir is meant to expand here
    ssh -o ControlPath=none "$MICRO1_SSH" \
      "sed -n 's/^HTTP_BASIC_AUTH_PASSWORD=//p' \"\$HOME/$remote_dir/secrets.env\"" |
      tr -d '\n' | wl-copy
    echo "web UI password is in the clipboard; user name: admin"
    ;;
  set-hostname)
    # After TF_VAR_digger_hostname changed and bootstrap/micro-1 was applied. The GitHub
    # App's webhook and callback URLs are changed by hand in the App's settings.
    printf 'DIGGER_HOSTNAME=%s\n' "$TF_VAR_digger_hostname" | update_vm
    echo "DIGGER_HOSTNAME set to $TF_VAR_digger_hostname on the VM, backend restarted"
    ;;
  prepare-app)
    # Secrets.env files written before GITHUB_ORG was left empty carry the owner's login.
    printf 'GITHUB_ORG=\n' | update_vm
    echo "GITHUB_ORG cleared on the VM, backend restarted"
    ;;
  set-app)
    # The result page of /github/exchange-code holds the App's secrets: never leave it
    # in the clipboard, not even when the page is refused.
    trap 'wl-copy --clear' EXIT
    page=" $(wl-paste --no-newline) " || die "clipboard is empty"
    value() { # label: the single token after it. An empty value leaves the next label
      # there, which fails: every label starts with gh- or contains ':', no value does.
      local re="[[:space:]]${1// /[[:space:]]+}[[:space:]]+([A-Za-z0-9+/=._-]+)[[:space:]]"
      [[ $page =~ $re && ${BASH_REMATCH[1]} != gh-* ]] && printf '%s' "${BASH_REMATCH[1]}"
    }
    lines=''
    for pair in GITHUB_APP_ID=gh-app-id: GITHUB_APP_CLIENT_ID=gh-app-client-id: \
      GITHUB_APP_CLIENT_SECRET=gh-app-client-secret: \
      'GITHUB_APP_PRIVATE_KEY_BASE64=gh-app-key-file Base64 encoded:' \
      GITHUB_WEBHOOK_SECRET=gh-webhook-secret:; do
      v=$(value "${pair#*=}") || die "no value after '${pair#*=}': select the whole result page, copy, retry"
      lines+="${pair%%=*}=$v"$'\n'
      case ${pair%%=*} in
        GITHUB_APP_ID) [[ $v =~ ^[0-9]+$ ]] || die "App id is not a number"; id=$v ;;
        GITHUB_APP_PRIVATE_KEY_BASE64)
          key=$(base64 -d <<<"$v" 2>/dev/null) || key=''
          [[ $key == -----BEGIN*-----END* ]] ||
            die "the private key is not a Base64 PEM key (incomplete copy?)" ;;
      esac
    done
    printf '%s' "$lines" | update_vm
    echo "GitHub App $id: values written to secrets.env on the VM, backend restarted"
    if [[ $page =~ https://github\.com/apps/([a-z0-9-]+)/installations/new ]]; then
      slug=${BASH_REMATCH[1]}
      echo "install it on this repository only: https://github.com/apps/$slug/installations/new"
      echo "then: bootstrap/micro-1/vm-env.sh install-policy"
      echo "      gh variable set DIGGER_APP_BOT --body '${slug}[bot]'"
    fi
    echo "done"
    ;;
  install-policy)
    # Runs on the VM: $0 directory. The SQL is the one in install-policy.sh.
    # shellcheck disable=SC2016 # expanded by the remote shell
    remote='set -euo pipefail; cd "$HOME/$0"
org=$(sudo docker compose --env-file secrets.env exec -T postgres psql -U digger -d digger -AtX -c "SELECT DISTINCT o.name FROM organisations o JOIN github_app_installation_links l ON l.organisation_id = o.id WHERE l.deleted_at IS NULL AND o.deleted_at IS NULL")
[[ $org =~ ^dggr-def-[0-9a-f]{8}$ ]] || { echo "need exactly one Digger organisation with a GitHub App installation, found: ${org:-none}" >&2; exit 1; }
sudo ./install-policy.sh "$org"
echo "organisation: $org"'
    ssh -o ControlPath=none "$MICRO1_SSH" bash -c "$(printf '%q' "$remote")" "$remote_dir"
    ;;
  deploy)
    # Only what the VM needs: compose.yml for the stack, install-policy.sh and
    # access-policy.rego for install-policy. compose.yml mounts no file; secrets.env
    # stays on the VM and is never touched. The files come from the verified commit
    # (git archive), not from the working tree.
    files=(compose.yml install-policy.sh access-policy.rego)
    git -C "$here" fetch -q origin main || die "git fetch origin main failed"
    dirty=$(git -C "$here" status --porcelain) || die "not a git checkout: $here"
    [[ -z $dirty ]] || die "local checkout is not clean, commit or stash first:"$'\n'"$dirty"
    # skip-worktree (S) or assume-unchanged (lower case) hide edits from git status
    hidden=$(git -C "$here" ls-files -v -- "${files[@]}" | grep -v '^H ' || true)
    [[ -z $hidden ]] || die "skip-worktree or assume-unchanged set, clear it first:"$'\n'"$hidden"
    head=$(git -C "$here" rev-parse HEAD)
    main=$(git -C "$here" rev-parse origin/main)
    [[ $head == "$main" ]] || die "HEAD ${head:0:12} is not origin/main ${main:0:12}"
    # `up` can replace the cloudflared container that carries this SSH session, and a
    # dropped session could stop compose before it starts the new one. So systemd runs
    # it on the VM, 3 s later so this session ends first, and the images are pulled
    # before anything stops.
    unit="micro1-deploy-$(date +%s)"
    # Runs on the VM: $0 directory, $1 unit, the tar archive of the files on stdin.
    # shellcheck disable=SC2016 # expanded by the remote shell
    remote='set -euo pipefail; mkdir -p "$HOME/$0"; cd "$HOME/$0"
[[ -f secrets.env ]] || { echo "no secrets.env on the VM" >&2; exit 1; }
tar -x -f - -C "$HOME/$0"
sudo docker compose --env-file secrets.env pull --quiet
sudo systemd-run --quiet --no-block --unit="$1" --service-type=oneshot --property=RemainAfterExit=yes --property="ExecStartPre=/bin/sleep 3" --working-directory="$PWD" docker compose --env-file secrets.env up -d --wait --wait-timeout 180'
    top=$(git -C "$here" rev-parse --show-toplevel)
    prefix=$(git -C "$here" rev-parse --show-prefix)
    git -C "$top" archive --format=tar "$main:${prefix%/}" "${files[@]}" |
      ssh -o ControlPath=none "$MICRO1_SSH" bash -c "$(printf '%q' "$remote")" "$remote_dir" "$unit"
    echo "restarting on micro-1 as $unit; SSH can be away for a moment"
    state=''
    for _ in {1..60}; do
      sleep 5
      # No answer while the tunnel restarts: ask again.
      state=$(ssh -n -o ControlPath=none -o ConnectTimeout=10 \
        -o ServerAliveInterval=5 -o ServerAliveCountMax=3 "$MICRO1_SSH" \
        systemctl show --property=ActiveState --value "$unit") || state=unreachable
      [[ $state == activating || $state == unreachable ]] || break
    done
    [[ $state == active ]] ||
      die "$unit on micro-1 is '$state', see: sudo journalctl -u $unit (no SSH: docs/ssh-access.md, break-glass)"
    # shellcheck disable=SC2016 # expanded by the remote shell
    remote='cd "$HOME/$0" && sudo docker compose --env-file secrets.env ps --format "table {{.Service}}\t{{.State}}\t{{.Status}}"'
    ssh -n -o ControlPath=none "$MICRO1_SSH" bash -c "$(printf '%q' "$remote")" "$remote_dir" ||
      echo "vm-env.sh: could not list the services" >&2
    echo "deployed ${head:0:12} to micro-1, all services running or healthy"
    ;;
  *) die "usage: $0 init | copy-ui-password | prepare-app | set-app | install-policy | set-hostname | deploy" ;;
esac
