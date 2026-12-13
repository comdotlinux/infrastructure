# Backups of the authentik database (stacks/authentik): one private bucket, a user
# whose Customer Secret Key reaches only that bucket, and two email alarms.
# Laptop only: the CI user has no Object Storage or IAM rights.
#
# Always Free: Object Storage within the 10 GiB quota of always-free-cap-services;
# Monitoring (500 million ingestion, 1 billion retrieval data points) and
# Notifications (1000 emails a month) per Oracle's Always Free resources page.

locals {
  backup_bucket = "authentik-backups"
}

resource "oci_objectstorage_bucket" "backup" {
  #checkov:skip=CKV_OCI_7:No consumer for object events; the alarms below watch the bucket
  #checkov:skip=CKV_OCI_9:Oracle-managed key at rest; a customer key would need a Vault key for one bucket
  compartment_id = var.tenancy_ocid
  namespace      = local.namespace
  name           = local.backup_bucket
  storage_tier   = "Standard"
  access_type    = "NoPublicAccess"
  # A delete with the backup key (no OBJECT_VERSION_DELETE) only makes the object a
  # previous version, so root on arm-1 cannot wipe the backups; the lifecycle rule
  # below removes previous versions after 7 days. Once enabled, versioning can only
  # be suspended, never disabled again.
  versioning = "Enabled"
}

# Oracle runs lifecycle rules as the Object Storage service of the region, which needs
# these permissions (the list from "Using Object Lifecycle Management"), here limited
# to this bucket.
resource "oci_identity_policy" "backup_lifecycle" {
  compartment_id = var.tenancy_ocid
  name           = "authentik-backups-lifecycle"
  description    = "Object Storage lifecycle rules may delete objects in the backup bucket"
  statements = [
    "Allow service objectstorage-${var.region} to manage object-family in tenancy where all {target.bucket.name = '${local.backup_bucket}', any {request.permission = 'BUCKET_INSPECT', request.permission = 'BUCKET_READ', request.permission = 'OBJECT_INSPECT', request.permission = 'OBJECT_UPDATE_TIER', request.permission = 'OBJECT_DELETE', request.permission = 'OBJECT_VERSION_DELETE'}}",
  ]
}

# Current objects: a backstop only. CloudNativePG keeps 7 days (retentionPolicy); this
# rule must stay longer than that retention plus the daily backup interval
# (docs/authentik.md). Previous versions (deleted by CloudNativePG, by this rule or by
# anyone with the backup key) are kept 7 days for recovery, then deleted for good.
resource "oci_objectstorage_object_lifecycle_policy" "backup" {
  namespace = local.namespace
  bucket    = oci_objectstorage_bucket.backup.name

  rules {
    name        = "delete-after-14-days"
    action      = "DELETE"
    target      = "objects"
    time_amount = 14
    time_unit   = "DAYS"
    is_enabled  = true
  }

  rules {
    name        = "delete-previous-versions-after-7-days"
    action      = "DELETE"
    target      = "previous-object-versions"
    time_amount = 7
    time_unit   = "DAYS"
    is_enabled  = true
  }

  depends_on = [oci_identity_policy.backup_lifecycle]
}

resource "oci_identity_domains_user" "backup_s3" {
  idcs_endpoint = var.identity_domain_url
  schemas = [
    "urn:ietf:params:scim:schemas:core:2.0:User",
    "urn:ietf:params:scim:schemas:oracle:idcs:extension:capabilities:User",
  ]
  user_name   = "authentik-backup-s3"
  description = "Holds the S3 Customer Secret Key for the authentik backup bucket only"

  # Same pattern as tofu-state-s3 in main.tf: no password, no console.
  name {
    family_name = "authentik-backup-s3"
  }

  emails {
    value   = "authentik-backup-s3@example.invalid"
    type    = "work"
    primary = true
  }

  urnietfparamsscimschemasoracleidcsextensioncapabilities_user {
    can_use_customer_secret_keys     = true
    can_use_api_keys                 = false
    can_use_auth_tokens              = false
    can_use_console                  = false
    can_use_console_password         = false
    can_use_db_credentials           = false
    can_use_oauth2client_credentials = false
    can_use_smtp_credentials         = false
  }

  lifecycle {
    ignore_changes = [schemas, emails]
  }
}

