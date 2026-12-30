# Where S3 replication puts region one's Velero bucket, and the key that
# encrypts the copy and the secret's replica (ADR 14). Anyone who can read
# either bucket can read the backups, so this one has every control the first
# one has (terraform/storage.tf).

resource "aws_kms_key" "data" {
  count                   = local.standing
  description             = "${local.name}: Velero backups and Secrets Manager"
  deletion_window_in_days = 7
  enable_key_rotation     = true
}

resource "aws_kms_alias" "data" {
  count         = local.standing
  name          = "alias/${local.name}-data"
  target_key_id = aws_kms_key.data[0].key_id
}

resource "aws_s3_bucket" "velero" {
  count         = local.standing
  bucket        = "${local.name}-velero-${local.account_id}"
  force_destroy = var.velero_bucket_force_destroy
}

resource "aws_s3_bucket_ownership_controls" "velero" {
  count  = local.standing
  bucket = aws_s3_bucket.velero[0].id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_public_access_block" "velero" {
  count                   = local.standing
  bucket                  = aws_s3_bucket.velero[0].id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "velero" {
  count  = local.standing
  bucket = aws_s3_bucket.velero[0].id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "velero" {
  count  = local.standing
  bucket = aws_s3_bucket.velero[0].id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.data[0].arn
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "velero" {
  count  = local.standing
  bucket = aws_s3_bucket.velero[0].id
  rule {
    id     = "expire-noncurrent"
    status = "Enabled"
    filter {}
    noncurrent_version_expiration {
      noncurrent_days = 30
    }
    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }

  depends_on = [aws_s3_bucket_versioning.velero]
}

# The cut of ADR 14 adds a deny for the replication role to this policy, from
# outside Terraform. A plan that refreshes would take it out again, which is
# one reason a recovery is applied with -refresh=false.
resource "aws_s3_bucket_policy" "velero" {
  count  = local.standing
  bucket = aws_s3_bucket.velero[0].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "DenyInsecureTransport"
      Effect    = "Deny"
      Principal = "*"
      Action    = "s3:*"
      Resource  = [aws_s3_bucket.velero[0].arn, "${aws_s3_bucket.velero[0].arn}/*"]
      Condition = { Bool = { "aws:SecureTransport" = "false" } }
    }]
  })

  depends_on = [aws_s3_bucket_public_access_block.velero]
}
