# Existing resources, adopted with `tofu import` from the owner's laptop.
# Bodies mirror the live settings read on 2026-12-13; the target after import is a
# plan with "No changes".
# Changes from here on go through pull requests: Digger plans, the owner approves.

# --- Network -----------------------------------------------------------------

resource "oci_core_vcn" "primary" {
  compartment_id = var.tenancy_ocid
  display_name   = "primary"
  cidr_blocks    = ["10.0.0.0/16"]
  dns_label      = "vcn10170103"

  lifecycle {
    prevent_destroy = true
  }
}

resource "oci_core_security_list" "primary" {
  compartment_id = var.tenancy_ocid
  vcn_id         = oci_core_vcn.primary.id
  display_name   = "Default Security List for primary"

  egress_security_rules {
    destination = "0.0.0.0/0"
    protocol    = "all"
  }

  # No inbound TCP port is open. Web traffic and the owner's SSH arrive through
  # Cloudflare tunnels, which connect outbound (docs/ssh-access.md). Break-glass:
  # `just break-glass-open` adds port 22 for the owner's current IP only.
  ingress_security_rules {
    source   = "0.0.0.0/0"
    protocol = "1"
    icmp_options {
      type = 3
      code = 4
    }
  }

  ingress_security_rules {
    source   = "10.0.0.0/16"
    protocol = "1"
    icmp_options {
      type = 3
    }
  }
}

resource "oci_core_subnet" "public" {
  compartment_id    = var.tenancy_ocid
  vcn_id            = oci_core_vcn.primary.id
  display_name      = "public"
  cidr_block        = "10.0.0.0/24"
  dns_label         = "subnet10170113"
  security_list_ids = [oci_core_security_list.primary.id]
}

# --- Instances -----------------------------------------------------------------
# Never replaced or destroyed by this code. Image, SSH keys and VNIC settings are
# set at creation time and ignored afterwards.

resource "oci_core_instance" "arm_1" {
  #checkov:skip=CKV_OCI_4:Mirrors the live instance; enabling needs a stop/start, owner decides after import
  compartment_id      = var.tenancy_ocid
  availability_domain = var.arm_availability_domain
  display_name        = "arm-1"
  shape               = "VM.Standard.A1.Flex"

  shape_config {
    ocpus         = 4
    memory_in_gbs = 24
  }

  # IMDS v2 only (/opc/v2 with the Authorization header); blocks /opc/v1. In-place
  # update in provider 9.16.0 (not ForceNew).
  instance_options {
    are_legacy_imds_endpoints_disabled = true
  }

  create_vnic_details {
    subnet_id = oci_core_subnet.public.id
  }

  lifecycle {
    prevent_destroy = true
    ignore_changes  = [source_details, metadata, create_vnic_details]
  }
}

resource "oci_core_instance" "micro_1" {
  #checkov:skip=CKV_OCI_4:Mirrors the live instance; enabling needs a stop/start, owner decides after import
  compartment_id      = var.tenancy_ocid
  availability_domain = var.micro_availability_domain
  display_name        = "micro-1"
  shape               = "VM.Standard.E2.1.Micro"

  # IMDS v2 only (/opc/v2 with the Authorization header); blocks /opc/v1. In-place
  # update in provider 9.16.0 (not ForceNew).
  instance_options {
    are_legacy_imds_endpoints_disabled = true
  }

  create_vnic_details {
    subnet_id = oci_core_subnet.public.id
  }

  lifecycle {
    prevent_destroy = true
    ignore_changes  = [source_details, metadata, create_vnic_details]
  }
}

# --- Cost guards -------------------------------------------------------------
# Quotas pin every service to its Always Free allowance. Loosening any line needs
# the owner's explicit approval.

resource "oci_limits_quota" "always_free_cap" {
  compartment_id = var.tenancy_ocid
  name           = "always-free-cap"
  description    = "Cap compute and block storage at Always Free limits"
  statements = [
    "zero compute-core quotas in tenancy",
    "set compute-core quota standard-a1-core-count to 4 in tenancy",
    "set compute-core quota standard-a1-core-regional-count to 4 in tenancy",
    "set compute-memory quota standard-a1-memory-regional-count to 24 in tenancy",
    "set compute-core quota standard-e2-micro-core-count to 2 in tenancy",
    "set block-storage quota total-storage-gb to 200 in tenancy",
  ]

  lifecycle {
    prevent_destroy = true
  }
}

resource "oci_limits_quota" "always_free_cap_services" {
  compartment_id = var.tenancy_ocid
  name           = "always-free-cap-services"
  description    = "Block paid services, keep Always Free allowances"
  statements = [
    "zero database quotas in tenancy",
    "set database quota adb-free-count to 2 in tenancy",
    "zero mysql quotas in tenancy",
    "zero postgresql quotas in tenancy",
    "zero big-data quotas in tenancy",
    "zero data-science quotas in tenancy",
    "zero data-flow quotas in tenancy",
    "zero analytics quotas in tenancy",
    "zero open-search quotas in tenancy",
    "zero redis quotas in tenancy",
    "zero goldengate quotas in tenancy",
    "zero integration quotas in tenancy",
    "zero ocvp quotas in tenancy",
    "zero ai-generative quotas in tenancy",
    "zero filesystem quotas in tenancy",
    "zero network-firewall quotas in tenancy",
    "zero load-balancer quotas in tenancy",
    "set load-balancer quota lb-flexible-count to 1 in tenancy",
    "set load-balancer quota lb-flexible-bandwidth-sum to 10 in tenancy",
    "set block-storage quota backup-count to 5 in tenancy",
    "set object-storage quota storage-bytes to 10737418240 in tenancy",
  ]

  lifecycle {
    prevent_destroy = true
  }
}

# Budget of 1 (account currency); the first alert fires at 1 % of it, about 1 cent.
resource "oci_budget_budget" "always_free_guard" {
  compartment_id = var.tenancy_ocid
  display_name   = "always-free-guard"
  description    = "Alert on any spend"
  amount         = 1
  reset_period   = "MONTHLY"
  target_type    = "COMPARTMENT"
  targets        = [var.tenancy_ocid]

  lifecycle {
    prevent_destroy = true
  }
}

resource "oci_budget_alert_rule" "any_actual_spend" {
  budget_id      = oci_budget_budget.always_free_guard.id
  display_name   = "any-actual-spend"
  type           = "ACTUAL"
  threshold      = 1
  threshold_type = "PERCENTAGE"
  recipients     = var.budget_alert_email
}

resource "oci_budget_alert_rule" "forecast_over_budget" {
  budget_id      = oci_budget_budget.always_free_guard.id
  display_name   = "forecast-over-budget"
  type           = "FORECAST"
  threshold      = 100
  threshold_type = "PERCENTAGE"
  recipients     = var.budget_alert_email
}
