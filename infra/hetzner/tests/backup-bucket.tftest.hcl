# Backup bucket + backup-only IAM user. Runs against mock providers: nothing
# touches AWS or Hetzner. `apply` is used so mocked ARNs exist for the policy.
mock_provider "hcloud" {
  mock_resource "hcloud_ssh_key" {
    defaults = { id = 1 }
  }
  mock_resource "hcloud_firewall" {
    defaults = { id = 2 }
  }
  mock_resource "hcloud_server" {
    defaults = { id = 3 }
  }
  mock_resource "hcloud_volume" {
    defaults = { id = 4 }
  }
}
mock_provider "aws" {}

variables {
  environment         = "production"
  ssh_public_key      = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFixtureOnlyNotARealKey fixture"
  api_hostname        = "api.traderton.com"
  site_hostname       = "traderton.com"
  data_volume_size_gb = 50
}

run "creates_a_private_versioned_encrypted_bucket_named_for_the_env" {
  command = apply

  assert {
    condition     = aws_s3_bucket.backups[0].bucket == "traderton-production-backups"
    error_message = "Bucket must be named traderton-<env>-backups."
  }
  assert {
    condition     = alltrue([aws_s3_bucket_public_access_block.backups[0].block_public_acls, aws_s3_bucket_public_access_block.backups[0].block_public_policy, aws_s3_bucket_public_access_block.backups[0].ignore_public_acls, aws_s3_bucket_public_access_block.backups[0].restrict_public_buckets])
    error_message = "All four public access blocks must be on."
  }
  assert {
    condition     = aws_s3_bucket_versioning.backups[0].versioning_configuration[0].status == "Enabled"
    error_message = "Versioning must be enabled."
  }
  assert {
    condition     = one(aws_s3_bucket_server_side_encryption_configuration.backups[0].rule).apply_server_side_encryption_by_default[0].sse_algorithm == "AES256"
    error_message = "Default encryption must be SSE-S3 (AES256)."
  }
}

run "retention_expires_current_versions_at_n_days_and_noncurrent_one_day_later" {
  command = apply
  assert {
    condition     = length(aws_s3_bucket_lifecycle_configuration.backups[0].rule) == 2 && alltrue([for r in aws_s3_bucket_lifecycle_configuration.backups[0].rule : one(r.filter).prefix == "traderton/production/" && r.status == "Enabled"])
    error_message = "Both lifecycle rules must be enabled and filtered to traderton/<env>/."
  }
  assert {
    condition     = one([for r in aws_s3_bucket_lifecycle_configuration.backups[0].rule : r if r.id == "expire-backups"]).expiration[0].days == 35
    error_message = "Current versions must expire backup_retention_days (default 35) after upload."
  }
  assert {
    condition     = one([for r in aws_s3_bucket_lifecycle_configuration.backups[0].rule : r if r.id == "expire-backups"]).noncurrent_version_expiration[0].noncurrent_days == 1
    error_message = "Noncurrent versions must be removed 1 day after becoming noncurrent."
  }
  assert {
    condition     = one([for r in aws_s3_bucket_lifecycle_configuration.backups[0].rule : r if r.id == "expire-backups"]).abort_incomplete_multipart_upload[0].days_after_initiation == 7
    error_message = "Incomplete multipart uploads must be aborted after 7 days."
  }
  assert {
    condition     = one([for r in aws_s3_bucket_lifecycle_configuration.backups[0].rule : r if r.id == "expire-delete-markers"]).expiration[0].expired_object_delete_marker == true
    error_message = "A separate rule must clean up expired delete markers."
  }
}
run "retention_days_follow_the_variable" {
  command = apply
  variables {
    backup_retention_days = 10
  }
  assert {
    condition     = one([for r in aws_s3_bucket_lifecycle_configuration.backups[0].rule : r if r.id == "expire-backups"]).expiration[0].days == 10
    error_message = "Expiration must equal backup_retention_days."
  }
}
run "bucket_policy_denies_plain_http_only" {
  command = apply
  assert {
    condition     = strcontains(aws_s3_bucket_policy.backups_tls_only[0].policy, "aws:SecureTransport") && strcontains(aws_s3_bucket_policy.backups_tls_only[0].policy, "\"Deny\"") && !strcontains(aws_s3_bucket_policy.backups_tls_only[0].policy, "\"Allow\"")
    error_message = "The bucket policy must only deny non-TLS access."
  }
  assert {
    condition     = jsondecode(aws_s3_bucket_policy.backups_tls_only[0].policy).Statement[0].Condition.Bool["aws:SecureTransport"] == "false"
    error_message = "The deny must apply only when aws:SecureTransport is false."
  }
}
run "iam_user_can_write_and_read_but_never_delete" {
  command = apply

  assert {
    condition     = aws_iam_user.backup[0].name == "traderton-production-backup"
    error_message = "IAM user must be traderton-<env>-backup."
  }
  assert {
    condition     = !strcontains(lower(aws_iam_user_policy.backup[0].policy), "delete")
    error_message = "The backup policy must not grant any delete action."
  }
  assert {
    condition     = !strcontains(aws_iam_user_policy.backup[0].policy, "\"*\"")
    error_message = "The backup policy must not use wildcard actions or resources."
  }
  assert {
    condition     = strcontains(aws_iam_user_policy.backup[0].policy, "/traderton/production/*") && strcontains(aws_iam_user_policy.backup[0].policy, "traderton/production/*")
    error_message = "Object access must be limited to the env prefix."
  }
  assert {
    condition     = !strcontains(aws_iam_user_policy.backup[0].policy, "traderton/staging")
    error_message = "The production policy must not mention the staging prefix."
  }
}

run "outputs_describe_the_backup_target" {
  command = apply

  assert {
    condition     = output.backup_s3_uri == "s3://traderton-production-backups/traderton/production"
    error_message = "backup_s3_uri must be s3://<bucket>/traderton/<env>."
  }
  assert {
    condition     = output.backup_aws_region == "us-east-1"
    error_message = "backup_aws_region defaults to us-east-1."
  }
}
