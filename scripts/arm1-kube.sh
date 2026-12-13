#!/usr/bin/env bash
# Opens the k3s API on arm-1 to the rest of this GitHub job, through the arm-1-ci
# tunnel and Access. For the Digger job of stacks that use the cluster
# (digger_workflow.yml). Needs cloudflared and arm1-ssh.sh on PATH.
#
# Environment (production environment secrets; the service token under the names
# cloudflared reads):
#   ARM1_KUBE_HOSTNAME            tunnel hostname of the Kubernetes API
#   TUNNEL_SERVICE_TOKEN_ID       Access service token client id
#   TUNNEL_SERVICE_TOKEN_SECRET   Access service token client secret
#   ARM1_SSH_*                    what arm1-ssh.sh reads
#   RUNNER_TEMP, GITHUB_ENV       set by GitHub Actions
#
# 1. Starts `cloudflared access tcp` in the background: 127.0.0.1:6443 on the runner
#    to the API server on arm-1. It lives until the job ends. The listener must be
#    cloudflared's.
# 2. Copies /etc/rancher/k3s/k3s.yaml over arm1-ssh.sh into $RUNNER_TEMP/kubeconfig
#    (mode 600). Its server is already https://127.0.0.1:6443, and the API
#    certificate is valid for 127.0.0.1 (tls-san), so it is used unchanged, with CA
#    verification. The script fails unless the file holds only the keys k3s writes,
#    in block style, with exactly that server and a CA.
# 3. Puts KUBECONFIG and KUBE_CONFIG_PATH (the path, never the content) into
#    $GITHUB_ENV for the later steps.
#
# Nothing it prints names the host or shows the kubeconfig: cloudflared and ssh
# messages go to $RUNNER_TEMP/arm1-kube.log, which is never printed.
set -euo pipefail

die() { echo "arm1-kube.sh: $*" >&2; exit 1; }

for v in ARM1_KUBE_HOSTNAME TUNNEL_SERVICE_TOKEN_ID TUNNEL_SERVICE_TOKEN_SECRET RUNNER_TEMP GITHUB_ENV; do
  [[ -n ${!v:-} ]] || die "$v is not set"
done
command -v cloudflared >/dev/null || die "cloudflared is not on PATH"
command -v arm1-ssh.sh >/dev/null || die "arm1-ssh.sh is not on PATH"

port=6443
server="https://127.0.0.1:$port"
kubeconfig="$RUNNER_TEMP/kubeconfig"
log="$RUNNER_TEMP/arm1-kube.log"

listening() { (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null; }
listening && die "port $port on the runner is already in use"

# cloudflared reads the service token from its environment, never from arguments.
# The SSH private key is not passed on to it.
env -u ARM1_SSH_PRIVATE_KEY nohup cloudflared access tcp --hostname "$ARM1_KUBE_HOSTNAME" \
  --url "127.0.0.1:$port" </dev/null >>"$log" 2>&1 &
pid=$!
for _ in $(seq 30); do
  listening && break
  kill -0 "$pid" 2>/dev/null || die "cloudflared stopped (its messages stay in \$RUNNER_TEMP)"
  sleep 1
done
listening || die "cloudflared is not listening on 127.0.0.1:$port after 30 seconds"
# The listener must be cloudflared's, not another process's.
kill -0 "$pid" 2>/dev/null || die "cloudflared stopped (its messages stay in \$RUNNER_TEMP)"

umask 077
arm1-ssh.sh 'sudo -n cat /etc/rancher/k3s/k3s.yaml' >"$kubeconfig" 2>>"$log" ||
  die "could not read the kubeconfig over SSH (its messages stay in \$RUNNER_TEMP)"

# Only the block-style keys k3s writes: a key such as exec, auth-provider, token,
# proxy-url, tls-server-name or a file path form would make client-go in the helm
# provider run a program or weaken TLS on this runner, next to the job's secrets.
# Every line must be `[- ]key:` with an allowed key; no flow style ({ or [, except
# `preferences: {}`), quotes, tabs, anchors, aliases, tags or block scalars. Prints
# only a line number, never file content.
# Printable ASCII and newlines only first: YAML also breaks lines at CR, NEL, LS and
# PS, which awk would read as part of one line.
LC_ALL=C grep -q '[^ -~]' "$kubeconfig" && die "the kubeconfig has a byte outside printable ASCII"
bad=$(awk '
  BEGIN {
    n = split("apiVersion kind clusters cluster server certificate-authority-data name " \
      "contexts context user users current-context preferences " \
      "client-certificate-data client-key-data", k, " ")
    for (i = 1; i <= n; i++) ok[k[i]] = 1
  }
  $0 == "preferences: {}" { next }
  /[][{}"'\''\t&*!|>%@`#]/ { print NR; exit }
  {
    line = $0
    sub(/^ *(- )?/, "", line)
    if (line !~ /^[a-z][a-zA-Z-]*:( |$)/) { print NR; exit }
    sub(/:.*/, "", line)
    if (!(line in ok)) { print NR; exit }
  }' "$kubeconfig")
[[ -z $bad ]] || die "the kubeconfig has a key or form that k3s does not write (line $bad)"

# One cluster, at the local listener, with a CA.
[[ $(grep -c '^ *server: ' "$kubeconfig") == 1 ]] || die "the kubeconfig must have exactly one server"
grep -qxF "    server: $server" "$kubeconfig" || die "the kubeconfig's server is not $server"
grep -q '^    certificate-authority-data: ' "$kubeconfig" || die "the kubeconfig has no certificate-authority-data"

printf 'KUBECONFIG=%s\nKUBE_CONFIG_PATH=%s\n' "$kubeconfig" "$kubeconfig" >>"$GITHUB_ENV"
echo "arm1-kube.sh: Kubernetes API on 127.0.0.1:$port, kubeconfig in \$RUNNER_TEMP"
