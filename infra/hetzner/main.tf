terraform {
  required_providers {
    hcloud = {
      source  = "hetznercloud/hcloud"
      version = "~> 1.54"
    }
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.100"
    }
  }
}

provider "aws" {
  region = var.backup_aws_region
}

provider "hcloud" {}

variable "environment" {
  type        = string
  description = "Environment name (e.g. staging, production). Selects <env>.tfvars and the backend state key, and labels all resources."
}

variable "location" {
  type        = string
  description = "Hetzner datacenter location for the Traderton VM."
  default     = "fsn1"
}

variable "server_type" {
  type        = string
  description = "VM type; choose after reviewing capacity."
  default     = "cx23"
}

variable "ssh_public_key" {
  type        = string
  description = "Public SSH key for the operator."
  sensitive   = true
}

variable "api_hostname" {
  type        = string
  description = "Public hostname for the Traderton API (execution endpoint, TLS-terminated by Caddy). Set per environment in <env>.tfvars."
}

variable "site_hostname" {
  type        = string
  description = "Public hostname for the human-facing site (frontend, later). Set per environment in <env>.tfvars."
}

variable "data_volume_size_gb" {
  type        = number
  description = "Persistent Postgres and Redis volume size in GiB."
  default     = 50
  validation {
    condition     = var.data_volume_size_gb >= 10
    error_message = "data_volume_size_gb must be at least 10 GiB."
  }
}

variable "backup_bucket_enabled" {
  type        = bool
  description = "Create the S3 backup bucket and the backup-only IAM user for this environment. Set false for an environment that must own only the Hetzner resources."
  default     = true
}
variable "backup_aws_region" {
  type        = string
  description = "AWS region of the backup bucket. plan-apply.sh and scripts/destroy.sh set it from TF_BACKEND_REGION (or BACKUP_AWS_REGION when set) so backups land in the same region as the state bucket; the default only applies when run without them. Changing it replaces the bucket, which prevent_destroy blocks."
  default     = "us-east-1"
}
variable "backup_retention_days" {
  type        = number
  description = "Days after which backup objects (current and noncurrent versions) under traderton/<environment>/ expire."
  default     = 35
  validation {
    condition     = var.backup_retention_days >= 1
    error_message = "backup_retention_days must be at least 1."
  }
}
locals {
  backup_bucket_name = "traderton-${var.environment}-backups"
  backup_prefix      = "traderton/${var.environment}"
}
resource "hcloud_ssh_key" "staging" {
  name       = "traderton-${var.environment}"
  public_key = var.ssh_public_key
}

resource "hcloud_firewall" "staging" {
  name = "traderton-${var.environment}"

  rule {
    direction  = "in"
    protocol   = "tcp"
    port       = "22"
    source_ips = ["0.0.0.0/0", "::/0"]
  }

  rule {
    direction  = "in"
    protocol   = "tcp"
    port       = "80"
    source_ips = ["0.0.0.0/0", "::/0"]
  }

  rule {
    direction  = "in"
    protocol   = "tcp"
    port       = "443"
    source_ips = ["0.0.0.0/0", "::/0"]
  }

  labels = { environment = var.environment, app = "traderton" }
}

resource "hcloud_server" "staging" {
  name         = "traderton-${var.environment}"
  server_type  = var.server_type
  image        = "ubuntu-24.04"
  location     = var.location
  ssh_keys     = [hcloud_ssh_key.staging.id]
  firewall_ids = [hcloud_firewall.staging.id]
  user_data    = templatefile("${path.module}/cloud-init.sh.tftpl", { environment = var.environment })
  labels       = { environment = var.environment, app = "traderton" }
}

resource "hcloud_volume" "data" {
  name     = "traderton-${var.environment}-data"
  size     = var.data_volume_size_gb
  location = var.location
  format   = "ext4"
  labels   = { environment = var.environment, app = "traderton" }

  lifecycle {
    prevent_destroy = true
  }
}

resource "hcloud_volume_attachment" "data" {
  volume_id = hcloud_volume.data.id
  server_id = hcloud_server.staging.id
  automount = false
}

output "public_ip" {
  value       = hcloud_server.staging.ipv4_address
  description = "Public IPv4 of the Traderton server. Point the api/site DNS A records here."
}

output "api_url" {
  value       = "https://${var.api_hostname}"
  description = "TLS API endpoint Herobids API/worker/agents point TRADERTON_BOUNDARY_URL at. Caddy terminates TLS and proxies to the boundary on the compose network; HMAC authenticates every call."
}

output "site_url" {
  value       = "https://${var.site_hostname}"
  description = "Public site endpoint (frontend, later)."
}

output "data_volume_id" {
  value = hcloud_volume.data.id
}
resource "aws_s3_bucket" "backups" {
  count  = var.backup_bucket_enabled ? 1 : 0
  bucket = local.backup_bucket_name
  tags   = { environment = var.environment, app = "traderton" }
  lifecycle {
    prevent_destroy = true
  }
}
resource "aws_s3_bucket_public_access_block" "backups" {
  count                   = var.backup_bucket_enabled ? 1 : 0
  bucket                  = aws_s3_bucket.backups[0].id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}
