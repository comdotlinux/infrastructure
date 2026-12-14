# Single-node k3s on arm-1, installed and upgraded by install-k3s.sh over SSH through
# the arm-1-ci tunnel (scripts/arm1-ssh.sh). OpenTofu's own SSH connection cannot go
# through cloudflared, so a local-exec provisioner pipes the script to the VM.
# Details: docs/k3s.md.
#
# Upgrade: change the version and both sums below; the next apply re-runs the script.
# There is no destroy path: `tofu destroy` removes this resource from the state and
# leaves k3s running on arm-1.

locals {
  # Stable channel on 2026-12-13. k3s_arm64_sha256: k3s-arm64 in the release's
  # sha256sum-arm64.txt, equal to the hash of the downloaded binary.
  # installer_sha256: install.sh of the k3s repository at the same tag, hashed after
  # download.
  k3s_version      = "v1.37.3+k3s1"
  k3s_arm64_sha256 = "7bbdc4f00188922273a26ab6309a9faa5ae197bd9665a2c30f9449a51693af84"
  installer_sha256 = "ed01f89fd977bf20ac1516bbebf8370bf3ddbaa55dac8aba610956a4c78cc00b"
}

resource "terraform_data" "k3s" {
  # Any change here re-runs the script. The hostname only as a sensitive hash.
  triggers_replace = {
    k3s_version      = local.k3s_version
    k3s_arm64_sha256 = local.k3s_arm64_sha256
    installer_sha256 = local.installer_sha256
    install_script   = filesha256("${path.module}/install-k3s.sh")
    kube_hostname    = sha256(var.kube_hostname)
  }

  # Needs arm1-ssh.sh and cloudflared on PATH and the ARM1_* / TUNNEL_SERVICE_TOKEN_*
  # variables (digger_workflow.yml). The inputs go to the VM on stdin, on the line
  # before the script, never on a command line. Everything the script and ssh print
  # goes to $RUNNER_TEMP/k3s-install.log; the workflow prints only its lines with the
  # script's fixed prefixes. KUBE_HOSTNAME is sensitive, so OpenTofu suppresses the
  # provisioner output in the apply; on failure the error shows the command and one
  # fixed line.
  provisioner "local-exec" {
    interpreter = ["bash", "-c"]
    command     = <<-EOT
      set -euo pipefail
      log="$${RUNNER_TEMP:?RUNNER_TEMP is not set}/k3s-install.log"
      if { printf 'K3S_VERSION=%q K3S_SHA256=%q INSTALLER_SHA256=%q KUBE_HOSTNAME=%q\n' \
             "$K3S_VERSION" "$K3S_SHA256" "$INSTALLER_SHA256" "$KUBE_HOSTNAME"
           cat "$SCRIPT"; } | arm1-ssh.sh 'sudo -n bash -s' >"$log" 2>&1; then
        echo "k3s $K3S_VERSION installed on arm-1"
      else
        echo "k3s install failed: see the step 'k3s install log' of this job" >&2
        exit 1
      fi
    EOT
    environment = {
      K3S_VERSION      = local.k3s_version
      K3S_SHA256       = local.k3s_arm64_sha256
      INSTALLER_SHA256 = local.installer_sha256
      KUBE_HOSTNAME    = var.kube_hostname
      SCRIPT           = "${path.module}/install-k3s.sh"
    }
  }
}

# containerd's default AppArmor profile as containerd v2.3.8 renders it, written to
# /etc/apparmor.d/cri-containerd.apparmor.d on arm-1 and loaded, in place of the
# v2.3.7 one k3s v1.37.3+k3s1 loads. Remove once k3s bundles containerd >= 2.3.8: the
# owner's call. Why and how it was rendered: docs/k3s.md#apparmor-profile-for-containers.
resource "terraform_data" "containerd_apparmor" {
  # The full profile text, not a hash: the plan comment shows what changes.
  triggers_replace = {
    profile = file("${path.module}/cri-containerd.apparmor.d")
    script  = filesha256("${path.module}/apparmor-profile.sh")
  }

  # Same path as terraform_data.k3s, with its own log. Nothing here is sensitive, so
  # the apply shows this command and its two fixed lines; ssh and the script print only
  # to $RUNNER_TEMP/k3s-apparmor.log, which the step 'k3s install log' filters.
  provisioner "local-exec" {
    interpreter = ["bash", "-c"]
    command     = <<-EOT
      set -euo pipefail
      log="$${RUNNER_TEMP:?RUNNER_TEMP is not set}/k3s-apparmor.log"
      if { printf 'PROFILE_B64=%q PROFILE_SHA256=%q\n' "$PROFILE_B64" "$PROFILE_SHA256"
           cat "$SCRIPT"; } | arm1-ssh.sh 'sudo -n bash -s' >"$log" 2>&1; then
        echo "AppArmor profile loaded on arm-1"
      else
        echo "AppArmor profile failed: see the step 'k3s install log' of this job" >&2
        exit 1
      fi
    EOT
    environment = {
      PROFILE_B64    = filebase64("${path.module}/cri-containerd.apparmor.d")
      PROFILE_SHA256 = filesha256("${path.module}/cri-containerd.apparmor.d")
      SCRIPT         = "${path.module}/apparmor-profile.sh"
    }
  }
}
