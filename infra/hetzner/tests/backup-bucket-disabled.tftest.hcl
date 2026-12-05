# Backup bucket disabled / invalid inputs (separate file: own state, so the
# enabled bucket from backup-bucket.tftest.hcl is never "destroyed" under prevent_destroy).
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

run "disabled_creates_nothing_and_outputs_are_empty" {
  command = apply

  variables {
    backup_bucket_enabled = false
  }

  assert {
    condition     = length(aws_s3_bucket.backups) == 0 && length(aws_iam_user.backup) == 0 && length(aws_iam_access_key.backup) == 0 && length(aws_s3_bucket_policy.backups_tls_only) == 0
    error_message = "No AWS resources may be created when the bucket is disabled."
  }
  assert {
    condition     = output.backup_s3_uri == "" && output.backup_aws_region == "" && output.backup_access_key_id == "" && output.backup_secret_access_key == ""
    error_message = "Backup outputs must be empty strings when disabled."
  }
}

run "rejects_zero_retention" {
  command = plan

  variables {
    backup_retention_days = 0
  }

  expect_failures = [var.backup_retention_days]
}