resource "aws_s3_bucket_versioning" "backups" {
  count  = var.backup_bucket_enabled ? 1 : 0
  bucket = aws_s3_bucket.backups[0].id
  versioning_configuration {
    status = "Enabled"
  }
}
resource "aws_s3_bucket_server_side_encryption_configuration" "backups" {
  count  = var.backup_bucket_enabled ? 1 : 0
  bucket = aws_s3_bucket.backups[0].id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}
# Retention is a lifecycle rule, not client-side pruning. Needs versioning first.
# Objects expire backup_retention_days after upload (expiration adds a delete marker
# on the versioned bucket); noncurrent versions are removed 1 day later, so data is
# gone about N+1 days after upload. A delete marker's own expiry cannot share a block
# with `days`, so it gets a second rule with the same prefix filter.
resource "aws_s3_bucket_lifecycle_configuration" "backups" {
  count  = var.backup_bucket_enabled ? 1 : 0
  bucket = aws_s3_bucket.backups[0].id
  rule {
    id     = "expire-backups"
    status = "Enabled"
    filter {
      prefix = "${local.backup_prefix}/"
    }
    expiration {
      days = var.backup_retention_days
    }
    noncurrent_version_expiration {
      noncurrent_days = 1
    }
    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }
  rule {
    id     = "expire-delete-markers"
    status = "Enabled"
    filter {
      prefix = "${local.backup_prefix}/"
    }
    expiration {
      expired_object_delete_marker = true
    }
  }
  depends_on = [aws_s3_bucket_versioning.backups]
}
# Refuse plain-HTTP access. The backup user talks https through aws-cli, so it is
# unaffected. Actions are listed explicitly so the offline guard can stay strict.
resource "aws_s3_bucket_policy" "backups_tls_only" {
  count  = var.backup_bucket_enabled ? 1 : 0
  bucket = aws_s3_bucket.backups[0].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "DenyInsecureTransport"
      Effect    = "Deny"
      Principal = "*"
      Action    = ["s3:GetObject", "s3:PutObject", "s3:AbortMultipartUpload", "s3:ListBucket", "s3:ListBucketMultipartUploads"]
      Resource  = [aws_s3_bucket.backups[0].arn, "${aws_s3_bucket.backups[0].arn}/*"]
      Condition = { Bool = { "aws:SecureTransport" = "false" } }
    }]
  })
  depends_on = [aws_s3_bucket_public_access_block.backups]
}
resource "aws_iam_user" "backup" {
  count = var.backup_bucket_enabled ? 1 : 0
  name  = "traderton-${var.environment}-backup"
  tags  = { environment = var.environment, app = "traderton" }
}
# Backup-only: no delete, no other bucket, no other env prefix. s3:prefix applies
# to ListBucket only; ListBucketMultipartUploads has no prefix condition key, so it
# sits in its own statement (a StringLike on an absent key would deny it).
resource "aws_iam_user_policy" "backup" {
  count = var.backup_bucket_enabled ? 1 : 0
  name  = "traderton-${var.environment}-backup"
  user  = aws_iam_user.backup[0].name
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["s3:PutObject", "s3:GetObject", "s3:AbortMultipartUpload"]
        Resource = "${aws_s3_bucket.backups[0].arn}/${local.backup_prefix}/*"
      },
      {
        Effect    = "Allow"
        Action    = "s3:ListBucket"
        Resource  = aws_s3_bucket.backups[0].arn
        Condition = { StringLike = { "s3:prefix" = ["${local.backup_prefix}/*"] } }
      },
      {
        Effect   = "Allow"
        Action   = "s3:ListBucketMultipartUploads"
        Resource = aws_s3_bucket.backups[0].arn
      },
    ]
  })
}
resource "aws_iam_access_key" "backup" {
  count = var.backup_bucket_enabled ? 1 : 0
  user  = aws_iam_user.backup[0].name
}
# Backup outputs are empty strings (not null) when disabled so
# `terraform output -raw` stays safe; scripts/deploy.sh treats empty as "not provisioned".
output "backup_s3_uri" {
  value       = var.backup_bucket_enabled ? "s3://${aws_s3_bucket.backups[0].bucket}/${local.backup_prefix}" : ""
  description = "BACKUP_S3_URI for this environment (empty when backup_bucket_enabled = false)."
}
output "backup_aws_region" {
  value       = var.backup_bucket_enabled ? var.backup_aws_region : ""
  description = "AWS region of the backup bucket (empty when disabled)."
}
output "backup_access_key_id" {
  value       = var.backup_bucket_enabled ? aws_iam_access_key.backup[0].id : ""
  description = "Access key id of the backup-only IAM user (empty when disabled)."
}
output "backup_secret_access_key" {
  value       = var.backup_bucket_enabled ? aws_iam_access_key.backup[0].secret : ""
  description = "Secret key of the backup-only IAM user (empty when disabled). Also stored in Terraform state."
  sensitive   = true
}
