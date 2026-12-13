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
#    verification. The script fails unless the file has exactly the layout k3s
#    writes, plain values, that server and a CA.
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
# The log and the kubeconfig are readable by this user only.
umask 077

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

arm1-ssh.sh 'sudo -n cat /etc/rancher/k3s/k3s.yaml' >"$kubeconfig" 2>>"$log" ||
  die "could not read the kubeconfig over SSH (its messages stay in \$RUNNER_TEMP)"

# The layout k3s v1.37 writes: clientaccess.WriteClientKubeConfig
# (pkg/clientaccess/kubeconfig.go) through client-go's clientcmd.WriteToFile, keys in
# sorted order, no `preferences`; confirmed against arm-1's k3s.yaml (key names only)
# on 2026-12-13. Each line reduced to its indentation, `- ` and key must give exactly
# this. Any other key (exec, auth-provider, token, proxy-url, tls-server-name, a file
# path form), a second cluster, context or user, or a key moved to another block
# would let client-go in the helm provider run a program, skip the CA or use another
# server on this runner, next to the job's secrets. A k3s release that changes the
# layout makes this step fail until the skeleton is updated.
k3s_skeleton='apiVersion:
clusters:
- cluster:
    certificate-authority-data:
    server:
  name:
contexts:
- context:
    cluster:
    user:
  name:
current-context:
kind:
users:
- name:
  user:
    client-certificate-data:
    client-key-data:'

# Printable ASCII and newlines only: YAML also breaks lines at CR, NEL, LS and PS.
# Then plain values only: no flow style, quotes,
# anchors, aliases, tags, block scalars or comments. No message shows file content.
LC_ALL=C grep -q '[^ -~]' "$kubeconfig" && die "the kubeconfig has a byte outside printable ASCII"
grep -q '[][{}"'\''&*!|>%@`#]' "$kubeconfig" &&
  die "the kubeconfig has a value that is not a plain scalar"
[[ $(sed -E 's/^( *(- )?[a-zA-Z-]+:).*/\1/' "$kubeconfig") == "$k3s_skeleton" ]] ||
  die "the kubeconfig does not have the layout k3s writes"
grep -qxF "    server: $server" "$kubeconfig" || die "the kubeconfig's server is not $server"
grep -qx '    certificate-authority-data: [A-Za-z0-9+/=][A-Za-z0-9+/=]*' "$kubeconfig" ||
  die "the kubeconfig has no certificate-authority-data"

printf 'KUBECONFIG=%s\nKUBE_CONFIG_PATH=%s\n' "$kubeconfig" "$kubeconfig" >>"$GITHUB_ENV"
echo "arm1-kube.sh: Kubernetes API on 127.0.0.1:$port, kubeconfig in \$RUNNER_TEMP"