# Sent to arm-1 by bootstrap/arm-1/vm-env.sh authentik-secrets; rotation in
# docs/secrets-and-rotation.md.
resource "oci_identity_domains_customer_secret_key" "backup_s3" {
  idcs_endpoint = var.identity_domain_url
  schemas       = ["urn:ietf:params:scim:schemas:oracle:idcs:customerSecretKey"]
  display_name  = "authentik-backups"

  user {
    value = oci_identity_domains_user.backup_s3.id
    ocid  = oci_identity_domains_user.backup_s3.ocid
  }
}

# Barman Cloud lists, reads, writes and (for the 7-day retention) deletes objects.
# Never OBJECT_VERSION_DELETE or BUCKET_UPDATE: this key must not remove previous
# versions, change the lifecycle rules or suspend versioning.
resource "oci_identity_policy" "backup_s3" {
  compartment_id = var.tenancy_ocid
  name           = "authentik-backup-s3"
  description    = "Backup bucket access for the S3 key holder"
  statements = [
    "Allow any-user to {BUCKET_INSPECT, BUCKET_READ} in tenancy where all {request.user.id = '${oci_identity_domains_user.backup_s3.ocid}', target.bucket.name = '${local.backup_bucket}'}",
    "Allow any-user to {OBJECT_INSPECT, OBJECT_READ, OBJECT_CREATE, OBJECT_OVERWRITE, OBJECT_DELETE} in tenancy where all {request.user.id = '${oci_identity_domains_user.backup_s3.ocid}', target.bucket.name = '${local.backup_bucket}'}",
  ]
}

# --- Alarms by email ----------------------------------------------------------------
# The subscription stays pending until the owner confirms the email Oracle sends.

resource "oci_ons_notification_topic" "backup" {
  compartment_id = var.tenancy_ocid
  name           = "authentik-backups"
  description    = "Alarms of the authentik backup bucket"
}

resource "oci_ons_subscription" "backup_email" {
  compartment_id = var.tenancy_ocid
  topic_id       = oci_ons_notification_topic.backup.id
  protocol       = "EMAIL"
  endpoint       = var.alarm_email
}

# Archiving stopped: no PutObject request for an hour. absent() fires when the metric
# has no data point in the whole interval, and keeps firing for the absence detection
# period (72h, the maximum); after that Oracle resets the alarm and says so by email.
resource "oci_monitoring_alarm" "backup_no_writes" {
  compartment_id               = var.tenancy_ocid
  metric_compartment_id        = var.tenancy_ocid
  display_name                 = "authentik-backups: no writes for 1 hour"
  namespace                    = "oci_objectstorage"
  query                        = "PutRequests[1h]{resourceDisplayName = \"${local.backup_bucket}\"}.groupBy(resourceDisplayName).absent(72h)"
  severity                     = "CRITICAL"
  pending_duration             = "PT5M"
  repeat_notification_duration = "PT12H"
  body                         = "No object written to the backup bucket for an hour: WAL archiving has stopped and pg_wal grows on the arm-1 boot disk. See docs/authentik.md."
  destinations                 = [oci_ons_notification_topic.backup.id]
  is_enabled                   = true
}

# StoredBytes is emitted every hour; a one-hour window always holds the latest value.
resource "oci_monitoring_alarm" "backup_size" {
  compartment_id               = var.tenancy_ocid
  metric_compartment_id        = var.tenancy_ocid
  display_name                 = "authentik-backups: bucket above 8 GiB"
  namespace                    = "oci_objectstorage"
  query                        = "StoredBytes[1h]{resourceDisplayName = \"${local.backup_bucket}\"}.max() > 8589934592"
  severity                     = "WARNING"
  pending_duration             = "PT1M"
  repeat_notification_duration = "P1D"
  body                         = "The backup bucket holds more than 8 GiB; the Object Storage quota is 10 GiB. See docs/authentik.md."
  destinations                 = [oci_ons_notification_topic.backup.id]
  is_enabled                   = true
}
